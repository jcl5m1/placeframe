package org.outernet.placeframe.placeframe_mobile.transfer

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import java.io.File
import java.io.IOException
import okhttp3.OkHttpClient

// The parts of the recording transfer that live as long as the app process: the queue, the token store, the
// settings, and the events for the screens. The upload job, the job state poll and the platform channel use it.
object Transfers {
    const val TAG = "PFTransfer"
    private lateinit var app: Context
    private val main = Handler(Looper.getMainLooper())
    private val http by lazy { OkHttpClient() }
    private val pollLock = Any()

    // The screens' event stream (platform channel placeframe/transfer/events). Called on the main thread.
    @Volatile
    var sink: ((Map<String, Any?>) -> Unit)? = null

    // The upload job listens here for the progress of its row.
    @Volatile
    var onRow: ((Row) -> Unit)? = null

    // The copy service listens here for the progress of its row.
    @Volatile
    var onCopyRow: ((Row) -> Unit)? = null

    val db: TransferDb get() = TransferDb.get(app)
    val tokens: TokenStore by lazy { TokenStore(EncryptedKv(app)) }
    private val prefs: SharedPreferences by lazy { app.getSharedPreferences("pf_transfer", Context.MODE_PRIVATE) }

    @Synchronized
    fun init(context: Context) {
        if (::app.isInitialized) return
        app = context.applicationContext
        db.onChange = { id, row ->
            if (row != null) onRow?.invoke(row)
            if (row != null) onCopyRow?.invoke(row)
            emit(if (row == null) mapOf("type" to "removed", "id" to id) else mapOf("type" to "row", "row" to row.toMap()))
        }
        // A new process has no copy thread: a row that was in the middle of its copy waits for the camera. The bytes
        // that are on the phone stay, and the copy continues from them when the camera is connected again.
        db.inStates(listOf(St.COPYING)).forEach { r -> db.move(r.id, listOf(St.COPYING), St.COPY_WAITING) { error(Err.CAMERA_GONE, Copier.CAMERA_GONE_TEXT) } }
    }

    fun emit(event: Map<String, Any?>) {
        main.post { sink?.invoke(event) }
    }

    // An older build had the setting "Upload recordings on mobile data". The app ignores it and deletes it. True
    // one time when it was on: the upload job that Android has can still have the old network rule.
    fun dropOldSettings(): Boolean = dropOldSettings(prefs)

    // The map updater that the signed-in user uses now. Rows of another server wait.
    var mapperUrl: String
        get() = prefs.getString("mapper_url", "") ?: ""
        set(v) = prefs.edit().putString("mapper_url", v).apply()

    // The copies of the recordings: app-private storage, not in Android's cloud backup.
    fun importsDir(): File = File(app.noBackupFilesDir, "imports").apply { mkdirs() }

    fun client(server: String, http: OkHttpClient = this.http) = UploadClient(server, tokens, http)

    // The session ended while recordings wait: one notification, and one spoken line when the app is open.
    fun signInNeeded() {
        prefs.edit().putBoolean("sign_in_notice", true).apply()
        Notifier.signIn(app)
        emit(mapOf("type" to "sign_in_needed"))
    }

    // True one time after signInNeeded: the screen then says the line.
    fun takeSignInNotice(): Boolean {
        val v = prefs.getBoolean("sign_in_notice", false)
        if (v) prefs.edit().putBoolean("sign_in_notice", false).apply()
        return v
    }

    // The user signed in: the rows that waited for it continue.
    fun signedIn(user: String) {
        prefs.edit().putBoolean("sign_in_notice", false).apply()
        Notifier.cancelSignIn(app)
        Uploader.signedIn(db, user)
        UploadScheduler.ensure(app)
        JobPoll.ensure(app)
    }

    // The copy from the camera ended. The screens get the event; the notification is for a user who left the app.
    // The end is also kept, so the app can say it when the user opens the app again (takeCopyNotice).
    fun copyEnded(end: CopyEnd, cable: Boolean) {
        val event = end.toMap(cable)
        prefs.edit().putString("copy_notice", copyEndJson(event)).apply()
        Notifier.copyEnd(app, end, cable)
        emit(event)
    }

