package org.outernet.placeframe.placeframe_mobile.transfer

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.storage.StorageManager
import android.util.Log
import java.io.File
import java.io.IOException
import org.json.JSONObject

// The camera that the app is connected to now, and the sources that this build has. One camera at a time. All
// calls to the source run on one thread (TransferPlugin's camera thread, or the copy thread while a copy runs), so
// the camera never gets two requests at the same time.
object Cameras {
    const val DEFAULT_FAKE_URL = "http://10.0.2.2:8765" // the fake camera on the computer that runs the emulator

    // How a source is made. A new source (the cable, the Insta360 SDK) adds its line here.
    val factories: MutableMap<String, (Context, Map<String, Any?>) -> CameraSource> = mutableMapOf<String, (Context, Map<String, Any?>) -> CameraSource>(
        "fake" to { _, options -> FakeCameraSource((options["url"] as? String)?.trimEnd('/') ?: DEFAULT_FAKE_URL) },
        "saf" to { context, options ->
            SafCameraSource(context.applicationContext, SafPicker, options, onDrive = { Transfers.emit(mapOf("type" to "camera", "state" to it)) })
        },
    ).apply {
        // The Insta360 SDK over Wi-Fi: only in a build with the SDK, and only on a phone that can run it.
        Insta360Sdks.factory()?.let { put("insta360", it) }
    }

    @Volatile var source: CameraSource? = null
    @Volatile var info: CameraInfo? = null

    // Held by the thread that talks to the camera.
    val lock = Any()

    // The sources for the screen: id, the button's text, and if this build can use it.
    fun sources(context: Context): List<Map<String, Any?>> {
        val debug = context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0
        fun line(id: String, label: String, note: String?) =
            mapOf("id" to id, "label" to label, "available" to (id in factories && note == null), "note" to note)
        return listOfNotNull(
            // needs_consent: the app asks for the consent to the Insta360 SDK before it connects (Insta360Consent).
            line("insta360", "Insta360 camera over Wi-Fi", if ("insta360" in factories) null else "Not in this build.") +
                mapOf("needs_consent" to ("insta360" in factories && !Insta360Consent.given(context))),
            // ready: the phone sees a removable drive now (the camera on the cable, or a card reader). The screen
            // then starts with this source, not with the Wi-Fi search.
            line("saf", "Use a cable or a card", if ("saf" in factories) null else "Not in this build.") + mapOf("ready" to (SafPicker.drive() != null)),
            // The fake camera of the tests: never in a release build.
            if (debug) line("fake", "Test camera", null) else null,
        )
    }

    fun make(context: Context, id: String, options: Map<String, Any?>): CameraSource {
        val debug = context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0
        val f = factories[id]
        if (f == null || (id == "fake" && !debug)) throw CameraException(CameraErr.NOT_IN_BUILD, "This source is not in this build.")
        return f(context, options)
    }

    fun disconnect() {
        val s = source
        source = null
        info = null
        try {
            s?.disconnect()
        } catch (e: Exception) {
            Log.w(Transfers.TAG, "camera disconnect: $e")
        }
    }
}

// The phone's storage through Android: the bytes that the app can get (Android can delete other apps' caches for it).
class AndroidSpace(context: Context) : Space {
    private val dir = context.noBackupFilesDir
    private val sm = context.getSystemService(StorageManager::class.java)

    override fun free(): Long = try {
        if (Build.VERSION.SDK_INT >= 26) sm.getAllocatableBytes(sm.getUuidForPath(dir)) else dir.usableSpace
    } catch (e: IOException) {
        dir.usableSpace
    }

    override fun reserve(file: File, bytes: Long) {
        try {
            if (Build.VERSION.SDK_INT >= 26) sm.allocateBytes(sm.getUuidForPath(dir), bytes)
        } catch (e: IOException) {
            Log.w(Transfers.TAG, "reserve $bytes bytes: $e")
        }
    }
}

// The texts of the copy for the notifications. The same sentences are in lib/import_speech.dart for the app's voice.
object CopyText {
    private fun recordings(n: Int) = if (n == 1) "1 recording" else "$n recordings"

    fun title(end: CopyEnd): String = when (end.reason) {
        CopyEndReason.DONE -> if (end.failed == 0) "The recordings are on the phone" else "The copy from the camera has a problem"
        CopyEndReason.STORAGE_FULL -> "The phone's storage is full"
        else -> "The camera is not connected"
    }

    fun text(end: CopyEnd, cable: Boolean): String = when (end.reason) {
        CopyEndReason.DONE ->
            (if (end.copied == end.total && end.total > 1) "All ${end.total} recordings are on the phone." else "${recordings(end.copied)} of ${end.total} ${if (end.copied == 1) "is" else "are"} on the phone.") +
                (if (end.failed > 0) " ${recordings(end.failed)} could not be copied." else "") + " You can turn the camera off."
        CopyEndReason.STORAGE_FULL -> "${end.copied} of ${recordings(end.total)} ${if (end.copied == 1) "is" else "are"} on the phone. Make space on the phone and open Import to continue."
        else -> "${end.copied} of ${recordings(end.total)} ${if (end.copied == 1) "is" else "are"} on the phone. " +
            (if (cable) "Connect the cable again and open Import to continue." else "Turn the camera on and open Import to continue.")
    }
}

