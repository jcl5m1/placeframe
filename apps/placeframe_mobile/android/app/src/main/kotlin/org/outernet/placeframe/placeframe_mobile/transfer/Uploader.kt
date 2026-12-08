package org.outernet.placeframe.placeframe_mobile.transfer

import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

// Waits between tries. sleep gives false when the job must stop. wake ends a sleep early (the user changed a row).
interface Waiter {
    fun sleep(ms: Long): Boolean
}

enum class QueueEnd { EMPTY, STOPPED, SIGN_IN }

// The upload of the queue's rows to the map updater: one row at a time, oldest first, in pieces, with resume.
// This class has no Android code. The queue state is in TransferDb, and the offset is on the server, so the work
// continues correctly after a process kill at each step.
class Uploader(
    private val db: TransferDb,
    private val client: (server: String) -> UploadClient,
    private val waiter: Waiter,
    private val stop: () -> Boolean,
    private val now: () -> Long = System::currentTimeMillis,
    private val random: () -> Double = Math::random,
    private val pieceSize: Int = UploadClient.PIECE,
    // False when the network that the upload uses is not there (airplane mode, Wi-Fi off, out of range).
    private val online: () -> Boolean = { true },
    // A connection error and the loss of the network that Android reports up to this time later are one event.
    private val lossWindowMs: Long = LOSS_WINDOW_MS,
) {
    private enum class RowEnd { DONE, AGAIN, FAILED, STOPPED, SIGN_IN }

    // The row before the first connection error that counted as a retry while Android still reported the network.
    // Android reports the loss of a network some time after the sockets fail (airplane mode on the emulator: the
    // connection error came first, the report later than the 1.5 s that the job waits for it). Thus one question
    // "is the network there?" at the time of the error is a race. The retry count is kept only if the network
    // stays: when the network is reported as lost within [lossWindowMs] after the error, the row gets its old
    // retry count back and waits for the network (no_network), as if the loss was known at the error.
    private class Counted(val id: Long, val retries: Int, val nextTryMs: Long, val atMs: Long)

    private var counted: Counted? = null
    private var lost = false // the network was asked for at the connection error, and it is gone

    var uploaded = 0 // the rows that this run sent to the end
        private set

    // Works until no row of this server and user can upload.
    fun runQueue(server: String, user: String): QueueEnd {
        db.inStates(listOf(St.UPLOADED)).forEach(::cleanUp)
        while (true) {
            if (stop()) return stopped(null)
            val row = db.nextUpload(server, user) ?: return QueueEnd.EMPTY
            val wait = row.nextTryMs - now()
            if (row.state == St.UPLOAD_WAITING && wait > 0) {
                // The row is read again after the wait: the user can pause, cancel or retry it in this time.
                // Android stops the job in this wait when it reports the loss of the network.
                if (!waiter.sleep(wait)) return stopped(null)
                continue
            }
            val end = try {
                uploadRow(row)
            } catch (e: SignInNeeded) {
                RowEnd.SIGN_IN
            } catch (e: IOException) {
                // No network is a normal wait, not an error of the server or the connection: no retry count.
                if (stop()) {
                    RowEnd.STOPPED
                } else if (!online()) {
                    lost = true
                    RowEnd.STOPPED
                } else {
                    connectionError(row)
                }
            }
            when (end) {
                RowEnd.STOPPED -> return stopped(row.id)
                RowEnd.SIGN_IN -> {
                    waitForSignIn(db, server, user)
                    return QueueEnd.SIGN_IN
                }
                RowEnd.DONE -> uploaded++
                else -> {}
            }
        }
    }

    private fun uploadRow(row: Row): RowEnd {
        val id = row.id
        val file = row.localPath?.let(::File)
        if (file == null || !file.isFile) return fail(id, Err.FILE_GONE, "The copy of the recording is not on the phone.")
        if (file.length() != row.size) return fail(id, Err.FILE_CHANGED, "The recording changed on the phone. Add it again.")
        if (!db.move(id, St.UPLOADABLE, St.UPLOADING)) return RowEnd.AGAIN
        val api = client(row.server)

        var sha = row.sha256
        if (sha == null) {
            sha = hashFile(file) ?: return RowEnd.STOPPED
            if (!db.update(id, St.UPLOADING) { sha256(sha) }) return RowEnd.AGAIN
        }
        var uploadId = row.uploadId
        var offset: Long
        if (uploadId == null) {
            // Does the server have this recording already? Then no second upload. A row for another user's map
            // (allow_shared, #545) is a second upload on purpose: the server has the recording in another map.
            val c = if (row.target.allowShared) null else api.check(row.name, row.size)
            val known = if (c?.code == 200) firstItem(c.body) else null
            when (known?.optString("status")) {
                "uploaded" -> return finish(id, known.optString("upload_id"), text(known, "job_id"))
                "uploading" -> return hold(id, Err.OTHER_DEVICE, "Another device uploads this recording now.", 120_000)
            }
            val r = api.create(row.copy(sha256 = sha))
            if (r.code != 200) return answer(id, r)
            val j = UploadClient.json(r)
            uploadId = j.optString("id")
            offset = j.optLong("offset")
            if (uploadId.isEmpty()) return transient(id, "The server gave no upload id.")
            if (!db.update(id, St.UPLOADING) { uploadId(uploadId); uploadedBytes(offset) }) return RowEnd.AGAIN
        } else {
            // After each interruption the server's offset is the truth.
            val r = api.status(uploadId)
            if (r.code == 404) return startAgain(id)
            if (r.code != 200) return answer(id, r)
            val j = UploadClient.json(r)
            if (j.optBoolean("complete")) return finish(id, uploadId, text(j, "job_id"))
            when (j.optString("state")) {
                "corrupt" -> return corrupt(id)
                "verifying" -> return verify(id, uploadId, api)
            }
            if (!j.has("offset")) return transient(id, "The server's answer was not complete.")
            offset = j.optLong("offset")
        }

        val buf = ByteArray(pieceSize)
        var badSums = 0
        RandomAccessFile(file, "r").use { f ->
            while (true) {
                if (stop()) return RowEnd.STOPPED
                if (offset < 0 || offset > row.size) return startAgain(id)
                if (offset == row.size) return verify(id, uploadId, api)
                val n = minOf(buf.size.toLong(), row.size - offset).toInt()
                f.seek(offset)
                f.readFully(buf, 0, n)
                val r = api.piece(uploadId, offset, buf, n, hex(MessageDigest.getInstance("SHA-256").apply { update(buf, 0, n) }.digest()))
                val j = UploadClient.json(r)
                when (r.code) {
                    200 -> {
                        // An answer that is not the map updater's (a proxy page, a cut body): ask the offset again.
                        if (!j.has("offset")) return transient(id, "The server's answer was not complete.")
                        offset = j.optLong("offset")
                        badSums = 0
                        if (!db.update(id, St.UPLOADING) { uploadedBytes(offset); retries(0); error(null, null) }) return RowEnd.AGAIN
                        if (j.optBoolean("complete")) return finish(id, uploadId, text(j, "job_id"))
                        when (j.optString("state")) {
                            "corrupt" -> return corrupt(id)
                            "verifying" -> return verify(id, uploadId, api)
                        }
                    }
                    // The server has a different offset: continue from there.
                    409 -> {
                        if (!j.has("offset")) return transient(id, UploadClient.detail(r))
                        offset = j.optLong("offset")
                        if (!db.update(id, St.UPLOADING) { uploadedBytes(offset) }) return RowEnd.AGAIN
                    }
                    // The piece arrived damaged: send it again.
                    422 -> if (++badSums >= 5) return transient(id, "The connection damages the data.")
                    404 -> return startAgain(id)
                    410 -> return corrupt(id)
                    else -> return answer(id, r)
                }
            }
        }
        @Suppress("UNREACHABLE_CODE")
        return RowEnd.AGAIN
    }

    // The server checks the SHA-256 of the full file. It answers 'uploaded' (complete) or 'corrupt'.
    private fun verify(id: Long, uploadId: String, api: UploadClient): RowEnd {
        repeat(120) {
            val r = api.status(uploadId)
            if (r.code == 404) return startAgain(id)
            if (r.code != 200) return answer(id, r)
            val j = UploadClient.json(r)
            if (j.optBoolean("complete")) return finish(id, uploadId, text(j, "job_id"))
            if (j.optString("state") == "corrupt") return corrupt(id)
            // A server without the check step: all bytes are there, but it does not say complete.
            if (j.optString("state") != "verifying" && j.optLong("offset") < (db.get(id)?.size ?: 0)) {
                db.update(id, St.UPLOADING) { uploadedBytes(j.optLong("offset")) }
                return RowEnd.AGAIN
            }
            if (!waiter.sleep(5_000)) return RowEnd.STOPPED
        }
        return hold(id, Err.SERVER_BUSY, "The server checks the file.", 60_000)
    }

    // The server has the full file. The copy on the phone goes away only now.
    private fun finish(id: Long, uploadId: String, jobId: String?): RowEnd {
        val size = db.get(id)?.size ?: 0
        val ok = db.move(id, listOf(St.UPLOADING, St.COPIED), St.UPLOADED) {
            uploadId(uploadId)
            uploadedBytes(size)
            job(jobId ?: uploadId, "queued", null)
            error(null, null)
            retries(0)
            nextTryMs(0)
        }
        if (!ok) return RowEnd.AGAIN
        db.get(id)?.let(::cleanUp)
        return RowEnd.DONE
    }

    private fun cleanUp(row: Row) {
        if (row.state != St.UPLOADED) return
        if (!row.keepCopy && row.localPath != null) {
            File(row.localPath).delete()
            db.move(row.id, listOf(St.UPLOADED), St.PROCESSING) { localPath(null) }
        } else {
            db.move(row.id, listOf(St.UPLOADED), St.PROCESSING)
        }
    }

    // The upload is not on the server (404): the next try makes a new upload from offset 0.
    private fun startAgain(id: Long): RowEnd {
        db.update(id, St.UPLOADING) { uploadId(null); uploadedBytes(0) }
        return RowEnd.AGAIN
    }

    // The server's hash of the file was different. One more full upload; a second time is a permanent failure.
    private fun corrupt(id: Long): RowEnd {
        if (db.get(id)?.jobState == "corrupt") return fail(id, Err.CORRUPT, "The server received a damaged file two times.")
        db.update(id, St.UPLOADING) { uploadId(null); uploadedBytes(0); sha256(null); jobState("corrupt", null) }
        return RowEnd.AGAIN
    }

    private fun answer(id: Long, r: HttpReply): RowEnd = when {
        r.code == 429 || r.code == 507 -> hold(id, Err.SERVER_BUSY, UploadClient.detail(r), (r.retryAfterS ?: 300) * 1000)
        r.code >= 500 -> transient(id, "The server has a problem (${r.code}).")
        else -> fail(id, Err.REFUSED, UploadClient.detail(r))
    }

    // A wait that the server asked for, or that is normal. It is not an error and it does not count as a retry.
    private fun hold(id: Long, code: String, text: String, ms: Long): RowEnd {
        db.move(id, listOf(St.UPLOADING), St.UPLOAD_WAITING) { error(code, text); nextTryMs(now() + ms) }
        return RowEnd.AGAIN
    }

    // The network is gone in the middle of the upload. The row waits and continues by itself from the server's
    // offset when the job runs again. The retry count and the retry time do not change.
    private fun waitForNetwork(id: Long) {
        db.move(id, listOf(St.UPLOADING), St.UPLOAD_WAITING) { error(Err.NO_NETWORK, NO_NETWORK_TEXT) }
    }

    // A connection error while Android reports the network: a retry with backoff. The count is not final before
    // the network stayed for [lossWindowMs] (see [counted]).
    private fun connectionError(row: Row): RowEnd {
        val c = counted
        if (c == null || c.id != row.id || now() - c.atMs > lossWindowMs) counted = Counted(row.id, row.retries, row.nextTryMs, now())
        return transient(row.id, "No connection to the server.")
    }

    // The job stops. When the network is gone: the row that was in the upload ([uploading]) waits for the network,
    // and a retry that was counted for a connection error a short time before is taken back.
    private fun stopped(uploading: Long?): QueueEnd {
        val c = counted
        counted = null
        val recent = c != null && now() - c.atMs <= lossWindowMs
        if ((uploading != null || recent) && (lost || !online())) {
            if (uploading != null) waitForNetwork(uploading)
            if (c != null && recent) {
                db.get(c.id)?.takeIf { it.state == St.UPLOAD_WAITING && (it.errorCode == Err.NETWORK || it.errorCode == Err.NO_NETWORK) }?.let {
                    db.update(c.id, St.UPLOAD_WAITING) {
                        error(Err.NO_NETWORK, NO_NETWORK_TEXT)
                        retries(c.retries)
                        nextTryMs(c.nextTryMs)
                    }
                }
            }
        }
        return QueueEnd.STOPPED
    }

    private fun transient(id: Long, text: String): RowEnd {
        val tries = (db.get(id)?.retries ?: 0) + 1
        db.move(id, listOf(St.UPLOADING), St.UPLOAD_WAITING) {
            error(Err.NETWORK, text)
            retries(tries)
            nextTryMs(now() + backoffMs(tries, random()))
        }
        return RowEnd.AGAIN
    }

    private fun fail(id: Long, code: String, text: String): RowEnd {
        db.move(id, St.UPLOADABLE, St.FAILED) { error(code, text) }
        return RowEnd.FAILED
    }

    private fun hashFile(file: File): String? {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(1 shl 20)
        file.inputStream().use { s ->
            while (true) {
                if (stop()) return null
                val n = s.read(buf)
                if (n < 0) break
                md.update(buf, 0, n)
            }
        }
        return hex(md.digest())
    }

    companion object {
        const val SIGN_IN_TEXT = "Sign in again to continue the upload."
        const val NO_NETWORK_TEXT = "The phone has no network for the upload."

        // Wi-Fi that goes out of range drops packets for some seconds before Android reports the loss; airplane
        // mode is reported after 1 to 3 s. 30 s covers these, and the first two retry waits (5 s and 10 s).
        const val LOSS_WINDOW_MS = 30_000L

        fun hex(b: ByteArray): String = b.joinToString("") { "%02x".format(it) }

        // The session ended: the rows of this user wait. This is not an upload error: the retry count stays, the
        // copies stay, and the rows continue after the next sign-in.
        fun waitForSignIn(db: TransferDb, server: String?, user: String): Int =
            db.inStates(St.UPLOADABLE).filter { it.user == user && (server == null || it.server == server) }.count {
                db.move(it.id, St.UPLOADABLE, St.UPLOAD_WAITING) { error(Err.SIGN_IN, SIGN_IN_TEXT) }
            }

        // The user signed in: the rows that waited for it are ready again. Gives the number of such rows.
        fun signedIn(db: TransferDb, user: String): Int =
            db.inStates(listOf(St.UPLOAD_WAITING)).filter { it.user == user && it.errorCode == Err.SIGN_IN }.count {
                db.move(it.id, listOf(St.UPLOAD_WAITING), St.COPIED) { error(null, null); nextTryMs(0) }
            }

        private fun firstItem(body: String): JSONObject? = try {
            JSONArray(body).optJSONObject(0)
        } catch (e: Exception) {
            null
        }

        fun text(j: JSONObject, key: String): String? = if (j.isNull(key)) null else j.optString(key).ifEmpty { null }
    }
}

