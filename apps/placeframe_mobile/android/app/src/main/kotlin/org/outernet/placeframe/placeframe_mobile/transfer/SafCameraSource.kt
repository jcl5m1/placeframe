package org.outernet.placeframe.placeframe_mobile.transfer

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.database.Cursor
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.FileInputStream
import java.io.FilterInputStream
import java.io.IOException
import java.lang.ref.WeakReference
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject

// A removable drive that Android has mounted: a camera in USB drive mode, or a card in a card reader.
class SafDrive(val label: String, val pickIntent: Intent? = null)

// What the cable source needs from the app: the drives that the phone sees, and Android's folder picker.
interface SafHost {
    // The removable drive that is mounted now, or null.
    fun drive(): SafDrive?

    // Opens Android's folder picker and waits for the user: at [initial] when given, else at [drive], else where
    // Android opens it. Returns the folder (a tree URI), or null when the user went back.
    fun pick(drive: SafDrive?, initial: Uri?): Uri?
}

// The camera as a USB drive, a card in a card reader, or a folder on the phone, read through Android's Storage
// Access Framework. It needs no camera SDK.
//
// The user connects the camera to the phone with a USB-C cable and chooses the drive one time in Android's folder
// picker. The app keeps the read permission for that folder (a persisted permission), so the next import of the
// same card needs no new choice.
//
// How one recording maps to files on an Insta360 card (X3, X5):
//   DCIM/Camera01/VID_<date>_<time>_00_<number>.insv   the recording: one MP4 file (X5: two video tracks, one for
//                                                       each lens) with the Insta360 data block at its end
//   DCIM/Camera01/LRV_<date>_<time>_.._<number>.lrv    a small copy of the same recording: used for the row's picture
//   DCIM/Camera01/IMG_*.insp                           photos: not recordings
// Older cameras and some modes write a recording as two files, _00_ and _10_: RecordingRules shows such a pair as
// one row that is not supported.
//
// Where the source looks in the chosen folder: in the folder itself, and
//   - when the folder has a DCIM folder (a camera card): in DCIM and in each folder of DCIM;
//   - else: in each folder of the chosen folder (thus the user can also choose DCIM, Camera01, or a folder of
//     recordings on the phone).
//
// The camera in USB drive mode fails when two files are read at the same time. This source reads one file at a time:
// open() closes the stream of the call before, and while a stream is open no header and no picture is read.
class SafCameraSource(
    private val context: Context,
    private val host: SafHost,
    private val options: Map<String, Any?> = emptyMap(),
    private val searchMs: Long = 10_000, // connect(): how long to wait for a drive before the picker opens without one
    private val waitMs: Long = 60_000, // open(): how long to wait for a drive that went away in the middle of a copy
    private val pollMs: Long = 1_000,
    private val sleep: (Long) -> Unit = { Thread.sleep(it) },
    private val frame: (ParcelFileDescriptor) -> ByteArray? = ::firstPicture,
    // "drive_gone": the drive went away and the copy waits for it; "drive_back": it continues.
    private val onDrive: (String) -> Unit = {},
) : CameraSource {
    override val id = "saf"

    private class Doc(val id: String, val name: String, val dir: Boolean, val size: Long, val modifiedMs: Long)

    private class Scan(val recordings: List<Recording>, val pictures: Map<String, Uri>, val atMs: Long)

    private val resolver = context.contentResolver
    private val store = SafStore(context)
    private var tree: Uri? = null
    private var info: CameraInfo? = null
    private var scan: Scan? = null
    private var stream: Tracked? = null
    private var gaveUp = false
    private val noDuration = HashSet<String>()
    private val thumbs = HashMap<String, ByteArray?>()

    // For the tests: the largest number of streams that were open at the same time.
    @Volatile var maxOpen = 0
        private set
    private var openNow = 0

    private val busy: Boolean get() = stream?.open == true

    private inner class Tracked(input: FileInputStream) : FilterInputStream(input) {
        var open = true

        init {
            openNow++
            maxOpen = maxOf(maxOpen, openNow)
        }

        override fun close() {
            if (open) {
                open = false
                openNow--
            }
            super.close()
        }
    }

    override fun connect(listener: CameraSource.Listener): CameraInfo {
        listener.step(CameraStep.SEARCHING)
        val auto = options["auto"] == true
        val stored = store.trees().filter { permitted(it) }
        store.keep(stored)
        val cards = stored.filter { isCard(it) }
        // A card that the user chose before: no picker.
        cards.firstOrNull { reachable(it) }?.let { return use(it, null, listener) }
        var drive = host.drive()
        if (drive == null && auto) {
            // The Import screen opened by itself: it uses a folder of the phone that the user chose before, but it
            // does not open the picker when the phone sees no drive.
            stored.filter { !isCard(it) }.firstOrNull { reachable(it) }?.let { return use(it, null, listener) }
            throw CameraException(CameraErr.NOT_FOUND, NO_DRIVE_TEXT)
        }
        var waited = 0L
        while (drive == null && waited < searchMs) {
            sleep(pollMs)
            waited += pollMs
            cards.firstOrNull { reachable(it) }?.let { return use(it, null, listener) }
            drive = host.drive()
        }
        if (drive != null) listener.step(CameraStep.FOUND, drive.label)
        // The app says which buttons to choose; the picker opens after that.
        listener.beforeDialog(if (drive != null) CameraDialog.FOLDER else CameraDialog.FOLDER_NO_DRIVE)
        val picked = host.pick(drive, (options["initial_uri"] as? String)?.let(Uri::parse))
            ?: throw CameraException(CameraErr.PERMISSION, NO_FOLDER_TEXT)
        try {
            resolver.takePersistableUriPermission(picked, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        } catch (e: SecurityException) {
            throw CameraException(CameraErr.PERMISSION, NO_FOLDER_TEXT)
        }
        val found = scan(picked)
        if (found.recordings.isEmpty()) {
            release(picked)
            throw CameraException(CameraErr.REFUSED, NO_RECORDINGS_TEXT)
        }
        store.add(picked)
        return use(picked, found, listener)
    }

    private fun use(tree: Uri, found: Scan?, listener: CameraSource.Listener): CameraInfo {
        val label = label(tree)
        listener.step(CameraStep.CONNECTING, label)
        val s = found ?: scan(tree)
        this.tree = tree
        scan = s
        store.add(tree)
        // The model is in the data block at the end of a recording: read from the newest one.
        val newest = s.recordings.filter { it.supported }.maxByOrNull { it.modifiedMs }
        val model = newest?.let { r ->
            models.getOrPut("${r.name}|${r.size}") { read(Uri.parse(r.path)) { InsvTrailer.model(it) } ?: "" }.ifEmpty { null }
        }
        return CameraInfo(model = model ?: label, serial = serial(tree)).also { info = it }
    }

    override fun info(): CameraInfo {
        val t = tree
        val i = info
        if (t == null || i == null) throw CameraException(CameraErr.GONE, GONE_TEXT)
        if (!busy) children(t, DocumentsContract.getTreeDocumentId(t))
        return i
    }

    override fun list(): List<Recording> {
        val t = tree ?: throw CameraException(CameraErr.GONE, GONE_TEXT)
        val last = scan
        // connect() read the folders a moment before: the first list() uses that result.
        if (last != null && System.currentTimeMillis() - last.atMs < FRESH_MS) return last.recordings
        if (busy) return last?.recordings ?: emptyList()
        return scan(t).also { scan = it }.recordings
    }

    override fun open(path: String, offset: Long): Opened {
        stream?.let {
            try {
                it.close()
            } catch (e: IOException) {
            }
        }
        val uri = Uri.parse(path)
        val t = treeOf(uri)
        var fd = descriptor(uri)
        if (fd == null) {
            if (!permitted(t)) throw CameraException(CameraErr.PERMISSION, PERMISSION_TEXT)
            if (reachable(t)) throw CameraException(CameraErr.REFUSED, "The recording is not on the drive any more.")
            if (!awaitDrive(t)) throw CameraException(CameraErr.GONE, GONE_TEXT)
            fd = descriptor(uri) ?: throw CameraException(CameraErr.GONE, GONE_TEXT)
        }
        // A file with random access has a size. A drive that Android reads as a stream has none: the copy then
        // starts again from the first byte.
        val seekable = fd.statSize >= offset
        val input = ParcelFileDescriptor.AutoCloseInputStream(fd)
        var at = 0L
        if (offset > 0 && seekable) {
            try {
                input.channel.position(offset)
                at = offset
            } catch (e: IOException) {
            }
        }
        return Opened(Tracked(input).also { stream = it }, at)
    }

    override fun hasThumbnail(path: String): Boolean = scan?.pictures?.containsKey(path) == true

    override fun thumbnail(path: String): ByteArray? {
        val small = scan?.pictures?.get(path) ?: return null
        if (thumbs.containsKey(path)) return thumbs[path]
        if (busy) return null
        val fd = descriptor(small) ?: return null
        val jpeg = try {
            fd.use(frame)
        } catch (e: Exception) {
            Log.w(TAG, "picture of $path: $e")
            null
        }
        thumbs[path] = jpeg
        return jpeg
    }

    override fun disconnect() {
        try {
            stream?.close()
        } catch (e: IOException) {
        }
        stream = null
        tree = null
        info = null
        scan = null
    }

    // Waits for a drive that went away in the middle of a copy. True: the drive is back. One wait for each time
    // the drive goes away: when the time is over, the copy stops and its rows wait for the next connection.
    private fun awaitDrive(tree: Uri): Boolean {
        if (gaveUp) return false
        onDrive("drive_gone")
        var waited = 0L
        while (waited < waitMs) {
            sleep(pollMs)
            waited += pollMs
            if (reachable(tree)) {
                onDrive("drive_back")
                return true
            }
        }
        gaveUp = true
        return false
    }

    private fun descriptor(uri: Uri): ParcelFileDescriptor? = try {
        resolver.openFileDescriptor(uri, "r")
    } catch (e: Exception) {
        null
    }

    // A small read of a file's header or end. Null when a copy runs, or when the file cannot be read that way.
    private fun <T> read(uri: Uri, f: (RandomRead) -> T?): T? {
        if (busy) return null
        val fd = descriptor(uri) ?: return null
        return try {
            fd.use { FileInputStream(it.fileDescriptor).use { input -> f(ChannelRead(input.channel)) } }
        } catch (e: Exception) {
            null
        }
    }

    private fun permitted(tree: Uri): Boolean = resolver.persistedUriPermissions.any { it.uri == tree && it.isReadPermission }

    private fun release(tree: Uri) {
        try {
            resolver.releasePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        } catch (e: SecurityException) {
        }
    }

    private fun reachable(tree: Uri): Boolean = try {
        children(tree, DocumentsContract.getTreeDocumentId(tree))
        gaveUp = false
        true
    } catch (e: CameraException) {
        false
    }

    // The name of the chosen folder as Android shows it.
    private fun label(tree: Uri): String {
        val name = try {
            query(DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree)), arrayOf(Document.COLUMN_DISPLAY_NAME))
                ?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
        } catch (e: Exception) {
            null
        }
        return if (isCard(tree)) "camera drive" else if (name.isNullOrBlank()) "folder" else "folder $name"
    }

    private fun query(uri: Uri, columns: Array<String>): Cursor? =
        if (Build.VERSION.SDK_INT >= 26) resolver.query(uri, columns, null as Bundle?, null) else resolver.query(uri, columns, null, null, null)

    private fun children(tree: Uri, parent: String): List<Doc> {
        val cursor = try {
            query(DocumentsContract.buildChildDocumentsUriUsingTree(tree, parent), COLUMNS)
        } catch (e: Exception) {
            null
        } ?: throw if (permitted(tree)) CameraException(CameraErr.GONE, GONE_TEXT) else CameraException(CameraErr.PERMISSION, PERMISSION_TEXT)
        return cursor.use { c ->
            val out = ArrayList<Doc>()
            while (c.moveToNext()) {
                val name = c.getString(1) ?: continue
                out.add(Doc(c.getString(0), name, c.getString(2) == Document.MIME_TYPE_DIR, if (c.isNull(3)) 0 else c.getLong(3), if (c.isNull(4)) 0 else c.getLong(4)))
            }
            out
        }
    }

    private fun scan(tree: Uri): Scan {
        val root = children(tree, DocumentsContract.getTreeDocumentId(tree))
        val folders = root.filter { it.dir && !it.name.startsWith(".") && it.name !in SKIP }
        val dcim = folders.firstOrNull { it.name.equals("DCIM", ignoreCase = true) }
        val deeper = if (dcim != null) {
            val inDcim = children(tree, dcim.id)
            inDcim.filter { !it.dir } + inDcim.filter { it.dir && !it.name.startsWith(".") }.take(MAX_FOLDERS).flatMap { children(tree, it.id) }
        } else {
            folders.take(MAX_FOLDERS).flatMap { children(tree, it.id) }
        }
        val files = (root + deeper).filter { !it.dir }.distinctBy { it.name.lowercase() to it.size }
        fun uri(d: Doc) = DocumentsContract.buildDocumentUriUsingTree(tree, d.id)
        val small = files.filter { it.name.lowercase().endsWith(".lrv") }.mapNotNull { d -> key(d.name)?.let { it to uri(d) } }.toMap()
        val pictures = HashMap<String, Uri>()
        val all = files.filter { it.name.lowercase().endsWith(".insv") }.map { d ->
            val u = uri(d)
            key(d.name)?.let { small[it] }?.let { pictures[u.toString()] = it }
            // The time in the file name does not change; the drive's file time can change with the phone's settings.
            Recording(path = u.toString(), name = d.name, size = d.size, modifiedMs = RecordingRules.nameTimeMs(d.name) ?: d.modifiedMs)
        }
        val recordings = RecordingRules.recordings(all).map { r -> if (r.supported) r.copy(durationS = duration(r)) else r }
        return Scan(recordings, pictures, System.currentTimeMillis())
    }

    private fun duration(r: Recording): Double? {
        val k = "${r.name}|${r.size}"
        durations[k]?.let { return it }
        if (k in noDuration || busy) return null
        val d = read(Uri.parse(r.path)) { Mp4Header.durationS(it) }
        if (d != null) durations[k] = d else noDuration.add(k)
        return d
    }

    companion object {
        private const val TAG = "PF:saf"
        private const val FRESH_MS = 3_000L
        private const val MAX_FOLDERS = 50
        private const val EXTERNAL = "com.android.externalstorage.documents"
        private val PHONE = setOf("com.android.providers.downloads.documents", "com.android.providers.media.documents")
        private val SKIP = setOf("Android", "LOST.DIR", "System Volume Information")
        private val COLUMNS = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED)
        private val NAME = Regex("^[A-Za-z]{3}_(\\d{8}_\\d{6})_\\d+_(\\d+)\\.")

        // The lengths and camera models that were read, by file name and size: a file is read one time only.
        private val durations = ConcurrentHashMap<String, Double>()
        private val models = ConcurrentHashMap<String, String>()

        // For the tests: forgets what was read from the files.
        fun forget() {
            durations.clear()
            models.clear()
        }

        const val GONE_TEXT = "The camera's drive is not connected."
        const val PERMISSION_TEXT = "Android does not allow the folder any more. Choose the folder again."
        const val NO_FOLDER_TEXT = "No folder was chosen."
        const val NO_RECORDINGS_TEXT = "This folder has no Insta360 recordings."
        const val NO_DRIVE_TEXT = "The phone does not see the camera as a drive."

        // The part of a file name that a recording and its small copy share: date, time and number.
        fun key(name: String): String? = NAME.find(name)?.let { it.groupValues[1] + "_" + it.groupValues[2].trimStart('0') }

        fun treeOf(document: Uri): Uri = DocumentsContract.buildTreeDocumentUri(document.authority, DocumentsContract.getTreeDocumentId(document))

        private fun volume(tree: Uri): String = DocumentsContract.getTreeDocumentId(tree).substringBefore(':')

        // A folder of the phone's own storage is not a camera card: it is always there.
        fun isCard(tree: Uri): Boolean = when (tree.authority) {
            EXTERNAL -> volume(tree) != "primary"
            in PHONE -> false
            else -> true
        }

        // The name of the card or folder in the queue, in the place of a camera's serial number: the same for each
        // connection of the same card.
        fun serial(tree: Uri): String =
            if (tree.authority == EXTERNAL && isCard(tree)) "card-" + volume(tree) else (if (isCard(tree)) "card-" else "folder-") + hash(tree.toString())

        private fun hash(s: String) = MessageDigest.getInstance("SHA-1").digest(s.toByteArray()).take(6).joinToString("") { "%02x".format(it) }

        // The first picture of a video file as a small JPEG.
        fun firstPicture(fd: ParcelFileDescriptor): ByteArray? {
            val r = MediaMetadataRetriever()
            try {
                r.setDataSource(fd.fileDescriptor)
                val picture = (if (Build.VERSION.SDK_INT >= 27) r.getScaledFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 320, 320) else r.getFrameAtTime(0))
                    ?: return null
                val out = ByteArrayOutputStream()
                picture.compress(Bitmap.CompressFormat.JPEG, 80, out)
                return out.toByteArray()
            } finally {
                r.release()
            }
        }
    }
}

