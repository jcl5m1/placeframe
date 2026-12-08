package org.outernet.placeframe.placeframe_mobile.transfer

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.util.Log
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequest
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import java.net.InetAddress
import java.util.concurrent.TimeUnit
import okhttp3.Dns
import okhttp3.OkHttpClient

// Schedules the upload job: a user-initiated data transfer job (Android 14). Android runs it when a network with
// internet access is there that is not metered (never mobile data, and never a metered Wi-Fi), also after an app
// restart and after a phone restart (the job is persisted: Android reads it at the start of the phone and starts it
// when its network is there), and stops it when that network goes away.
//
// The watchdog jobs. When the app's process ends in the middle of the upload job (Android stops the process for
// memory, or the app has a failure), Android 14 makes the job ready again, but it does not always start it: the
// job starts at the next time that the job scheduler looks at it, and that can be minutes later (JobSchedulerService
// onJobCompletedLocked sends no check for the new job; emulator test upload_queue 12-05: 340 s). The app cannot
// schedule a user-initiated job from the background. Thus a second job watches: a normal job with a start delay of
// WATCH_DELAY_MS, which the running upload schedules again every WATCH_RENEW_MS (this moves its start). While the
// upload runs, the watchdog never starts. When the process is gone, the watchdog starts after its delay (the end
// of a delay makes the job scheduler look at that job), and it continues the upload itself, as a normal job.
// Android can hold a normal job back for up to 31 minutes when the user did not open the app for a day or more
// (job batching for apps that are not in the "active" bucket), and it limits one run to 10 minutes; Android then
// runs it again. A watchdog that uploads has the other watchdog job behind it in the same way.
object UploadScheduler {
    const val JOB_ID = 51201
    val WATCH_IDS = intArrayOf(51202, 51203)
    const val WATCH_DELAY_MS = 60_000L
    const val WATCH_RENEW_MS = 20_000L
    private const val KICK_MIN_MS = 10_000L

    @Volatile
    private var lastScheduleMs = 0L

    fun supported(): Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE

    // Makes sure that the job is scheduled when rows can upload. [restart] schedules it again with the settings of
    // now (the network rule changed). Android accepts the schedule only while the app is open; if it refuses, a
    // notification asks the user to open the app.
    //
    // Android has the job, but no upload runs in this process, and the network for it is there: the job is
    // scheduled again. A new schedule makes Android start a job that is ready at once. This is the case after a
    // process end in the middle of the upload (see above) when the user opens the app: the upload continues at
    // once. In the background Android refuses the new schedule and keeps the old job; then the watchdog continues.
    fun ensure(context: Context, restart: Boolean = false): Boolean {
        if (!supported()) return false
        Transfers.init(context)
        val db = Transfers.db
        val server = Transfers.mapperUrl
        val user = Transfers.tokens.user
        val js = context.getSystemService(JobScheduler::class.java)
        if (db.nextUpload(server, user) == null) return false
        val pending = js.getPendingJob(JOB_ID) != null
        if (!restart && pending) {
            UploadJobService.wake()
            val now = System.currentTimeMillis()
            val idle = !UploadJobService.working() && now - lastScheduleMs >= KICK_MIN_MS && networkReady(context)
            if (!idle) return true
            Log.i(Transfers.TAG, "upload job: Android has it, but it does not run: scheduled again")
        }
        if (restart) unwatch(context) // a watchdog that uploads under the old network rule stops
        val bytes = db.inStates(St.UPLOADABLE).filter { it.server == server && it.user == user }.sumOf { maxOf(0L, it.size - it.uploadedBytes) }
        lastScheduleMs = System.currentTimeMillis()
        val ok = try {
            @Suppress("NewApi")
            val info = JobInfo.Builder(JOB_ID, ComponentName(context, UploadJobService::class.java))
                .setUserInitiated(true)
                .setPersisted(true)
                .setRequiredNetwork(network())
                .setEstimatedNetworkBytes(0, maxOf(1L, bytes))
                .build()
            js.schedule(info) == JobScheduler.RESULT_SUCCESS
        } catch (e: Exception) {
            Log.w(Transfers.TAG, "upload job not scheduled: $e")
            false
        }
        // No upload runs in this process: the watchdog starts one if Android does not start the upload job.
        if (!UploadJobService.working()) watch(context, WATCH_IDS[0])
        if (ok) Notifier.cancelOpenApp(context) else if (!pending) Notifier.openApp(context)
        return ok || pending
    }

    private fun network(): NetworkRequest {
        val need = NetworkRule.need
        return NetworkRequest.Builder().apply {
            if (need.internet) addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            if (need.validated) addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            if (need.unmetered) addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        }.build()
    }

    // True when the phone's network of now is one that the upload can use.
    private fun networkReady(context: Context): Boolean {
        val cm = context.getSystemService(ConnectivityManager::class.java)
        return NetworkRule.allows(UploadJobService.has(cm.activeNetwork?.let(cm::getNetworkCapabilities)))
    }

