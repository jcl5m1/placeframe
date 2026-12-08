package org.outernet.placeframe.placeframe_mobile.transfer

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

// The platform channel of the recording transfer: placeframe/transfer (methods) and placeframe/transfer/events.
// The screens read the queue and send the user's commands here. The token methods (auth.*) are here too, because
// the token store is the one that the upload job uses.
//
// Methods:
//   unsupported                      -> null, or the reason ("Needs Android 14")
//   queue                            -> all rows
//   enqueue {files: [{path, name?, modified_ms?}] | paths, target: {map_id ("gps") | new_map, folder}, new_name, replace,
//            keep_copy, server, user} -> the row ids. The files are on the phone; the queue owns them from now on.
//   pause, resume, retry, cancel, remove, deleteCopy {id}
//   refresh                          asks the server for the job states now
//   info {id, fields: {map_id | new_map, new_name, folder, replace, location_note}}
//                                    -> {applied, not_applied, sent}: late information for a row (UploadInfo.kt)
//   addToShared {id, map_id}         -> {id, waits_for_camera}: the recording goes to another user's map too,
//                                       with allow_shared, after the user agreed
//   takeSignInNotice                 -> true one time after the session ended while rows wait
//   pickLocalFile                    -> {path, name, size, modified_ms} of a file that the user picked (a copy in
//                                       the app's storage), or null
//   auth.restore, auth.set, auth.token, auth.logout
// Import from a camera (CameraSource.kt, Copier.kt, CopyService.kt):
//   sources                          -> [{id, label, available, note}]: the sources of this build
//   connect {source, options}        -> {model, serial, firmware, battery_percent, waiting}; waiting = the rows of
//                                       this camera whose copy continues now. Events "camera" tell each step.
//   dialogSaid                       the app said the line for the system dialog that comes next
//   list {server, user}              -> {recordings: [{path, name, size, modified_ms, duration_s, supported, note,
//                                       has_thumbnail, queue_state, row_id}], free_bytes}
//   thumbnail {path}                 -> JPEG bytes or null
//   serverCheck {server, files: [{name, size}]} -> the JSON text of the server's answer to POST /uploads/check
//   enqueueCamera {paths, target: {map_id | new_map, folder}, new_name, replace, keep_copy, server, user}
//                                    -> {ids, skipped: [name], missing_bytes}. The copy starts; recordings that
//                                       do not fit on the phone are skipped (the newest ones).
//   disconnect
//   takeCopyNotice                   -> the last "phase copy_done" event that was not said yet, one time, or null
// Events: {type: row, row}, {type: removed, id}, {type: sign_in_needed}, {type: job, id, ok, text},
//         {type: phase, phase: upload_done, count},
//         {type: camera, state: searching | found | connecting | dialog | connected | disconnected | drive_gone |
//          drive_back, detail},
//         {type: phase, phase: copy_started, count, bytes},
//         {type: phase, phase: copy_done, reason: done | camera_gone | storage_full | stopped, copied, waiting,
//          failed, total, cable}
class TransferPlugin(private val activity: Activity, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()
    private val tokenIo = Executors.newSingleThreadExecutor()
    private val cameraIo = Executors.newSingleThreadExecutor() // all calls to the camera, one at a time
    @Volatile private var dialogSaid: CountDownLatch? = null
    private var recordings: List<Recording> = emptyList() // the last list of the connected camera
    private var pick: MethodChannel.Result? = null

    init {
        Transfers.init(activity)
        // The app is open: Android accepts the new schedule. The job gets the rule that allows Wi-Fi only.
        if (Transfers.dropOldSettings()) io.execute { UploadScheduler.ensure(activity.applicationContext, restart = true) }
        SafPicker.attach(activity)
        BtAccess.attach(activity)
        MethodChannel(messenger, "placeframe/transfer").setMethodCallHandler(this)
        EventChannel(messenger, "placeframe/transfer/events").setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        Transfers.sink = { events.success(it) }
    }

    override fun onCancel(arguments: Any?) {
        Transfers.sink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context: Context = activity.applicationContext
        val db = Transfers.db
        // The answer goes back on the main thread. Work with files or the network runs on [io].
        fun background(executor: java.util.concurrent.Executor = io, work: () -> Any?) = executor.execute {
            try {
                // A command with no answer gives Unit, which the channel cannot send: null instead.
                val v = work().takeUnless { it is Unit }
                main.post { result.success(v) }
            } catch (e: Refused) {
                main.post { result.error(e.code, e.message, null) }
            } catch (e: CameraException) {
                main.post { result.error(e.code, e.message, null) }
            } catch (e: InfoRefused) {
                main.post { result.error(e.code, e.message, null) }
            } catch (e: SignInNeeded) {
                main.post { result.error("sign_in", e.message, null) }
            } catch (e: IOException) {
                main.post { result.error("network", e.message, null) }
            } catch (e: Exception) {
                Log.e(Transfers.TAG, call.method, e)
                main.post { result.error("transfer", e.message, null) }
            }
        }
        val id = (call.argument<Number>("id"))?.toLong() ?: 0
        when (call.method) {
            "unsupported" -> result.success(if (UploadScheduler.supported()) null else NEEDS_14)
            "queue" -> background { db.all().map { it.toMap() } }
            "enqueue" -> background { enqueue(context, call) }
            "pause" -> background {
                db.move(id, St.ACTIVE, St.PAUSED)
                UploadJobService.wake()
            }
            "resume" -> background {
                val r = db.get(id)
                if (r != null) db.move(id, listOf(St.PAUSED), if (r.localPath != null && r.copiedBytes >= r.size) St.COPIED else St.SELECTED)
                UploadScheduler.ensure(context)
                CopyService.ensure(context)
            }
            "retry" -> background {
                val r = db.get(id)
                if (r?.errorCode == Err.SIGN_IN && !Transfers.tokens.signedIn) throw Refused("sign_in", Uploader.SIGN_IN_TEXT)
                if (r?.state == St.FAILED && r.errorCode == Err.BAD_COPY) {
                    // The copy from the camera failed: it starts again when the camera is connected.
                    db.move(id, listOf(St.FAILED), St.SELECTED) { error(null, null) }
                    CopyService.ensure(context)
                } else {
                    db.move(id, listOf(St.FAILED, St.UPLOAD_WAITING), St.COPIED) { error(null, null); retries(0); nextTryMs(0) }
                }
                UploadScheduler.ensure(context)
            }
            "cancel" -> background {
                val r = db.get(id)
                if (r != null && db.move(id, St.ACTIVE, St.CANCELLED) { localPath(null) }) r.localPath?.let { File(it).delete() }
                UploadJobService.wake()
            }
            "remove" -> background {
                val r = db.get(id)
                if (r != null && db.remove(id)) r.localPath?.let { File(it).delete() }
            }
            "deleteCopy" -> background {
                val r = db.get(id)
                // Only when the upload does not need the copy any more.
                if (r?.localPath != null && r.state in listOf(St.PROCESSING, St.DONE, St.JOB_FAILED, St.FAILED) &&
                    db.update(id, r.state) { localPath(null) }
                ) {
                    File(r.localPath).delete()
                }
            }
            "refresh" -> background {
                Transfers.pollJobs()
                null
            }
            "info" -> background {
                UploadInfo(db) { Transfers.client(it) }.send(id, call.argument<Map<String, Any?>>("fields") ?: emptyMap())
            }
            "addToShared" -> background {
                val (newId, camera) = UploadInfo(db) { Transfers.client(it) }.addToShared(id, call.argument<String>("map_id") ?: "")
                if (camera) CopyService.ensure(context) else UploadScheduler.ensure(context)
                mapOf("id" to newId, "waits_for_camera" to camera)
            }
            "takeSignInNotice" -> result.success(Transfers.takeSignInNotice())
            "takeCopyNotice" -> result.success(Transfers.takeCopyNotice())
            "sources" -> result.success(Cameras.sources(context))
            // The consent to the Insta360 SDK: "given" true (Agree in the dialog) or false (withdrawn in Settings).
            // Without "given": only the state. A withdrawal ends an Insta360 connection that no copy uses.
            "insta360Consent" -> background(cameraIo) {
                call.argument<Boolean>("given")?.let { given ->
                    Insta360Consent.set(context, given)
                    if (!given && Cameras.source?.id == "insta360" && !CopyService.running) Cameras.disconnect()
                }
                Insta360Consent.state(context) + mapOf("in_build" to ("insta360" in Cameras.factories))
            }
            "dialogSaid" -> {
                dialogSaid?.countDown()
                result.success(null)
            }
            "connect" -> background(cameraIo) { connect(context, call) }
            "list" -> background(cameraIo) { list(call) }
            "thumbnail" -> background(cameraIo) {
                val path = call.argument<String>("path") ?: ""
                if (CopyService.running) null else synchronized(Cameras.lock) { Cameras.source?.thumbnail(path) }
            }
            "serverCheck" -> background {
                val files = (call.argument<List<Map<String, Any?>>>("files") ?: emptyList()).map { (it["name"] as String) to (it["size"] as Number).toLong() }
                val reply = Transfers.client(call.argument<String>("server")?.trimEnd('/') ?: "").checkAll(files)
                if (reply.code != 200) throw IOException(UploadClient.detail(reply))
                reply.body
            }
            "enqueueCamera" -> background(cameraIo) { enqueueCamera(context, call) }
            "disconnect" -> background(cameraIo) {
                // A copy that runs or starts now keeps the camera: it disconnects at its end.
                val (src, info) = Cameras.source to Cameras.info
                val pending = src != null && info != null && db.inStates(Copier.COPY_STATES).any { it.source == src.id && (it.cameraSerial ?: "") == info.serial && it.state != St.COPY_WAITING }
                if (!CopyService.running && !pending) {
                    Cameras.disconnect()
                    Transfers.emit(mapOf("type" to "camera", "state" to "disconnected"))
                }
                null
            }
            "pickLocalFile" -> {
                if (pick != null) return result.error("busy", "The file picker is open already.", null)
                pick = result
                activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*"), PICK_REQUEST)
            }
            "auth.restore" -> background(tokenIo) {
                val user = call.argument<String>("user") ?: ""
                Transfers.mapperUrl = call.argument<String>("mapper_url") ?: ""
                importLegacyToken(context)
                Transfers.tokens.configure(call.argument<String>("token_url") ?: "", call.argument<String>("client_id") ?: "", user.ifEmpty { Transfers.tokens.user })
                // The app is open: the right moment to schedule the job when recordings wait.
                UploadScheduler.ensure(context)
                JobPoll.ensure(context)
                mapOf("signed_in" to Transfers.tokens.signedIn, "refresh_expiry_ms" to Transfers.tokens.refreshExpiryMs)
            }
            "auth.set" -> background(tokenIo) {
                val user = call.argument<String>("user") ?: ""
                Transfers.mapperUrl = call.argument<String>("mapper_url") ?: ""
                Transfers.tokens.set(
                    call.argument<String>("access_token")!!, call.argument<Number>("access_expiry_ms")!!.toLong(),
                    call.argument<String>("refresh_token")!!, call.argument<Number>("refresh_expiry_ms")!!.toLong(),
                    call.argument<String>("token_url") ?: "", call.argument<String>("client_id") ?: "", user,
                )
                Transfers.signedIn(user)
                null
            }
            "auth.token" -> background(tokenIo) {
                val (token, expiry) = Transfers.tokens.tokenWithExpiry()
                mapOf("access_token" to token, "expiry_ms" to expiry, "refresh_expiry_ms" to Transfers.tokens.refreshExpiryMs)
            }
            "auth.logout" -> background(tokenIo) {
                val user = Transfers.tokens.user
                val refresh = Transfers.tokens.clear()
                // The user's recordings stop until the next sign-in. The copies stay on the phone.
                Uploader.waitForSignIn(db, null, user)
                UploadJobService.wake()
                refresh
            }
            else -> result.notImplemented()
        }
    }

    private class Refused(val code: String, message: String) : Exception(message)

    private fun connect(context: Context, call: MethodCall): Map<String, Any?> {
        if (!UploadScheduler.supported()) throw Refused("needs_android_14", NEEDS_14)
        val id = call.argument<String>("source") ?: ""
        fun event(state: String, detail: String? = null) = Transfers.emit(mapOf("type" to "camera", "state" to state, "detail" to detail))
        val connected = Cameras.source
        val known = Cameras.info
        // A copy runs: the camera is connected already and busy.
        if (connected != null && known != null && (CopyService.running || connected.id == id)) {
            if (!CopyService.running) {
                try {
                    return infoMap(context, connected, synchronized(Cameras.lock) { connected.info() }.also { Cameras.info = it })
                } catch (e: CameraException) {
                    Cameras.disconnect()
                }
            } else {
                return infoMap(context, connected, known)
            }
        }
        Cameras.disconnect()
        val source = Cameras.make(context, id, call.argument<Map<String, Any?>>("options") ?: emptyMap())
        val info = source.connect(object : CameraSource.Listener {
            override fun step(step: String, detail: String?) = event(step, detail)

            override fun beforeDialog(kind: String) {
                // The app says what comes and which button to choose, then answers dialogSaid.
                val latch = CountDownLatch(1)
                dialogSaid = latch
                event("dialog", kind)
                latch.await(DIALOG_WAIT_S, TimeUnit.SECONDS)
                dialogSaid = null
            }
        })
        Cameras.source = source
        Cameras.info = info
        event("connected", info.model)
        return infoMap(context, source, info)
    }

    private fun infoMap(context: Context, source: CameraSource, info: CameraInfo): Map<String, Any?> {
        // Rows that waited for this camera continue now.
        val waiting = Transfers.db.inStates(Copier.COPY_STATES).count { it.source == source.id && (it.cameraSerial ?: "") == info.serial }
        if (waiting > 0) main.post { CopyService.ensure(context) }
        return mapOf(
            "source" to source.id, "model" to info.model, "serial" to info.serial, "firmware" to info.firmware,
            "battery_percent" to info.batteryPercent, "waiting" to waiting, "copying" to CopyService.running,
        )
    }

    private fun connected(): Pair<CameraSource, CameraInfo> {
        val source = Cameras.source
        val info = Cameras.info
        if (source == null || info == null) throw CameraException(CameraErr.GONE, Copier.CAMERA_GONE_TEXT)
        return source to info
    }

    private fun list(call: MethodCall): Map<String, Any?> {
        val (source, info) = connected()
        val server = call.argument<String>("server")?.trimEnd('/') ?: ""
        val user = call.argument<String>("user") ?: ""
        // While a copy runs the camera is busy: the last list is shown.
        if (!CopyService.running) recordings = synchronized(Cameras.lock) { source.list() }
        val rows = Transfers.db.all().filter {
            it.server == server && it.user == user && (it.cameraSerial ?: "") == info.serial && it.state !in listOf(St.CANCELLED, St.FAILED, St.JOB_FAILED)
        }
        return mapOf(
            "free_bytes" to AndroidSpace(activity).free(),
            "recordings" to recordings.map { r ->
                val row = rows.lastOrNull { it.name == r.name && it.size == r.size }
                mapOf(
                    "path" to r.path, "name" to r.name, "size" to r.size, "modified_ms" to r.modifiedMs, "duration_s" to r.durationS,
                    "supported" to r.supported, "note" to r.note, "has_thumbnail" to source.hasThumbnail(r.path),
                    "queue_state" to row?.state, "row_id" to row?.id,
                )
            },
        )
    }

    // The Start button: the chosen recordings become queue rows (state selected), oldest first, and the copy starts.
    private fun enqueueCamera(context: Context, call: MethodCall): Map<String, Any?> {
        if (!UploadScheduler.supported()) throw Refused("needs_android_14", NEEDS_14)
        val (source, info) = connected()
        val server = call.argument<String>("server")?.trimEnd('/') ?: ""
        val user = call.argument<String>("user") ?: ""
        if (server.isEmpty() || user.isEmpty()) throw Refused("no_account", "Sign in first.")
        val paths = call.argument<List<String>>("paths") ?: emptyList()
        val chosen = recordings.filter { it.path in paths && it.supported }.sortedBy { it.modifiedMs }
        if (chosen.isEmpty()) throw Refused("nothing", "No recording is selected.")
        val free = AndroidSpace(context).free()
        val sizes = chosen.map { it.size }
        val fit = SpaceRule.fit(sizes, free)
        val missing = SpaceRule.missing(sizes, free)
        if (fit == 0) throw Refused(Err.NO_SPACE, "Not enough space on the phone: ${missing / 1_000_000} megabytes are missing.")
        val target = call.argument<Map<String, Any?>>("target") ?: emptyMap()
        val mapId = target["map_id"] as? String
        val batch = UUID.randomUUID().toString().replace("-", "").take(12)
        val ids = chosen.take(fit).map { r ->
            Transfers.db.insert(
                Row(
                    batch = batch, source = source.id, cameraSerial = info.serial, cameraModel = info.model, cameraPath = r.path,
                    name = r.name, size = r.size, modifiedMs = r.modifiedMs, server = server, user = user,
                    target = Target(
                        mapId = mapId, newMap = mapId == null, group = if (mapId == null) batch else null,
                        folder = target["folder"] as? String ?: "", newName = call.argument<String>("new_name") ?: "",
                        replace = call.argument<Boolean>("replace") ?: false,
                    ),
                    keepCopy = call.argument<Boolean>("keep_copy") ?: false, state = St.SELECTED,
                ),
            )
        }
        main.post { CopyService.ensure(context) }
        return mapOf("ids" to ids, "skipped" to chosen.drop(fit).map { it.name }, "missing_bytes" to missing)
    }

    private fun enqueue(context: Context, call: MethodCall): List<Long> {
        if (!UploadScheduler.supported()) throw Refused("needs_android_14", NEEDS_14)
        val server = call.argument<String>("server")?.trimEnd('/') ?: ""
        val user = call.argument<String>("user") ?: ""
        if (server.isEmpty() || user.isEmpty()) throw Refused("no_account", "Sign in first.")
        val target = call.argument<Map<String, Any?>>("target") ?: emptyMap()
        val mapId = target["map_id"] as? String
        val batch = UUID.randomUUID().toString().replace("-", "").take(12)
        val files = call.argument<List<Map<String, Any?>>>("files")
            ?: call.argument<List<String>>("paths")?.map { mapOf("path" to it) } ?: emptyList()
        val rows = files.map { f ->
            val file = File(f["path"] as String)
            if (!file.isFile) throw Refused("no_file", "The file is not on the phone: ${file.name}")
            val name = (f["name"] as? String) ?: file.name
            if (!name.lowercase().endsWith(".insv")) throw Refused("not_insv", "Not an Insta360 recording: $name. The file name must end with .insv.")
            Row(
                batch = batch, source = (call.argument<String>("source") ?: "local"), name = name, size = file.length(),
                modifiedMs = (f["modified_ms"] as? Number)?.toLong() ?: file.lastModified(), localPath = file.path,
                copiedBytes = file.length(), server = server, user = user,
                target = Target(
                    mapId = mapId, newMap = mapId == null, group = if (mapId == null) batch else null,
                    folder = target["folder"] as? String ?: "", newName = call.argument<String>("new_name") ?: "",
                    replace = call.argument<Boolean>("replace") ?: false,
                ),
                keepCopy = call.argument<Boolean>("keep_copy") ?: false, state = St.COPIED,
            )
        }
        val ids = rows.map { r ->
            val id = Transfers.db.insert(r)
            // The recording was in the queue already: the new copy is not needed.
            if (Transfers.db.get(id)?.localPath != r.localPath && r.localPath!!.startsWith(Transfers.importsDir().path)) File(r.localPath).delete()
            id
        }
        UploadScheduler.ensure(context)
        return ids
    }

    // The refresh token that an older app version kept in Flutter's preferences moves to the token store one
    // time. After that only the token store refreshes.
    private fun importLegacyToken(context: Context) {
        val flutter = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        val token = flutter.getString("flutter.pf_refresh_token", null) ?: return
        val expiry = (flutter.all["flutter.pf_refresh_expiry"] as? Number)?.toLong() ?: 0
        Transfers.tokens.importLegacy(token, expiry)
        flutter.edit().remove("flutter.pf_refresh_token").remove("flutter.pf_refresh_expiry").commit()
    }

    // The answer of Android's file picker. True: the result was for this plugin.
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (SafPicker.onActivityResult(requestCode, resultCode, data)) return true
        if (requestCode != PICK_REQUEST) return false
        val result = pick ?: return true
        pick = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return true
        }
        io.execute {
            try {
                val v = copyIn(uri)
                main.post { result.success(v) }
            } catch (e: Refused) {
                main.post { result.error(e.code, e.message, null) }
            } catch (e: Exception) {
                main.post { result.error("copy", "The file could not be copied: ${e.message}", null) }
            }
        }
        return true
    }

    // Copies the picked file into the app's private storage, as the copy from a camera does.
    private fun copyIn(uri: Uri): Map<String, Any?> {
        val cr = activity.contentResolver
        var name = "recording.insv"
        var modified = System.currentTimeMillis()
        cr.query(uri, null, null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                c.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 }?.let { name = c.getString(it) ?: name }
                c.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED).takeIf { it >= 0 && !c.isNull(it) }?.let { modified = c.getLong(it) }
            }
        }
        name = File(name).name
        if (!name.lowercase().endsWith(".insv")) throw Refused("not_insv", "Not an Insta360 recording: $name. Pick a file that ends with .insv.")
        val out = File(Transfers.importsDir(), "${System.currentTimeMillis()}_$name")
        try {
            (cr.openInputStream(uri) ?: throw IOException("cannot open the file")).use { i -> out.outputStream().use { o -> i.copyTo(o, 1 shl 20) } }
        } catch (e: Exception) {
            out.delete()
            throw e
        }
        return mapOf("path" to out.path, "name" to name, "size" to out.length(), "modified_ms" to modified)
    }

    companion object {
        const val PICK_REQUEST = 5120
        const val NEEDS_14 = "Needs Android 14"
        const val DIALOG_WAIT_S = 8L // at most this long for the app's spoken line before a system dialog
    }
}