    // The last copy end that the app did not say yet, one time.
    fun takeCopyNotice(): Map<String, Any?>? {
        val v = prefs.getString("copy_notice", null) ?: return null
        prefs.edit().remove("copy_notice").apply()
        Notifier.cancelCopyEnd(app)
        return try {
            copyEndFromJson(v)
        } catch (e: Exception) {
            null
        }
    }

    // Asks the server for the job states of the uploaded recordings. True while a row is in 'processing'.
    fun pollJobs(): Boolean = synchronized(pollLock) {
        try {
            db.removeOldDone()
            val notices = JobPoller(db) { client(it) }.poll(mapperUrl, tokens.user)
            notices.forEach { n ->
                Notifier.job(app, n)
                emit(mapOf("type" to "job", "id" to n.rowId, "ok" to n.ok, "text" to n.text))
            }
            // A recording that the server lost goes to the upload again.
            UploadScheduler.ensure(app)
        } catch (e: SignInNeeded) {
            Log.i(TAG, "job poll: no session")
        } catch (e: IOException) {
            Log.i(TAG, "job poll: ${e.message}")
        }
        db.inStates(listOf(St.PROCESSING)).isNotEmpty()
    }
}

// The token storage on the phone: EncryptedSharedPreferences (the key is in the Android Keystore).
class EncryptedKv(context: Context) : KeyValue {
    private val prefs: SharedPreferences = open(context)

    override fun get(key: String): String? = prefs.getString(key, null)

    override fun put(values: Map<String, String?>) {
        val e = prefs.edit()
        values.forEach { (k, v) -> if (v == null) e.remove(k) else e.putString(k, v) }
        e.commit()
    }

    private fun open(context: Context): SharedPreferences {
        fun encrypted() = EncryptedSharedPreferences.create(
            context,
            FILE,
            MasterKey.Builder(context).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build(),
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
        )
        return try {
            encrypted()
        } catch (e: Exception) {
            // The file cannot be read with the phone's key (for example after a restore to a new phone): start
            // with an empty file. The user signs in again.
            Log.w(Transfers.TAG, "token storage: ${e.message}; starting empty")
            context.deleteSharedPreferences(FILE)
            try {
                encrypted()
            } catch (e2: Exception) {
                // A phone whose keystore does not work: app-private storage without encryption, so the sign-in
                // still works.
                Log.w(Transfers.TAG, "token storage without encryption: ${e2.message}")
                context.getSharedPreferences(FILE + "_plain", Context.MODE_PRIVATE)
            }
        }
    }

    private companion object {
        const val FILE = "pf_tokens"
    }
}

// The notifications of the upload: the progress (with Pause), the end of the upload, the result of the server's
// job, and "Sign in again". TalkBack reads them.
object Notifier {
    const val PROGRESS_ID = 5121
    private const val SIGN_IN_ID = 5122
    private const val DONE_ID = 5123
    private const val OPEN_ID = 5124
    private const val COPY_ID = 5142
    private const val JOB_BASE_ID = 600_000
    private const val PROGRESS = "pf_upload_progress"
    private const val RESULTS = "pf_upload_results"
    const val ACTION_PAUSE = "org.outernet.placeframe.transfer.PAUSE"

    private fun manager(c: Context): NotificationManager {
        val m = c.getSystemService(NotificationManager::class.java)
        m.createNotificationChannel(NotificationChannel(PROGRESS, "Recording upload", NotificationManager.IMPORTANCE_LOW))
        m.createNotificationChannel(NotificationChannel(RESULTS, "Upload results", NotificationManager.IMPORTANCE_DEFAULT))
        return m
    }

