package org.outernet.placeframe.placeframe_mobile.llm

import android.content.Context
import android.util.Log
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.Data
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequest
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import okhttp3.OkHttpClient
import okhttp3.Request
import org.outernet.placeframe.placeframe_mobile.transfer.TokenSource
import org.outernet.placeframe.placeframe_mobile.transfer.Transfers

// The download of the voice model file from the Placeframe server (GET {map updater}/api/voice/models/{id}/file):
// only on an unmetered network (Wi-Fi), resumed with HTTP Range after a cut, checked with the SHA-256 of the
// server's manifest, stored in the app's no-backup files folder (never in a backup). The user starts it in Settings
// after a free-space check and an approval; it never starts by itself.
//
// Files: <noBackupFilesDir>/voice_models/<file>.part while it loads, <file> when the SHA-256 is right. A wrong
// SHA-256 deletes the part file (the next try starts from 0).
object ModelDownload {
    const val TAG = "PFLlm"
    const val WORK = "voice-model-download"
    // Free space needed besides the file: the runtime's GPU cache and working files.
    const val WORKING_BYTES = 1_000_000_000L

    fun dir(context: Context) = File(context.noBackupFilesDir, "voice_models")

    // Method channel calls of 'placeframe/llm' that are not model calls (LocalLlm.handle forwards them).
    fun handle(context: Context, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "model_dir" -> result.success(dir(context).absolutePath)
            "download" -> {
                val req = request(call.argument<String>("url")!!, call.argument<String>("file")!!, call.argument<String>("sha256")!!,
                    (call.argument<Number>("bytes") ?: 0).toLong())
                WorkManager.getInstance(context).enqueueUniqueWork(WORK, ExistingWorkPolicy.KEEP, req)
                result.success(true)
            }
            "download_cancel" -> {
                WorkManager.getInstance(context).cancelUniqueWork(WORK)
                result.success(true)
            }
            "download_state" -> result.success(state(context, call.argument<String>("file") ?: ""))
            "delete_model" -> {
                WorkManager.getInstance(context).cancelUniqueWork(WORK)
                LocalLlm.instance?.unload("deleted")
                val d = dir(context)
                val n = d.listFiles()?.count { it.delete() } ?: 0
                File(context.noBackupFilesDir, "llm_cache").deleteRecursively()
                result.success(n)
            }
            else -> result.notImplemented()
        }
    }

    // The work request: unmetered network only (WorkManager waits for Wi-Fi), retried with a back-off.
    fun request(url: String, file: String, sha256: String, bytes: Long): OneTimeWorkRequest =
        OneTimeWorkRequestBuilder<ModelDownloadWorker>()
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.UNMETERED).setRequiresStorageNotLow(true).build())
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
            .setInputData(Data.Builder().putString("url", url).putString("file", file).putString("sha256", sha256).putLong("bytes", bytes).build())
            .addTag(WORK)
            .build()

    // {state: none|waiting|running|done|failed, done_bytes, bytes, error}: the work state and the files.
    fun state(context: Context, file: String): Map<String, Any?> {
        val d = dir(context)
        val f = File(d, file)
        val part = File(d, "$file.part")
        val infos = try {
            WorkManager.getInstance(context).getWorkInfosForUniqueWork(WORK).get(2, TimeUnit.SECONDS)
        } catch (_: Exception) {
            emptyList()
        }
        val w = infos.lastOrNull()
        val s = when {
            file.isNotEmpty() && f.isFile -> "done"
            w == null -> "none"
            w.state == WorkInfo.State.ENQUEUED || w.state == WorkInfo.State.BLOCKED -> "waiting"
            w.state == WorkInfo.State.RUNNING -> "running"
            w.state == WorkInfo.State.FAILED -> "failed"
            else -> "none"
        }
        val err = w?.outputData?.getString("error") ?: w?.progress?.getString("error")
        return mapOf("state" to s, "done_bytes" to (if (f.isFile) f.length() else part.length()), "path" to f.absolutePath,
            "error" to err, "stop_reason" to (w?.stopReason ?: 0))
    }
}

// The bytes of one download. Pure: no Android, so unit tests run it against a test server.
class ModelFetcher(private val http: OkHttpClient, private val tokens: TokenSource?) {
    class Wrong(message: String) : Exception(message) // a final failure: no retry (wrong SHA-256, 404, size)