// Phase A of an import in the background: a foreground service of type connectedDevice, so Android keeps the copy
// running when the user leaves the app. It copies the queue's rows of the connected camera (Copier), shows the
// progress as a notification, and at the end disconnects from the camera and tells the screens (event "phase").
class CopyService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Transfers.init(this)
        val first = progress(this, null, 0, 0)
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTE_ID, first, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        } else {
            startForeground(NOTE_ID, first)
        }
        synchronized(CopyService) {
            if (thread?.isAlive != true) {
                stop = false
                thread = Thread({ work() }, "pf-copy").apply { start() }
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        stop = true
        super.onDestroy()
    }

    private fun work() {
        val wake = getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "placeframe:copy")
        wake.acquire(12 * 3600_000L)
        try {
            val source = Cameras.source
            val info = Cameras.info
            if (source == null || info == null) return
            val db = Transfers.db
            val copier = Copier(db, Transfers.importsDir(), AndroidSpace(this), stopped = { stop }, onCopied = {
                // The upload of this recording can start while the next one is copied.
                UploadScheduler.ensure(this)
            }, log = { Log.w(Transfers.TAG, it) })
            val rows = copier.pending(source.id, info.serial)
            if (rows.isEmpty()) return
            val ids = rows.map { it.id }
            Transfers.emit(mapOf("type" to "phase", "phase" to "copy_started", "count" to rows.size, "bytes" to rows.sumOf { it.size - it.copiedBytes }))
            val manager = getSystemService(NotificationManager::class.java)
            var shown = -1
            Transfers.onCopyRow = { r ->
                val at = ids.indexOf(r.id)
                val percent = if (r.size <= 0) 0 else (r.copiedBytes * 100 / r.size).toInt()
                if (at >= 0 && r.state == St.COPYING && at * 1000 + percent != shown) {
                    shown = at * 1000 + percent
                    manager.notify(NOTE_ID, progress(this, r, at + 1, ids.size))
                }
            }
            val end = synchronized(Cameras.lock) { copier.run(source, info.serial) }
            Log.i(Transfers.TAG, "copy end: $end")
            // At the end the phone leaves the camera: its normal Wi-Fi comes back.
            if (end.reason != CopyEndReason.STOPPED) Cameras.disconnect()
            Transfers.copyEnded(end, cable = source.id == "saf")
        } catch (e: Exception) {
            Log.e(Transfers.TAG, "copy", e)
        } finally {
            Transfers.onCopyRow = null
            if (wake.isHeld) wake.release()
            synchronized(CopyService) { thread = null }
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
        }
    }

    companion object {
        const val NOTE_ID = 5141
        private const val CHANNEL = "pf_copy_progress"
        @Volatile private var thread: Thread? = null
        @Volatile private var stop = false

        val running: Boolean get() = thread?.isAlive == true

        // Starts the copy when a camera is connected and rows wait for it. Called while the app is open (Android
        // lets an app start a foreground service only then).
        fun ensure(context: Context): Boolean {
            val source = Cameras.source ?: return false
            val info = Cameras.info ?: return false
            if (Transfers.db.inStates(Copier.COPY_STATES).none { it.source == source.id && (it.cameraSerial ?: "") == info.serial }) return false
            if (running) return true
            return try {
                context.startForegroundService(Intent(context, CopyService::class.java))
                true
            } catch (e: Exception) {
                Log.w(Transfers.TAG, "copy service not started: $e")
                false
            }
        }

        // "Copying 2 of 3, 64 percent."
        fun progress(c: Context, row: Row?, at: Int, total: Int): Notification {
            c.getSystemService(NotificationManager::class.java)
                .createNotificationChannel(NotificationChannel(CHANNEL, "Copy from the camera", NotificationManager.IMPORTANCE_LOW))
            val percent = if (row == null || row.size <= 0) 0 else (row.copiedBytes * 100 / row.size).toInt()
            val open = c.packageManager.getLaunchIntentForPackage(c.packageName)?.let {
                PendingIntent.getActivity(c, 0, it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            }
            return Notification.Builder(c, CHANNEL)
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setContentTitle("Copying from the camera")
                .setContentText(if (row == null) "Starting. Keep the camera on and near the phone." else "Copying $at of $total, $percent percent.")
                .setProgress(100, percent, row == null)
                .setOnlyAlertOnce(true)
                .setOngoing(true)
                .setContentIntent(open)
                .build()
        }
    }
}

// The end of a copy as the screens get it (event "phase" and method takeCopyNotice).
fun CopyEnd.toMap(cable: Boolean): Map<String, Any?> = mapOf(
    "type" to "phase", "phase" to "copy_done", "reason" to reason, "copied" to copied, "waiting" to waiting,
    "failed" to failed, "total" to total, "cable" to cable,
)

fun copyEndJson(m: Map<String, Any?>): String = JSONObject(m).toString()

fun copyEndFromJson(s: String): Map<String, Any?> = JSONObject(s).let { j -> j.keys().asSequence().associateWith { j.get(it) } }
