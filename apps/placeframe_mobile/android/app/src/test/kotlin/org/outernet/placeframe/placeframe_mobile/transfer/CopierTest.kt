package org.outernet.placeframe.placeframe_mobile.transfer

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import java.io.File
import java.security.MessageDigest
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

// The copy from the camera to the phone, against the fake camera with each of its faults.
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class CopierTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val db = TransferDb(context, File(context.noBackupFilesDir, "c${System.nanoTime()}.db"))
    private val dir = File(context.noBackupFilesDir, "imports${System.nanoTime()}").apply { mkdirs() }
    private val camera = MockCamera()
    private val source = FakeCameraSource(camera.url, readTimeoutMs = 700)
    private var free = 100L shl 30
    private val space = object : Space {
        override fun free() = free
    }
    private val copiedRows = ArrayList<Long>()
    private val sleeps = ArrayList<Long>()
    private val serial = "IAX5TEST01"
    private val server = "https://pf.test/mapper/api"

    private fun copier(stopped: () -> Boolean = { false }) =
        Copier(db, dir, space, stopped = stopped, sleep = { sleeps.add(it) }, onCopied = { copiedRows.add(it.id) }, progressBytes = 10_000)

    @After
    fun close() {
        camera.close()
        db.close()
    }

    // Puts a recording on the camera and in the queue, as the Start button does.
    private fun select(name: String, bytes: ByteArray): Long {
        camera.add(name, bytes)
        val rec = source.list().first { it.name == name }
        return db.insert(
            Row(
                source = "fake", cameraSerial = serial, cameraModel = "X5", cameraPath = rec.path, name = name, size = rec.size,
                modifiedMs = rec.modifiedMs, server = server, user = "ann", state = St.SELECTED, batch = "b1", target = Target(mapId = "m1"),
            ),
        )
    }

    private fun sha(b: ByteArray) = Uploader.hex(MessageDigest.getInstance("SHA-256").digest(b))

    private fun assertCopied(id: Long, bytes: ByteArray) {
        val r = db.get(id)!!
        assertEquals(St.COPIED, r.state)
        assertEquals(bytes.size.toLong(), r.copiedBytes)
        assertTrue(r.localPath!!.endsWith(".insv"))
        assertEquals(dir, File(r.localPath!!).parentFile)
        assertArrayEquals(bytes, File(r.localPath!!).readBytes())
        assertEquals(sha(bytes), r.sha256)
        assertNull(r.errorCode)
    }

    @Test
    fun `recordings are copied one at a time, oldest row first, and go to the upload queue`() {
        val a = MockCamera.insv(60_000, 1)
        val b = MockCamera.insv(90_000, 2)
        val ia = select("VID_20261205_140500_00_001.insv", a)
        val ib = select("VID_20261205_150000_00_002.insv", b)
        val end = copier().run(source, serial)
        assertEquals(CopyEnd(CopyEndReason.DONE, 2, 0, 0, 2), end)
        assertCopied(ia, a)
        assertCopied(ib, b)
        assertEquals(listOf(ia, ib), copiedRows)
        assertEquals(1, camera.maxParallel)
        assertEquals(listOf("001", "002"), camera.requests.map { it.substringAfter("_00_").take(3) })
        assertEquals(listOf("${ia}_VID_20261205_140500_00_001.insv", "${ib}_VID_20261205_150000_00_002.insv"), dir.list()!!.sorted())
        // The hand-over: the upload job takes the copied row, oldest first.
        assertEquals(ia, db.nextUpload(server, "ann")!!.id)
    }

    @Test
    fun `a connection that drops in the middle of a file continues from the bytes on the phone`() {
        val a = MockCamera.insv(200_000)
        val id = select("VID_1.insv", a)
        camera.dropAfter = 70_000
        assertEquals(CopyEndReason.DONE, copier().run(source, serial).reason)
        assertCopied(id, a)
        assertEquals(2, camera.requests.size)
        assertTrue(camera.requests[1], camera.requests[1].endsWith("bytes=70000-"))
    }

    @Test
    fun `the log has one speed line for each file and one line for each I-O error (#533)`() {
        val a = MockCamera.insv(200_000)
        select("VID_1.insv", a)
        camera.dropAfter = 70_000
        val lines = ArrayList<String>()
        var t = 0L
        val c = Copier(db, dir, space, sleep = { sleeps.add(it) }, progressBytes = 10_000, log = { lines.add(it) }, clock = { t.also { t += 1_000 } })
        assertEquals(CopyEndReason.DONE, c.run(source, serial).reason)
        assertEquals(2, lines.size)
        assertTrue(lines[0], lines[0].startsWith("copy VID_1.insv (fake): I/O error at 0.1 MB, try 1: "))
        assertEquals("copy VID_1.insv (fake): 0.2 MB in 1 s, 0.2 MB/s, 1 I/O error, 0 restarts, copied", lines[1])
        assertEquals("copy V.insv (saf): 5.8 GB in 412 s, 14.1 MB/s, 0 I/O errors, 2 restarts, gone",
            Copier.speedLine("V.insv", "saf", 5_800_000_000L, 412_000, 0, 2, "gone"))
    }

    @Test
    fun `a camera without Range starts the file again after a drop`() {
        val a = MockCamera.insv(200_000)
        val id = select("VID_1.insv", a)
        camera.range = false
        camera.dropAfter = 70_000
        assertEquals(CopyEndReason.DONE, copier().run(source, serial).reason)
        assertCopied(id, a)
    }

    @Test
    fun `a camera without Range that drops each time is given up, and the rows wait`() {
        val id = select("VID_1.insv", MockCamera.insv(200_000))
        camera.range = false
        camera.dropAlways = 70_000
        val end = copier().run(source, serial)
        assertEquals(CopyEndReason.CAMERA_GONE, end.reason)
        assertEquals(St.COPY_WAITING, db.get(id)!!.state)
    }

    @Test
    fun `a slow link only takes longer`() {
        val a = MockCamera.insv(60_000)
        val id = select("VID_1.insv", a)
        camera.slowBytesPerSecond = 100_000
        assertEquals(CopyEndReason.DONE, copier().run(source, serial).reason)
        assertCopied(id, a)
        assertEquals(1, camera.requests.size)
    }

    @Test
    fun `a camera that stops sending is asked again`() {
        val a = MockCamera.insv(60_000)
        val id = select("VID_1.insv", a)
        camera.stallOnce = true
        assertEquals(CopyEndReason.DONE, copier().run(source, serial).reason)
        assertCopied(id, a)
        assertEquals(2, camera.requests.size)
    }

    @Test
    fun `when the camera goes away the rows wait, and the next run continues the file`() {
        val a = MockCamera.insv(200_000, 1)
        val b = MockCamera.insv(50_000, 2)
        val ia = select("VID_1.insv", a)
        val ib = select("VID_2.insv", b)
        camera.dropAfter = 120_000
        // The camera is off from the first drop on.
        var n = 0
        camera.onFileRequest = { if (++n == 2) camera.gone = true }
        val end = copier().run(source, serial)
        assertEquals(CopyEnd(CopyEndReason.CAMERA_GONE, 0, 2, 0, 2), end)
        for (id in listOf(ia, ib)) {
            assertEquals(St.COPY_WAITING, db.get(id)!!.state)
            assertEquals(Err.CAMERA_GONE, db.get(id)!!.errorCode)
        }
        assertEquals(120_000, db.get(ia)!!.copiedBytes)
        assertEquals(120_000, File(dir, "${ia}_VID_1.insv.part").length())
        assertTrue(sleeps.isNotEmpty())
        assertTrue(copiedRows.isEmpty())

        // The camera is on again. A new copier (as after an app restart) continues from the part file.
        camera.gone = false
        camera.onFileRequest = null
        camera.requests.clear()
        assertEquals(CopyEnd(CopyEndReason.DONE, 2, 0, 0, 2), copier().run(source, serial))
        assertTrue(camera.requests[0], camera.requests[0].endsWith("bytes=120000-"))
        assertCopied(ia, a)
        assertCopied(ib, b)
    }

    @Test
    fun `a full phone stops the copy and the rows wait`() {
        val id = select("VID_1.insv", MockCamera.insv(60_000))
        free = SpaceRule.FLOOR - 1
        val end = copier().run(source, serial)
        assertEquals(CopyEndReason.STORAGE_FULL, end.reason)
        assertEquals(St.COPY_WAITING, db.get(id)!!.state)
        assertEquals(Err.NO_SPACE, db.get(id)!!.errorCode)
        assertTrue(camera.requests.isEmpty())
    }

    @Test
    fun `the free space rule keeps 2 GB and takes the oldest recordings that fit`() {
        val gb = 1L shl 30
        assertEquals(3, SpaceRule.fit(listOf(5 * gb, 3 * gb, 2 * gb), 12 * gb))
        assertEquals(2, SpaceRule.fit(listOf(5 * gb, 3 * gb, 2 * gb), 11 * gb))
        assertEquals(0, SpaceRule.fit(listOf(5 * gb, 3 * gb), 6 * gb))
        assertEquals(0, SpaceRule.missing(listOf(5 * gb, 3 * gb), 10 * gb))
        assertEquals(gb, SpaceRule.missing(listOf(5 * gb, 3 * gb), 9 * gb))
    }

    @Test
    fun `a cancel in the middle of a file deletes the part, and the next recording is copied`() {
        val b = MockCamera.insv(50_000, 2)
        val ia = select("VID_1.insv", MockCamera.insv(200_000, 1))
        val ib = select("VID_2.insv", b)
        camera.onFileRequest = {
            if (db.get(ia)!!.state == St.COPYING) {
                val r = db.get(ia)!!
                // What the Cancel button does.
                if (db.move(ia, St.ACTIVE, St.CANCELLED) { localPath(null) }) File(r.localPath!!).delete()
            }
        }
        val end = copier().run(source, serial)
        assertEquals(CopyEnd(CopyEndReason.DONE, 1, 0, 0, 2), end)
        assertEquals(St.CANCELLED, db.get(ia)!!.state)
        assertFalse(File(dir, "${ia}_VID_1.insv.part").exists())
        assertCopied(ib, b)
    }

    @Test
    fun `a pause keeps the part, and the copy continues after Resume`() {
        val a = MockCamera.insv(200_000)
        val id = select("VID_1.insv", a)
        camera.dropAfter = 80_000
        var n = 0
        camera.onFileRequest = { if (++n == 2) db.move(id, St.ACTIVE, St.PAUSED) }
        assertEquals(CopyEnd(CopyEndReason.DONE, 0, 0, 0, 1), copier().run(source, serial))
        assertEquals(St.PAUSED, db.get(id)!!.state)
        camera.onFileRequest = null
        assertTrue(db.move(id, listOf(St.PAUSED), St.SELECTED))
        assertEquals(CopyEndReason.DONE, copier().run(source, serial).reason)
        assertCopied(id, a)
    }

    @Test
    fun `a file without the Insta360 end block is copied one more time and then fails`() {
        val id = select("VID_1.insv", MockCamera.insv(60_000, trailer = false))
        val end = copier().run(source, serial)
        assertEquals(CopyEnd(CopyEndReason.DONE, 0, 0, 1, 1), end)
        val r = db.get(id)!!
        assertEquals(St.FAILED, r.state)
        assertEquals(Err.BAD_COPY, r.errorCode)
        assertNull(r.localPath)
        assertEquals(2, camera.requests.size)
        assertEquals(0, dir.list()!!.size)
    }

    @Test
    fun `the check of a copy looks at the size, the start and the end`() {
        val f = File(dir, "x.insv")
        f.writeBytes(MockCamera.insv(1000))
        assertNull(Copier.check(f, 1000))
        assertNotNull(Copier.check(f, 1001))
        f.writeBytes(MockCamera.insv(1000).also { it[5] = 'x'.code.toByte() })
        assertNotNull(Copier.check(f, 1000))
        f.writeBytes(MockCamera.insv(1000, trailer = false))
        assertNotNull(Copier.check(f, 1000))
    }

    @Test
    fun `a complete part file from before a process kill is only checked`() {
        val a = MockCamera.insv(60_000)
        val id = select("VID_1.insv", a)
        File(dir, "${id}_VID_1.insv.part").writeBytes(a)
        db.move(id, listOf(St.SELECTED), St.COPYING)
        assertEquals(CopyEndReason.DONE, copier().run(source, serial).reason)
        assertCopied(id, a)
        assertTrue(camera.requests.isEmpty())
    }

    @Test
    fun `a stop of the service leaves the rows waiting`() {
        val id = select("VID_1.insv", MockCamera.insv(60_000))
        val end = copier(stopped = { true }).run(source, serial)
        assertEquals(CopyEndReason.STOPPED, end.reason)
        assertEquals(St.COPY_WAITING, db.get(id)!!.state)
        assertNull(db.get(id)!!.errorCode)
    }

    @Test
    fun `the fake camera source reads the camera and its list`() {
        camera.add("VID_20261205_140500_00_001.insv", MockCamera.insv(1000), seconds = 720.0)
        camera.add("LRV_20261205_140500_01_001.lrv", ByteArray(10))
        camera.add("VID_20261204_090000_00_002.insv", MockCamera.insv(1000), seconds = null, time = "")
        camera.add("VID_20261203_090000_00_003.insv", MockCamera.insv(1000))
        camera.add("VID_20261203_090000_10_003.insv", MockCamera.insv(1000))
        val steps = ArrayList<String>()
        val info = source.connect(object : CameraSource.Listener {
            override fun step(step: String, detail: String?) {
                steps.add(step)
            }

            override fun beforeDialog(kind: String) {}
        })
        assertEquals(CameraInfo("X5", serial, "1.0.9", 80), info)
        assertEquals(listOf(CameraStep.SEARCHING, CameraStep.FOUND, CameraStep.CONNECTING), steps)
        val list = source.list()
        assertEquals(3, list.size)
        assertEquals(720.0, list[0].durationS!!, 0.0)
        assertEquals(FakeCameraSource.oscTimeMs("2026:12:05 14:05:00-08:00"), list[0].modifiedMs)
        assertEquals(1796508300000L, list[0].modifiedMs)
        assertNull(list[1].durationS)
        // No time in the list: the time of the file name, the same in each call.
        assertEquals(RecordingRules.nameTimeMs("VID_20261204_090000_00_002.insv"), list[1].modifiedMs)
        assertTrue(list[0].supported)
        assertFalse(list[2].supported)
        assertNotNull(source.thumbnail(list[0].path))
        camera.gone = true
        try {
            source.info()
            throw AssertionError("no error")
        } catch (e: CameraException) {
            assertEquals(CameraErr.GONE, e.code)
        }
        try {
            source.connect(object : CameraSource.Listener {
                override fun step(step: String, detail: String?) {}
                override fun beforeDialog(kind: String) {}
            })
            throw AssertionError("no error")
        } catch (e: CameraException) {
            assertEquals(CameraErr.NOT_FOUND, e.code)
        }
    }
}