// What the user must hear about a server job.
data class JobNotice(val rowId: Long, val ok: Boolean, val text: String)

// Asks the server for the state of the jobs of the rows in 'processing'.
class JobPoller(private val db: TransferDb, private val client: (server: String) -> UploadClient) {
    // Gives the notices for the jobs that ended. Throws SignInNeeded or IOException.
    fun poll(server: String, user: String): List<JobNotice> {
        val rows = db.inStates(listOf(St.PROCESSING)).filter { it.server == server && it.user == user && it.uploadId != null }
        if (rows.isEmpty()) return emptyList()
        val api = client(server)
        val out = mutableListOf<JobNotice>()
        val r = api.list(rows.map { it.uploadId!! })
        if (r.code == 200) {
            val items = UploadClient.json(r).optJSONArray("uploads") ?: JSONArray()
            val byId = (0 until items.length()).mapNotNull(items::optJSONObject).associateBy { it.optString("id") }
            rows.forEach { row -> apply(row, byId[row.uploadId], out) }
        } else if (r.code == 404 || r.code == 405) {
            // A server without the list: the upload check has the job state.
            for (row in rows) {
                val c = api.check(row.name, row.size)
                if (c.code != 200) continue
                val item = try {
                    JSONArray(c.body).optJSONObject(0)
                } catch (e: Exception) {
                    null
                } ?: continue
                val mine = item.optString("status") == "uploaded" && item.optString("upload_id") == row.uploadId
                if (mine) apply(row, item, out) else if (item.optString("status") == "new") apply(row, null, out)
            }
        }
        return out
    }