// The folders that the user chose in the picker, newest first, kept over an app restart.
class SafStore(context: Context) {
    private val prefs = context.getSharedPreferences("pf_saf", Context.MODE_PRIVATE)

    fun trees(): List<Uri> = try {
        JSONArray(prefs.getString("trees", "[]")).let { a -> (0 until a.length()).map { Uri.parse(a.getJSONObject(it).getString("uri")) } }
    } catch (e: Exception) {
        emptyList()
    }

    fun add(tree: Uri) = keep(listOf(tree) + trees().filter { it != tree })

    fun keep(trees: List<Uri>) {
        prefs.edit().putString("trees", JSONArray(trees.take(20).map { JSONObject().put("uri", it.toString()) }).toString()).apply()
    }
}

// Android's folder picker and drive list for the cable source. The activity gives the picker's answer to
// onActivityResult.
object SafPicker : SafHost {
    const val REQUEST = 5150
    private const val PICK_WAIT_MIN = 10L
    private var activity = WeakReference<Activity>(null)
    private var latch: CountDownLatch? = null
    @Volatile private var picked: Uri? = null

    fun attach(a: Activity) {
        activity = WeakReference(a)
    }

    override fun drive(): SafDrive? {
        val a = activity.get() ?: return null
        val volume = a.getSystemService(StorageManager::class.java).storageVolumes
            .firstOrNull { it.isRemovable && it.state == Environment.MEDIA_MOUNTED } ?: return null
        return SafDrive(volume.getDescription(a) ?: "drive", if (Build.VERSION.SDK_INT >= 29) volume.createOpenDocumentTreeIntent() else null)
    }

    override fun pick(drive: SafDrive?, initial: Uri?): Uri? {
        val a = activity.get() ?: return null
        // With a drive, the picker opens at the drive's first folder: the user has only to confirm.
        val intent = drive?.pickIntent ?: Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
        if (initial != null && Build.VERSION.SDK_INT >= 26) intent.putExtra(DocumentsContract.EXTRA_INITIAL_URI, initial)
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        val wait = CountDownLatch(1)
        picked = null
        latch = wait
        a.runOnUiThread {
            try {
                a.startActivityForResult(intent, REQUEST)
            } catch (e: Exception) {
                Log.w("PF:saf", "folder picker: $e")
                wait.countDown()
            }
        }
        wait.await(PICK_WAIT_MIN, TimeUnit.MINUTES)
        latch = null
        return picked
    }

    // True: the result was for the folder picker.
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST) return false
        picked = if (resultCode == Activity.RESULT_OK) data?.data else null
        latch?.countDown()
        return true
    }
}