    private fun open(c: Context): PendingIntent? = c.packageManager.getLaunchIntentForPackage(c.packageName)?.let {
        PendingIntent.getActivity(c, 0, it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    // "Uploading VID_1.insv. 64 percent. 2 more recordings wait."
    fun progress(c: Context, row: Row?, waiting: Int = 0): Notification {
        manager(c)
        val percent = if (row == null || row.size <= 0) 0 else (row.uploadedBytes * 100 / row.size).toInt()
        val more = when (waiting) {
            0 -> ""
            1 -> " 1 more recording waits."
            else -> " $waiting more recordings wait."
        }
        val pause = PendingIntent.getBroadcast(c, 0, Intent(c, TransferActionReceiver::class.java).setAction(ACTION_PAUSE), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(c, PROGRESS)
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle(if (row == null) "Uploading recordings" else "Uploading ${row.name}")
            .setContentText(if (row == null) "Starting." else "$percent percent.$more")
            .setProgress(100, percent, row == null)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .setContentIntent(open(c))
            .addAction(Notification.Action.Builder(null, "Pause", pause).build())
            .build()
    }

    fun showProgress(c: Context, row: Row, waiting: Int) = manager(c).notify(PROGRESS_ID, progress(c, row, waiting))

    private fun result(c: Context, id: Int, icon: Int, title: String, text: String) {
        manager(c).notify(
            id,
            Notification.Builder(c, RESULTS).setSmallIcon(icon).setContentTitle(title).setContentText(text)
                .setStyle(Notification.BigTextStyle().bigText(text)).setAutoCancel(true).setContentIntent(open(c)).build(),
        )
    }

    fun uploaded(c: Context, count: Int) = result(
        c, DONE_ID, android.R.drawable.stat_sys_upload_done,
        if (count == 1) "1 recording uploaded" else "$count recordings uploaded", "Placeframe now builds the map.",
    )

    fun signIn(c: Context) = result(c, SIGN_IN_ID, android.R.drawable.stat_notify_error, "Sign in again to continue the upload", "Open Placeframe and sign in. The recordings stay on the phone.")

    fun cancelSignIn(c: Context) = manager(c).cancel(SIGN_IN_ID)

    // The job could not start from the background: Android lets the app start it only while the app is open.
    fun openApp(c: Context) = result(c, OPEN_ID, android.R.drawable.stat_sys_upload, "Open Placeframe to continue the upload", "Recordings wait for the upload.")

    fun cancelOpenApp(c: Context) = manager(c).cancel(OPEN_ID)

    fun copyEnd(c: Context, end: CopyEnd, cable: Boolean) = result(
        c, COPY_ID, if (end.reason == CopyEndReason.DONE && end.failed == 0) android.R.drawable.stat_sys_download_done else android.R.drawable.stat_notify_error,
        CopyText.title(end), CopyText.text(end, cable),
    )

    fun cancelCopyEnd(c: Context) = manager(c).cancel(COPY_ID)

    fun job(c: Context, n: JobNotice) = result(
        c, JOB_BASE_ID + (n.rowId % 100_000).toInt(),
        if (n.ok) android.R.drawable.stat_sys_upload_done else android.R.drawable.stat_notify_error,
        if (n.ok) n.text else "Problem with a recording", if (n.ok) "The map is ready in Placeframe." else n.text,
    )
}

// The Pause button of the progress notification: all rows that upload or wait for the upload are paused.
class TransferActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Notifier.ACTION_PAUSE) return
        Transfers.init(context)
        Transfers.db.inStates(St.UPLOADABLE).forEach { Transfers.db.move(it.id, St.UPLOADABLE, St.PAUSED) }
        UploadJobService.wake()
    }
}

// The key of the old setting "Upload recordings on mobile data".
const val OLD_ALLOW_METERED = "allow_metered"

// Deletes the old setting; true when it was on.
fun dropOldSettings(prefs: SharedPreferences): Boolean {
    if (!prefs.contains(OLD_ALLOW_METERED)) return false
    val wasOn = prefs.getBoolean(OLD_ALLOW_METERED, false)
    prefs.edit().remove(OLD_ALLOW_METERED).apply()
    return wasOn
}
