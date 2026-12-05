package org.outernet.placeframe.placeframe_mobile.transfer

import androidx.test.core.app.ApplicationProvider
import java.io.File
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

// The uploader against a fake map updater that follows the real protocol: each line of the answer table, a cut
// connection, a 401 with a token refresh, an ended session, and a process kill at each step.
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UploaderTest {
    private val piece = 64 * 1024
    private lateinit var server: MockWebServer
    private lateinit var mapper: FakeMapper
    private lateinit var db: TransferDb
    private lateinit var dir: File
    private lateinit var base: String
    private var clock = 1_000_000L
    private val sleeps = mutableListOf<Long>()
    private var stopAfterPieces = -1

    // The token source of the tests: 'at1' until a refresh, then 'at2'.
    private class Tokens : TokenSource {
        var current = "at1"
        var refreshed = 0
        var sessionEnded = false
        override fun token(): String = if (sessionEnded) throw SignInNeeded() else current
        override fun refreshAfter401(stale: String): String {
            if (sessionEnded) throw SignInNeeded()
            refreshed++
            current = "at2"
            return current
        }
    }

    private val tokens = Tokens()

    @Before
    fun setUp() {
        mapper = FakeMapper()
        server = MockWebServer().apply { dispatcher = mapper; start() }
        base = server.url("/api").toString()
        dir = File(ApplicationProvider.getApplicationContext<android.content.Context>().noBackupFilesDir, "imports").apply { mkdirs() }
        db = TransferDb(ApplicationProvider.getApplicationContext(), File(dir, "t${System.nanoTime()}.db")) { clock }
    }

    @After
    fun tearDown() {
        db.close()
        server.shutdown()
    }

    // A new uploader is a new process: it knows only the database and the server.
    private fun uploader(): Uploader {
        val waiter = object : Waiter {
            override fun sleep(ms: Long): Boolean {
                sleeps += ms
                clock += ms
                return true
            }
        }
        val stop = { stopAfterPieces >= 0 && mapper.calls.count { it.startsWith("PATCH") } >= stopAfterPieces }
        return Uploader(db, { UploadClient(it, tokens, OkHttpClient()) }, waiter, stop, { clock }, { 0.5 }, piece, { online })
    }

    private var online = true

    private fun bytes(n: Int, seed: Int = 1): ByteArray = ByteArray(n) { (it * 31 + seed).toByte() }.also {
        "ftyp".toByteArray().copyInto(it, 4)
    }

    private fun add(name: String = "VID_1.insv", n: Int = piece * 3 + 100, seed: Int = 1, keep: Boolean = false, user: String = "ann"): Long {
        val f = File(dir, "${System.nanoTime()}_$name").apply { writeBytes(bytes(n, seed)) }
        return db.insert(Row(name = name, size = n.toLong(), modifiedMs = 5, localPath = f.path, server = base, user = user, target = Target(mapId = "map1"), keepCopy = keep))
    }

    private fun run() = uploader().runQueue(base, "ann")
    private fun row(id: Long) = db.get(id)!!
    private fun patches() = mapper.calls.filter { it.startsWith("PATCH") }

    @Test
    fun `a recording uploads in pieces, then the copy is deleted and the row is in processing`() {
        val id = add()
        val path = row(id).localPath!!
        assertEquals(QueueEnd.EMPTY, run())
        val r = row(id)
        assertEquals(St.PROCESSING, r.state)
        assertEquals("u1", r.uploadId)
        assertEquals("u1", r.jobId)
        assertEquals(r.size, r.uploadedBytes)
        assertNull(r.localPath)
        assertFalse(File(path).exists())
        assertEquals(4, patches().size)
        assertArrayEquals(bytes(piece * 3 + 100), mapper.uploads["u1"]!!.data)
        val body = mapper.uploads["u1"]!!.body
        assertEquals("app", body.getString("client"))
        assertEquals(FakeMapper.sha(bytes(piece * 3 + 100)), body.getString("sha256"))
        assertEquals(5, body.getLong("last_modified"))
        assertEquals("map1", body.getString("map_id"))
    }

    @Test
    fun `keep copy keeps the file`() {
        val id = add(keep = true)
        run()
        assertEquals(St.PROCESSING, row(id).state)
        assertTrue(File(row(id).localPath!!).exists())
    }

    @Test
    fun `rows upload one at a time, oldest first`() {
        add("VID_1.insv", seed = 1)
        add("VID_2.insv", seed = 2)
        run()
        val order = patches().map { it.substringAfter("/uploads/").substringBefore(" ") }
        assertEquals(listOf("u1", "u1", "u1", "u1", "u2", "u2", "u2", "u2"), order)
    }

    @Test
    fun `409 continues from the server's offset`() {
        val id = add()
        mapper.answer("PATCH", FakeMapper.json(409, JSONObject().put("offset", 0)))
        run()
        assertEquals(St.PROCESSING, row(id).state)
        assertEquals("PATCH /uploads/u1 offset=0", patches()[1])
        assertEquals(0, row(id).retries)
    }

    @Test
    fun `422 sends the piece again`() {
        val id = add()
        mapper.answer("PATCH", FakeMapper.json(422, JSONObject().put("detail", "chunk checksum mismatch — resend")))
        run()
        assertEquals(St.PROCESSING, row(id).state)
        assertEquals(5, patches().size)
        assertTrue(sleeps.isEmpty())
    }

    @Test
    fun `401 refreshes the token one time and repeats the request`() {
        val id = add()
        mapper.validToken = "at2"
        run()
        assertEquals(St.PROCESSING, row(id).state)
        assertEquals(1, tokens.refreshed)
    }

    @Test
    fun `an ended session is not an upload error, the rows wait for the sign-in and continue after it`() {
        val a = add("VID_1.insv", seed = 1)
        val b = add("VID_2.insv", seed = 2)
        stopAfterPieces = 2
        run()
        stopAfterPieces = -1
        tokens.sessionEnded = true
        assertEquals(QueueEnd.SIGN_IN, run())
        for (id in listOf(a, b)) {
            assertEquals(St.UPLOAD_WAITING, row(id).state)
            assertEquals(Err.SIGN_IN, row(id).errorCode)
            assertEquals(0, row(id).retries)
            assertTrue(File(row(id).localPath!!).exists())
        }
        // No sign-in yet: a new job run has no work and sends nothing.
        val before = mapper.calls.size
        assertEquals(QueueEnd.EMPTY, run())
        assertEquals(before, mapper.calls.size)
        tokens.sessionEnded = false
        assertEquals(2, Uploader.signedIn(db, "ann"))
        assertEquals(QueueEnd.EMPTY, run())
        assertEquals(St.PROCESSING, row(a).state)
        assertEquals(St.PROCESSING, row(b).state)
        // The first row continued from the server's offset: no piece went two times.
        assertEquals(8, patches().size)
    }

    @Test
    fun `a second 401 after the refresh is an ended session`() {
        val id = add()
        mapper.validToken = "other"
        assertEquals(QueueEnd.SIGN_IN, run())
        assertEquals(Err.SIGN_IN, row(id).errorCode)
        assertEquals(1, tokens.refreshed)
    }

    @Test
    fun `404 on the upload makes a new upload from offset 0`() {
        val id = add()
        stopAfterPieces = 2
        run()
        stopAfterPieces = -1
        assertEquals("u1", row(id).uploadId)
        mapper.uploads.clear()
        run()
        assertEquals(St.PROCESSING, row(id).state)
        assertEquals("u2", row(id).uploadId)
        assertArrayEquals(bytes(piece * 3 + 100), mapper.uploads["u2"]!!.data)
    }

    @Test
    fun `429 waits Retry-After and 507 waits 5 minutes, with the server's text and no retry count`() {
        val id = add()
        mapper.answer("POST /uploads", FakeMapper.json(429, JSONObject().put("detail", "too many unfinished uploads")).setHeader("Retry-After", "40"))
        mapper.answer("PATCH", FakeMapper.json(507, JSONObject().put("detail", "the server is short of disk space")))
        var seen: Row? = null
        db.onChange = { _, r -> if (r?.state == St.UPLOAD_WAITING && seen == null) seen = r }
        run()
        assertEquals(listOf(40_000L, 300_000L), sleeps)
        assertEquals(Err.SERVER_BUSY, seen!!.errorCode)
        assertEquals("too many unfinished uploads", seen!!.errorText)
        assertEquals(0, seen!!.retries)
        assertEquals(St.PROCESSING, row(id).state)
    }

    @Test
    fun `400, 413 and 415 are permanent with the server's text, and the next row goes on`() {
        val bad = add("VID_1.insv")
        File(row(bad).localPath!!).writeBytes(ByteArray(piece * 3 + 100)) // not an MP4 file: 415 at the first piece
        val big = add("VID_2.insv", seed = 2)
        mapper.answer("POST /uploads", FakeMapper.json(200, JSONObject().put("id", "u9").put("offset", 0)))
        mapper.uploads["u9"] = FakeMapper.Upload("u9", "x", "VID_1.insv", (piece * 3 + 100).toLong(), null, JSONObject())
        mapper.answer("POST /uploads", FakeMapper.json(413, JSONObject().put("detail", "recording larger than 64 GB")))
        val good = add("VID_3.insv", seed = 3)
        run()
        assertEquals(St.FAILED, row(bad).state)
        assertEquals("not an Insta360 recording (.insv is an MP4 file)", row(bad).errorText)
        assertEquals(St.FAILED, row(big).state)
        assertEquals(Err.REFUSED, row(big).errorCode)
        assertEquals("recording larger than 64 GB", row(big).errorText)
        assertTrue(File(row(big).localPath!!).exists())
        assertEquals(St.PROCESSING, row(good).state)
    }

    @Test
    fun `a 5xx answer backs off 5 s, 10 s, 20 s plus 0 to 20 percent, and asks the offset again`() {
        val id = add()
        repeat(3) { mapper.answer("PATCH", MockResponse().setResponseCode(503)) }
        run()
        assertEquals(listOf(5_500L, 11_000L, 22_000L), sleeps)
        assertEquals(St.PROCESSING, row(id).state)
        assertEquals(0, row(id).retries)
        assertEquals(3, mapper.calls.count { it == "GET /uploads/u1" })
    }

    @Test
    fun `a connection that drops in the middle of a piece continues from the server's offset`() {
        val id = add()
        // The first piece does not arrive: the connection closes with no answer, and the server stored nothing.
        var seen: Row? = null
        db.onChange = { _, r -> if (r?.state == St.UPLOAD_WAITING) seen = r }
        mapper.answer("PATCH", MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
        run()
        assertEquals(Err.NETWORK, seen!!.errorCode)
        assertEquals(1, seen!!.retries)
        assertEquals(listOf(5_500L), sleeps)
        assertEquals(St.PROCESSING, row(id).state)
        assertArrayEquals(bytes(piece * 3 + 100), mapper.uploads["u1"]!!.data)
        assertTrue(mapper.calls.contains("GET /uploads/u1"))
    }

    @Test
    fun `a lost network in the middle of the upload is a wait with no retry count, and the upload continues later`() {
        val id = add()
        // Airplane mode: the connection of the first piece closes, and the phone has no network.
        mapper.answer("PATCH", MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
        online = false
        assertEquals(QueueEnd.STOPPED, run())
        val r = row(id)
        assertEquals(St.UPLOAD_WAITING, r.state)
        assertEquals(Err.NO_NETWORK, r.errorCode)
        assertEquals(0, r.retries)
        assertEquals(0L, r.nextTryMs)
        assertEquals(emptyList<Long>(), sleeps)
        assertTrue(File(r.localPath!!).exists())
        // The network is back: Android runs the job again.
        online = true
        assertEquals(QueueEnd.EMPTY, run())
        assertEquals(St.PROCESSING, row(id).state)
        assertNull(row(id).errorCode)
        assertEquals(0, row(id).retries)
        assertArrayEquals(bytes(piece * 3 + 100), mapper.uploads["u1"]!!.data)
    }

    // The order of the emulator test upload_queue (12-05, airplane mode): the connection error comes first, and
    // Android still reports the network. The row gets a retry with backoff. Android reports the loss in the retry
    // wait and stops the job. The row had code=network retries=1 then; it must wait for the network with no count.
    @Test
    fun `a connection error first and the network loss report after it is a wait with no retry count`() {
        val id = add()
        mapper.answer("PATCH", MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
        var stopped = false
        val states = mutableListOf<String>()
        db.onChange = { _, r -> if (r?.state == St.UPLOAD_WAITING) states += "${r.errorCode} ${r.retries}" }
        val waiter = object : Waiter {
            override fun sleep(ms: Long): Boolean {
                sleeps += ms
                clock += 2_000 // 2 s into the retry wait Android reports the loss and stops the job
                online = false
                stopped = true
                return false
            }
        }
        val u = Uploader(db, { UploadClient(it, tokens, OkHttpClient()) }, waiter, { stopped }, { clock }, { 0.5 }, piece, { online })
        assertEquals(QueueEnd.STOPPED, u.runQueue(base, "ann"))
        assertEquals(listOf(5_500L), sleeps)
        assertEquals(listOf("network 1", "no_network 0"), states)
        val r = row(id)
        assertEquals(St.UPLOAD_WAITING, r.state)
        assertEquals(Err.NO_NETWORK, r.errorCode)
        assertEquals(0, r.retries)
        assertEquals(0L, r.nextTryMs)
        // The network is back: Android runs the job again, and the upload continues at once.
        online = true
        sleeps.clear()
        assertEquals(QueueEnd.EMPTY, run())
        assertEquals(emptyList<Long>(), sleeps)
        assertEquals(St.PROCESSING, row(id).state)
        assertEquals(0, row(id).retries)
        assertArrayEquals(bytes(piece * 3 + 100), mapper.uploads["u1"]!!.data)
    }

    @Test
    fun `two connection errors, then the loss report at the next try, take back both retry counts`() {
        val id = add()
        // The job is not stopped (a VPN: Android does not stop the job). Each try fails; Android reports the loss
        // only at the third try, 15 s after the first error.
        repeat(3) { mapper.answer("PATCH", MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)) }
        val waiter = object : Waiter {
            override fun sleep(ms: Long): Boolean {
                sleeps += ms
                clock += ms
                if (sleeps.size == 2) online = false
                return true
            }
        }
        val u = Uploader(db, { UploadClient(it, tokens, OkHttpClient()) }, waiter, { false }, { clock }, { 0.0 }, piece, { online })
        assertEquals(QueueEnd.STOPPED, u.runQueue(base, "ann"))
        assertEquals(listOf(5_000L, 10_000L), sleeps)
        val r = row(id)
        assertEquals(St.UPLOAD_WAITING, r.state)
        assertEquals(Err.NO_NETWORK, r.errorCode)
        assertEquals(0, r.retries)
        assertEquals(0L, r.nextTryMs)
    }

    @Test
    fun `a connection error counts as a retry when the network stays`() {
        val id = add()
        // The job stops 40 s after the error for another reason, and the network is still there: the count stays.
        mapper.answer("PATCH", MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
        var stopped = false
        val waiter = object : Waiter {
            override fun sleep(ms: Long): Boolean {
                stopped = true
                return false
            }
        }
        val u = Uploader(db, { UploadClient(it, tokens, OkHttpClient()) }, waiter, { stopped }, { clock }, { 0.5 }, piece, { online })
        assertEquals(QueueEnd.STOPPED, u.runQueue(base, "ann"))
        assertEquals(Err.NETWORK, row(id).errorCode)
        assertEquals(1, row(id).retries)
        // A network loss that is later than the window is not the cause of the error: the count stays.
        db.move(id, listOf(St.UPLOAD_WAITING), St.COPIED) { nextTryMs(0) }
        mapper.answer("GET", MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
        stopped = false
        val late = object : Waiter {
            override fun sleep(ms: Long): Boolean {
                clock += Uploader.LOSS_WINDOW_MS + 1_000
                online = false
                stopped = true
                return false
            }
        }
        val u2 = Uploader(db, { UploadClient(it, tokens, OkHttpClient()) }, late, { stopped }, { clock }, { 0.5 }, piece, { online })
        assertEquals(QueueEnd.STOPPED, u2.runQueue(base, "ann"))
        assertEquals(Err.NETWORK, row(id).errorCode)
        assertEquals(2, row(id).retries)
    }

    @Test
    fun `a job that Android stops while the network is there leaves the row in uploading`() {
        val id = add()
        stopAfterPieces = 2
        assertEquals(QueueEnd.STOPPED, run())
        assertEquals(St.UPLOADING, row(id).state)
        assertNull(row(id).errorCode)
    }

    @Test
    fun `a piece that the server stored, with the answer lost, is not sent a second time`() {
        val id = add()
        mapper.loseAnswers = 1
        run()
        assertEquals(St.PROCESSING, row(id).state)
        assertEquals(listOf(0, 1, 2, 3).map { "PATCH /uploads/u1 offset=${it * piece}" }, patches())
        assertArrayEquals(bytes(piece * 3 + 100), mapper.uploads["u1"]!!.data)
    }

    @Test
    fun `a 200 answer that is not the map updater's does not move the offset`() {
        val id = add()
        mapper.answer("PATCH", MockResponse().setResponseCode(200).setBody("<html>Sign in to the Wi-Fi</html>"))
        run()
        assertEquals(listOf(5_500L), sleeps)
        assertEquals(St.PROCESSING, row(id).state)
        assertArrayEquals(bytes(piece * 3 + 100), mapper.uploads["u1"]!!.data)
    }

    @Test
    fun `no server at all is a wait with backoff, not a failure`() {
        val id = add()
        server.shutdown()
        // The fake waiter never stops: stop the loop after the third wait.
        var end: QueueEnd? = null
        val t = Thread { end = Uploader(db, { UploadClient(it, tokens, OkHttpClient()) }, object : Waiter {
            override fun sleep(ms: Long): Boolean {
                sleeps += ms
                clock += ms
                return sleeps.size < 3
            }
        }, { false }, { clock }, { 0.0 }, piece).runQueue(base, "ann") }
        t.start()
        t.join(30_000)
        assertEquals(QueueEnd.STOPPED, end)
        assertEquals(listOf(5_000L, 10_000L, 20_000L), sleeps)
        assertEquals(St.UPLOAD_WAITING, row(id).state)
        assertEquals(3, row(id).retries)
        assertTrue(File(row(id).localPath!!).exists())
    }

    @Test
    fun `a file that changed size or is gone fails, with no request`() {
        val a = add("VID_1.insv")
        File(row(a).localPath!!).appendBytes(ByteArray(10))
        val b = add("VID_2.insv", seed = 2)
        File(row(b).localPath!!).delete()
        run()
        assertEquals(Err.FILE_CHANGED, row(a).errorCode)
        assertEquals(Err.FILE_GONE, row(b).errorCode)
        assertEquals(St.FAILED, row(b).state)
        assertTrue(mapper.calls.isEmpty())
    }

    @Test
    fun `a recording that the server has already is not sent again`() {
        val id = add()
        run()
        db.move(id, listOf(St.PROCESSING), St.JOB_FAILED)
        val again = add()
        val before = patches().size
        run()
        assertEquals(St.PROCESSING, row(again).state)
        assertEquals("u1", row(again).uploadId)
        assertEquals(before, patches().size)
    }

    @Test
    fun `a kill after each piece continues with no piece sent two times`() {
        val id = add()
        for (n in 1..3) {
            stopAfterPieces = n
            assertEquals(QueueEnd.STOPPED, run())
            assertEquals(St.UPLOADING, row(id).state)
            assertEquals(n.toLong() * piece, row(id).uploadedBytes)
        }
        stopAfterPieces = -1
        assertEquals(QueueEnd.EMPTY, run())
        assertEquals(St.PROCESSING, row(id).state)
        assertEquals(listOf(0, 1, 2, 3).map { "PATCH /uploads/u1 offset=${it * piece}" }, patches())
    }

    @Test
    fun `a kill before the piece's answer was written continues from the server's offset`() {
        val id = add()
        stopAfterPieces = 2
        run()
        // The process died after the server took piece 2 and before the queue had it.
        db.update(id, St.UPLOADING) { uploadedBytes(piece.toLong()) }
        stopAfterPieces = -1
        run()
        assertEquals(St.PROCESSING, row(id).state)
        assertEquals(4, patches().size)
    }

    @Test
    fun `a kill between the create and the first piece finds the same upload again`() {
        val id = add()
        // The upload exists on the server, but the queue did not store its id.
        UploadClient(base, tokens, OkHttpClient()).create(row(id))
        assertNull(row(id).uploadId)
        run()
        assertEquals("u1", row(id).uploadId)
        assertEquals(1, mapper.uploads.size)
    }

    @Test
    fun `resume from each state`() {
        // uploaded: the process died before the copy was cleaned up.
        val done = add("VID_1.insv", seed = 1)
        run()
        val stuck = add("VID_2.insv", seed = 2)
        val path = row(stuck).localPath!!
        db.move(stuck, listOf(St.COPIED), St.UPLOADED) { uploadId("u7") }
        // upload_waiting with a retry time in the future: the job waits for that time.
        val later = add("VID_3.insv", seed = 3)
        db.move(later, listOf(St.COPIED), St.UPLOAD_WAITING) { nextTryMs(clock + 7_000); error(Err.NETWORK, "x"); retries(2) }
        // paused and cancelled rows are not touched.
        val paused = add("VID_4.insv", seed = 4)
        db.move(paused, listOf(St.COPIED), St.PAUSED)
        val cancelled = add("VID_5.insv", seed = 5)
        db.move(cancelled, listOf(St.COPIED), St.CANCELLED)
        // a row of another user is not touched.
        val other = add("VID_6.insv", seed = 6, user = "bob")
        sleeps.clear()
        assertEquals(QueueEnd.EMPTY, run())
        assertEquals(St.PROCESSING, row(done).state)
        assertEquals(St.PROCESSING, row(stuck).state)
        assertFalse(File(path).exists())
        assertEquals(listOf(7_000L), sleeps)
        assertEquals(St.PROCESSING, row(later).state)
        assertEquals(0, row(later).retries)
        assertEquals(St.PAUSED, row(paused).state)
        assertEquals(St.CANCELLED, row(cancelled).state)
        assertEquals(St.COPIED, row(other).state)
    }

    @Test
    fun `a pause or a cancel during the upload stops that row at the next piece`() {
        val id = add()
        val next = add("VID_2.insv", seed = 2)
        db.onChange = { i, r -> if (i == id && r?.uploadedBytes == piece.toLong() && r.state == St.UPLOADING) db.move(id, listOf(St.UPLOADING), St.PAUSED) }
        run()
        db.onChange = null
        assertEquals(St.PAUSED, row(id).state)
        assertEquals(St.PROCESSING, row(next).state)
        assertTrue(db.move(id, listOf(St.PAUSED), St.COPIED))
        run()
        assertEquals(St.PROCESSING, row(id).state)
    }

    @Test
    fun `the server's file check, verifying then uploaded`() {
        val id = add()
        val path = row(id).localPath!!
        mapper.verifies = 2
        run()
        assertEquals(St.PROCESSING, row(id).state)
        assertEquals(listOf(5_000L, 5_000L), sleeps)
        assertFalse(File(path).exists())
    }

    @Test
    fun `a corrupt file on the server is sent one more time, then it is a failure`() {
        val id = add()
        mapper.corruptNext = 1
        run()
        assertEquals(St.PROCESSING, row(id).state)
        assertEquals("u2", row(id).uploadId)
        val second = add("VID_2.insv", seed = 2)
        mapper.corruptNext = 2
        run()
        assertEquals(St.FAILED, row(second).state)
        assertEquals(Err.CORRUPT, row(second).errorCode)
        assertTrue(File(row(second).localPath!!).exists())
    }

    @Test
    fun `the job poll, with the list and with the check of an older server`() {
        val a = add("VID_1.insv", seed = 1)
        val b = add("VID_2.insv", seed = 2)
        run()
        val poller = JobPoller(db) { UploadClient(it, tokens, OkHttpClient()) }
        mapper.uploads["u1"]!!.jobState = "running"
        assertTrue(poller.poll(base, "ann").isEmpty())
        assertEquals("running", row(a).jobState)
        assertEquals("stitch", row(a).jobText)
        mapper.uploads["u1"]!!.apply { jobState = "succeeded"; mapName = "Lakehouse" }
        assertEquals(listOf(JobNotice(a, true, "Map ready: Lakehouse")), poller.poll(base, "ann"))
        assertEquals(St.DONE, row(a).state)
        mapper.hasList = false
        mapper.uploads["u2"]!!.apply { jobState = "failed"; error = "no GPS" }
        assertEquals(listOf(JobNotice(b, false, "Problem with the recording VID_2.insv: no GPS")), poller.poll(base, "ann"))
        assertEquals(St.JOB_FAILED, row(b).state)
        assertTrue(poller.poll(base, "ann").isEmpty())
    }

    @Test
    fun `the job poll sends a kept copy again when the server lost the recording`() {
        val id = add(keep = true)
        run()
        mapper.uploads.clear()
        JobPoller(db) { UploadClient(it, tokens, OkHttpClient()) }.poll(base, "ann")
        assertEquals(St.COPIED, row(id).state)
        assertNull(row(id).uploadId)
    }
}