    // Schedules the watchdog job [id] (again): it starts WATCH_DELAY_MS from now, when the upload's network is there.
    fun watch(context: Context, id: Int) {
        try {
            val info = JobInfo.Builder(id, ComponentName(context, UploadJobService::class.java))
                .setMinimumLatency(WATCH_DELAY_MS)
                .setRequiredNetwork(network())
                .build()
            context.getSystemService(JobScheduler::class.java).schedule(info)
        } catch (e: Exception) {
            Log.w(Transfers.TAG, "upload watchdog not scheduled: $e")
        }
    }

    // No row can upload any more (or the network rule changed): no watchdog. [running]: the job of the caller,
    // which ends by itself (a cancel of a running job is a stop by Android).
    fun unwatch(context: Context, running: Int? = null) {
        val js = context.getSystemService(JobScheduler::class.java)
        WATCH_IDS.filter { it != running }.forEach(js::cancel)
    }
}

// The upload job of Android (JOB_ID) and the watchdog jobs (WATCH_IDS) run the same uploader, one at a time in the
// process. The upload job has priority: when it starts while a watchdog uploads, the watchdog stops and the upload
// job continues. A watchdog that starts while an upload runs ends at once.
class UploadJobService : JobService() {
    // One run of the uploader for one job of Android.
    private class Run(val params: JobParameters) {
        val watchdog = params.jobId != UploadScheduler.JOB_ID
        @Volatile var stoppedBySystem = false
        @Volatile var givesWay = false // the upload job of Android started: this run ends
        @Volatile var thread: Thread? = null
    }