    // Loads [url] into [dest] (through [dest].part), resumes a part file with Range, checks [sha256] and [bytes].
    // [progress] gets the bytes on the phone. [stop] is checked between blocks. Returns the file.
    fun fetch(url: String, dest: File, sha256: String, bytes: Long, progress: (Long) -> Unit = {}, stop: () -> Boolean = { false }): File {
        if (dest.isFile && dest.length() == bytes) return dest
        dest.parentFile?.mkdirs()
        val part = File(dest.path + ".part")
        if (bytes > 0 && part.length() > bytes) part.delete()
        var have = part.length()
        var token = tokens?.token()
        var tries = 0
        while (true) {
            val b = Request.Builder().url(url)
            if (token != null) b.header("Authorization", "Bearer $token")
            if (have > 0) b.header("Range", "bytes=$have-")
            http.newCall(b.build()).execute().use { r ->
                if (r.code == 401 && tokens != null && tries++ == 0) {
                    token = tokens.refreshAfter401(token ?: "")
                    return@use
                }
                if (r.code == 404) throw Wrong("http_404")
                if (r.code == 416) { // the part is complete or wrong: start again
                    part.delete()
                    have = 0
                    return@use
                }
                if (!r.isSuccessful) throw IOException("http_${r.code}")
                val append = r.code == 206 && have > 0
                if (!append) have = 0
                val body = r.body ?: throw IOException("no body")
                FileOutputStream(part, append).use { out ->
                    body.byteStream().use { inp ->
                        val buf = ByteArray(1 shl 16)
                        var last = 0L
                        while (true) {
                            if (stop()) throw IOException("stopped")
                            val n = inp.read(buf)
                            if (n < 0) break
                            out.write(buf, 0, n)
                            have += n
                            if (have - last >= 8_000_000) {
                                last = have
                                progress(have)
                            }
                        }
                    }
                }
                progress(have)
                if (bytes > 0 && have < bytes) throw IOException("cut at $have of $bytes")
                val got = sha256Of(part)
                if (!got.equals(sha256, ignoreCase = true) || (bytes > 0 && part.length() != bytes)) {
                    part.delete()
                    throw Wrong("sha256_mismatch")
                }
                if (!part.renameTo(dest)) throw IOException("rename failed")
                return dest
            }
        }
    }

    companion object {
        fun sha256Of(f: File): String {
            val md = MessageDigest.getInstance("SHA-256")
            f.inputStream().use { s ->
                val buf = ByteArray(1 shl 20)
                while (true) {
                    val n = s.read(buf)
                    if (n < 0) break
                    md.update(buf, 0, n)
                }
            }
            return md.digest().joinToString("") { "%02x".format(it) }
        }
    }
}

// The WorkManager job of one model download. A cut connection: retry (resume). A wrong file: fail, no retry.
class ModelDownloadWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result {
        val url = inputData.getString("url") ?: return Result.failure()
        val file = inputData.getString("file") ?: return Result.failure()
        val sha = inputData.getString("sha256") ?: return Result.failure()
        val bytes = inputData.getLong("bytes", 0)
        Transfers.init(applicationContext)
        val http = OkHttpClient.Builder().readTimeout(60, TimeUnit.SECONDS).build()
        val dest = File(ModelDownload.dir(applicationContext), file)
        val free = LocalLlm.freeBytes(dest.parentFile!!)
        val need = bytes - File(dest.path + ".part").length() + ModelDownload.WORKING_BYTES
        if (free < need) return Result.failure(Data.Builder().putString("error", "no_space").build())
        return try {
            ModelFetcher(http, Transfers.tokens).fetch(url, dest, sha, bytes, progress = { have ->
                setProgressAsync(Data.Builder().putLong("done_bytes", have).putLong("bytes", bytes).build())
                LocalLlm.instance?.emit(mapOf("type" to "download", "done_bytes" to have, "bytes" to bytes))
            }, stop = { isStopped })
            LocalLlm.instance?.emit(mapOf("type" to "download_done", "path" to dest.absolutePath))
            Result.success()
        } catch (e: ModelFetcher.Wrong) {
            Log.w(ModelDownload.TAG, "model download failed: ${e.message}")
            LocalLlm.instance?.emit(mapOf("type" to "download_failed", "error" to e.message))
            Result.failure(Data.Builder().putString("error", e.message).build())
        } catch (e: Exception) {
            Log.w(ModelDownload.TAG, "model download cut: ${e.message}; retry")
            if (runAttemptCount >= 20) Result.failure(Data.Builder().putString("error", "too_many_tries").build()) else Result.retry()
        }
    }
}
