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
// internet access is there that is not metered (or each network with internet access, when the user allowed
// mobile data), also after an app restart and after a phone restart, and stops it when that network goes away.
object UploadScheduler {
    private const val JOB_ID = 51201

    fun supported(): Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE

    // Makes sure that the job is scheduled when rows can upload. [restart] schedules it again with the settings of
    // now (the network rule changed). Android accepts the schedule only while the app is open; if it refuses, a
    // notification asks the user to open the app.
    fun ensure(context: Context, restart: Boolean = false): Boolean {
        if (!supported()) return false
        Transfers.init(context)
        val db = Transfers.db
        val server = Transfers.mapperUrl
        val user = Transfers.tokens.user
        val js = context.getSystemService(JobScheduler::class.java)
        if (db.nextUpload(server, user) == null) return false
        if (!restart && js.getPendingJob(JOB_ID) != null) {
            UploadJobService.wake()
            return true
        }
        val need = NetworkRule.need(Transfers.allowMetered)
        val network = NetworkRequest.Builder().apply {
            if (need.internet) addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            if (need.validated) addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            if (need.unmetered) addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        }.build()
        val bytes = db.inStates(St.UPLOADABLE).filter { it.server == server && it.user == user }.sumOf { maxOf(0L, it.size - it.uploadedBytes) }
        val ok = try {
            @Suppress("NewApi")
            val info = JobInfo.Builder(JOB_ID, ComponentName(context, UploadJobService::class.java))
                .setUserInitiated(true)
                .setPersisted(true)
                .setRequiredNetwork(network)
                .setEstimatedNetworkBytes(0, maxOf(1L, bytes))
                .build()
            js.schedule(info) == JobScheduler.RESULT_SUCCESS
        } catch (e: Exception) {
            Log.w(Transfers.TAG, "upload job not scheduled: $e")
            false
        }
        if (ok) Notifier.cancelOpenApp(context) else Notifier.openApp(context)
        return ok
    }
}

class UploadJobService : JobService() {
    @Volatile
    private var stoppedBySystem = false

    override fun onStartJob(params: JobParameters): Boolean {
        Transfers.init(this)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            setNotification(params, Notifier.PROGRESS_ID, Notifier.progress(this, null), JOB_END_NOTIFICATION_POLICY_REMOVE)
        }
        stoppedBySystem = false
        Thread({ work(params) }, "pf-upload").start()
        return true
    }

    // Android stops the job: the network rule is not met any more, or the system needs the resources. True: run
    // the job again later. The row's state is in the queue and the offset is on the server.
    override fun onStopJob(params: JobParameters): Boolean {
        stoppedBySystem = true
        wake()
        return true
    }

    private fun work(params: JobParameters) {
        val db = Transfers.db
        val server = Transfers.mapperUrl
        val user = Transfers.tokens.user
        val allowMetered = Transfers.allowMetered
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
        var blockedByRule = false
        val stop = {
            if (vpn && !stoppedBySystem && !NetworkRule.allows(has(active()), allowMetered)) blockedByRule = true
            stoppedBySystem || blockedByRule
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
        // socket error, thus the answer waits for that report. The upload's network is the job's network, or the
        // phone's network when a VPN is on.
        val online = {
            if (!stoppedBySystem) Thread.sleep(NETWORK_REPORT_MS)
            val used = if (network != null && !vpn) cm.getNetworkCapabilities(network) else active()
            NetworkRule.allows(has(used), allowMetered)
        }
        val uploader = Uploader(db, { Transfers.client(it, http) }, waiter, stop, online = online)
        val end = try {
            uploader.runQueue(server, user)
        } catch (e: Exception) {
            Log.e(Transfers.TAG, "upload job", e)
            null
        }
        Transfers.onRow = null
        Log.i(Transfers.TAG, "upload job end: $end, uploaded ${uploader.uploaded}")
        if (uploader.uploaded > 0) {
            Notifier.uploaded(this, uploader.uploaded)
            Transfers.emit(mapOf("type" to "phase", "phase" to "upload_done", "count" to uploader.uploaded))
            JobPoll.ensure(this)
        }
        if (stoppedBySystem) return // Android runs the job again by itself (onStopJob gave true)
        when (end) {
            QueueEnd.SIGN_IN -> {
                Transfers.signInNeeded()
                jobFinished(params, false)
            }
            QueueEnd.EMPTY -> {
                jobFinished(params, false)
                // A row that came at the same moment as the end of the job.
                if (db.nextUpload(server, user) != null) UploadScheduler.ensure(this, restart = true)
            }
            // The network rule is not met on the VPN, or an error that is not expected: try again later.
            else -> jobFinished(params, true)
        }
    }

    companion object {
        private val lock = Any()
        private var woken = false
        private const val NETWORK_REPORT_MS = 1500L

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