    override fun onStartJob(params: JobParameters): Boolean {
        Transfers.init(this)
        val run = Run(params)
        val before: Run?
        synchronized(lock) {
            before = current
            if (before != null && run.watchdog) {
                Log.i(Transfers.TAG, "upload watchdog ${params.jobId}: an upload runs, nothing to do")
                return false
            }
            before?.givesWay = true
            current = run
            runs[params.jobId] = run
        }
        Notifier.cancelOpenApp(this) // an upload runs: the user does not have to open the app
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            setNotification(params, Notifier.PROGRESS_ID, Notifier.progress(this, null), JOB_END_NOTIFICATION_POLICY_REMOVE)
        }
        Log.i(Transfers.TAG, if (run.watchdog) "upload watchdog ${params.jobId} starts: Android did not run the upload job, the watchdog uploads"
            else "upload job starts" + if (before != null) " (takes over from job ${before.params.jobId})" else "")
        wake()
        run.thread = Thread({
            before?.thread?.join(30_000) // one uploader at a time
            work(run)
        }, "pf-upload").apply { start() }
        return true
    }

    // Android stops the job: the network rule is not met any more, or the system needs the resources. True: run
    // the job again later. The row's state is in the queue and the offset is on the server.
    override fun onStopJob(params: JobParameters): Boolean {
        synchronized(lock) { runs[params.jobId] }?.stoppedBySystem = true
        Log.i(Transfers.TAG, "job ${params.jobId} stopped by Android" + if (Build.VERSION.SDK_INT >= 31) ", reason ${params.stopReason}" else "")
        wake()
        return true
    }

    private fun work(run: Run) {
        val params = run.params
        val db = Transfers.db
        val server = Transfers.mapperUrl
        val user = Transfers.tokens.user
        val cm = getSystemService(ConnectivityManager::class.java)
        fun active(): NetworkCapabilities? = cm.activeNetwork?.let(cm::getNetworkCapabilities)
        // The sockets and the name lookups use the network that met the job's rule, so the upload never goes
        // through another network (mobile data, or a camera's Wi-Fi). With a VPN as the phone's network, the
        // upload must go through the VPN (the server can be reachable only there): then the phone's routing is
        // used, and the network rule is checked on the VPN (a VPN is metered when the network under it is).
        val vpn = active()?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        val network = params.network
        val http = OkHttpClient.Builder().apply {
            if (network != null && !vpn) {
                socketFactory(network.socketFactory)
                dns(object : Dns {
                    override fun lookup(hostname: String): List<InetAddress> = network.getAllByName(hostname).toList()
                })
            }
        }.build()
        // The upload's network is the job's network, or the phone's network when a VPN is on.
        fun used(): NetworkCapabilities? = if (network != null && !vpn) cm.getNetworkCapabilities(network) else active()
        // Without a VPN, Android's network rule of the job applies, but a job that Android has from an older build
        // can have a rule that allowed mobile data: the upload also stops on a metered network.
        var blockedByRule = false
        val stop = {
            if (!run.stoppedBySystem && !blockedByRule) {
                val now = has(used())
                if (if (vpn) !NetworkRule.allows(now) else now?.unmetered == false) blockedByRule = true
            }
            run.stoppedBySystem || run.givesWay || blockedByRule
        }
        val waiter = object : Waiter {
            override fun sleep(ms: Long): Boolean {
                val end = System.currentTimeMillis() + ms
                synchronized(lock) {
                    woken = false
                    while (!woken && !stop()) {
                        val left = end - System.currentTimeMillis()
                        if (left <= 0) break
                        (lock as Object).wait(minOf(left, 30_000))
                    }
                }
                return !stop()
            }
        }
        var lastShown = 0L
        Transfers.onRow = { row ->
            val now = System.currentTimeMillis()
            if (row.state == St.UPLOADING && now - lastShown >= 1000) {
                lastShown = now
                val waiting = db.inStates(St.UPLOADABLE).count { it.id != row.id && it.server == server && it.user == user }
                Notifier.showProgress(this, row, waiting)
            }
        }
        // Asked after a connection error or a stop. Android reports the loss of a network a short time after the
        // socket error, thus the answer waits for that report. A report that comes later than this wait: Uploader
        // takes the retry count back (Uploader.LOSS_WINDOW_MS).
        val online = {
            if (!run.stoppedBySystem) Thread.sleep(NETWORK_REPORT_MS)
            NetworkRule.allows(has(used()))
        }
        // While this run works, the watchdog job behind it gets a new start time again and again (UploadScheduler).
        val behind = UploadScheduler.WATCH_IDS.first { it != params.jobId }
        val renew = Thread({
            try {
                while (true) {
                    UploadScheduler.watch(this, behind)
                    Thread.sleep(UploadScheduler.WATCH_RENEW_MS)
                }
            } catch (e: InterruptedException) {
                // the run ended
            }
        }, "pf-upload-watch").apply { isDaemon = true; start() }
        val uploader = Uploader(db, { Transfers.client(it, http) }, waiter, stop, online = online)
        val end = try {
            uploader.runQueue(server, user)
        } catch (e: Exception) {
            Log.e(Transfers.TAG, "upload job", e)
            null
        }
        renew.interrupt()
        renew.join(2_000)
        Transfers.onRow = null
        Log.i(Transfers.TAG, "job ${params.jobId} end: $end, uploaded ${uploader.uploaded}")
        if (uploader.uploaded > 0) {
            Notifier.uploaded(this, uploader.uploaded)
            Transfers.emit(mapOf("type" to "phase", "phase" to "upload_done", "count" to uploader.uploaded))
            JobPoll.ensure(this)
        }
        synchronized(lock) {
            if (current === run) current = null
            if (runs[params.jobId] === run) runs.remove(params.jobId)
        }
        // Android runs the job again by itself (onStopJob gave true). The watchdog behind this run stays: it has
        // the same network rule, and it starts an upload if Android does not start this job again.
        if (run.stoppedBySystem) return
        if (run.givesWay) {
            jobFinished(params, false) // the upload job of Android continues
            return
        }
        when (end) {
            QueueEnd.SIGN_IN -> {
                Transfers.signInNeeded()
                UploadScheduler.unwatch(this, params.jobId)
                jobFinished(params, false)
            }
            QueueEnd.EMPTY -> {
                UploadScheduler.unwatch(this, params.jobId)
                jobFinished(params, false)
                // A row that came at the same moment as the end of the job.
                if (db.nextUpload(server, user) != null) UploadScheduler.ensure(this, restart = true)
            }
            // The network rule is not met (on the VPN, or a metered network), or an error that is not expected: try
            // again later.
            else -> jobFinished(params, true)
        }
    }

    companion object {
        private val lock = Any()
        private var woken = false
        private var current: Run? = null // the run that uploads now, in this process
        private val runs = HashMap<Int, Run>() // by job id, for onStopJob
        private const val NETWORK_REPORT_MS = 1500L

        // True while an uploader works in this process.
        fun working(): Boolean = synchronized(lock) { current != null }

        // Ends the job's wait: the user changed a row (retry, resume, a new recording) or the job must stop.
        fun wake() = synchronized(lock) {
            woken = true
            (lock as Object).notifyAll()
        }

        fun has(c: NetworkCapabilities?): NetworkHas? = c?.let {
            NetworkHas(
                internet = it.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET),
                validated = it.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED),
                unmetered = it.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED),
            )
        }
    }
}

// The state of the server's jobs, about every 15 minutes while rows are in 'processing' and no screen asks.
class JobPollWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result {
        Transfers.init(applicationContext)
        if (!Transfers.pollJobs()) WorkManager.getInstance(applicationContext).cancelUniqueWork(JobPoll.NAME)
        return Result.success()
    }
}

object JobPoll {
    const val NAME = "pf_job_poll"

    // Starts the periodic poll when a row is in 'processing'. A poll that runs already is kept.
    fun ensure(context: Context) {
        Transfers.init(context)
        if (Transfers.db.inStates(listOf(St.PROCESSING)).isEmpty()) return
        val work = PeriodicWorkRequest.Builder(JobPollWorker::class.java, 15, TimeUnit.MINUTES)
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
            .build()
        WorkManager.getInstance(context).enqueueUniquePeriodicWork(NAME, ExistingPeriodicWorkPolicy.KEEP, work)
    }
}