    private fun apply(row: Row, item: JSONObject?, out: MutableList<JobNotice>) {
        if (item == null || item.optString("state") == "corrupt") {
            lost(row, out)
            return
        }
        val state = Uploader.text(item, "job_state")
        val error = Uploader.text(item, "error")
        val mapName = Uploader.text(item, "map_name")
        // How the server chose the map, and another user's map near the recording (#545): for the screens.
        db.setServerInfo(row.id, UploadInfo.serverInfoOf(item, row.serverInfo))
        when (state) {
            "succeeded" -> if (db.move(row.id, listOf(St.PROCESSING), St.DONE) { jobState(state, mapName) }) {
                out += JobNotice(row.id, true, "Map ready: ${mapName ?: row.name}")
            }
            "failed" -> {
                // A failed job that a new job replaced: the agents work on it. No alarm for the user.
                val replaced = item.optBoolean("superseded")
                val text = if (replaced) "The job failed. A new job replaced it." else error ?: "The job failed."
                if (db.move(row.id, listOf(St.PROCESSING), St.JOB_FAILED) { jobState(state, text); error(Err.JOB, text) } && !replaced) {
                    out += JobNotice(row.id, false, "Problem with the recording ${row.name}: $text")
                }
            }
            else -> {
                val current = Uploader.text(item, "current")
                if (state != row.jobState || current != row.jobText) db.update(row.id, St.PROCESSING) { jobState(state, current) }
            }
        }
    }

    // The server does not have the recording (it was corrupt, or the upload is gone).
    private fun lost(row: Row, out: MutableList<JobNotice>) {
        if (row.localPath != null && File(row.localPath).isFile) {
            db.move(row.id, listOf(St.PROCESSING), St.COPIED) { uploadId(null); uploadedBytes(0); job(null, null, null) }
        } else {
            val text = "The server does not have the recording, and the copy on the phone is deleted. Import it again."
            if (db.move(row.id, listOf(St.PROCESSING), St.JOB_FAILED) { error(Err.FILE_GONE, text) }) {
                out += JobNotice(row.id, false, "Problem with the recording ${row.name}: $text")
            }
        }
    }
}
