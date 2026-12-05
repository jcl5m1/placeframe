package org.outernet.placeframe.placeframe_mobile.transfer

import android.content.Context
import android.content.Intent
import android.net.Uri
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
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

// The cable source against a test drive: the folders of an Insta360 card and plain folders, the folder picker and
// the kept permission, the copy with one file at a time, and a drive that goes away.
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SafCameraSourceTest {
    private class Host : SafHost {
        var drive: SafDrive? = SafDrive("Insta360 drive")
        var answer: Uri? = null
        val log = ArrayList<String>()
        var picks = 0
        var initial: Uri? = null

        override fun drive() = drive

        override fun pick(drive: SafDrive?, initial: Uri?): Uri? {
            picks++
            this.initial = initial
            log.add("pick")
            return answer
        }
    }

    private val context: Context = ApplicationProvider.getApplicationContext()
    private val folder = File(context.cacheDir, "drive${System.nanoTime()}").apply { mkdirs() }
    private val drive = TestDrive.make(folder)
    private val host = Host()
    private val events = ArrayList<String>()
    private val sleeps = ArrayList<Long>()
    private var onSleep: (() -> Unit)? = null
    private val listener = object : CameraSource.Listener {
        override fun step(step: String, detail: String?) {
            host.log.add(if (detail == null) step else "$step $detail")
        }

        override fun beforeDialog(kind: String) {
            host.log.add("say $kind")
        }
    }

    private val a = TestInsv.bytes(200_000, seconds = 754.0, seed = 1)
    private val b = TestInsv.bytes(120_000, seconds = 20.0, seed = 2)
    private val nameA = "VID_20261205_140500_00_001.insv"
    private val nameB = "VID_20261204_090000_00_002.insv"

    @Before
    fun start() {
        SafCameraSource.forget()
        host.answer = drive.tree
    }

    @After
    fun close() {
        folder.deleteRecursively()
    }

    private fun source(options: Map<String, Any?> = emptyMap(), waitMs: Long = 5_000) = SafCameraSource(
        context, host, options, searchMs = 3_000, waitMs = waitMs, pollMs = 1_000,
        sleep = {
            sleeps.add(it)
            onSleep?.invoke()
        },
        frame = { byteArrayOf(1, 2, 3) }, onDrive = { events.add(it) },
    )

    // The folders of an Insta360 card: two recordings with their small copies, a photo, and a recording of two files.
    private fun card() {
        drive.put("DCIM/Camera01/$nameA", a)
        drive.put("DCIM/Camera01/LRV_20261205_140500_01_001.lrv", ByteArray(100))
        drive.put("DCIM/Camera01/$nameB", b)
        drive.put("DCIM/Camera01/LRV_20261204_090000_01_002.lrv", ByteArray(100))
        drive.put("DCIM/Camera01/IMG_20261204_080000_00_003.insp", ByteArray(100))
        drive.put("DCIM/Camera01/VID_20261203_070000_00_004.insv", TestInsv.bytes(60_000, seed = 3))
        drive.put("DCIM/Camera01/VID_20261203_070000_10_004.insv", TestInsv.bytes(60_000, seed = 4))
        drive.put("DCIM/fileinfo_list.list", ByteArray(10))
        drive.put("MISC/THM/thumb.bin", ByteArray(10))
        drive.put("Android/data/x.insv", ByteArray(10))
    }

    private fun code(f: () -> Unit): String = try {
        f()
        "no error"
    } catch (e: CameraException) {
        e.code
    }

    @Test
    fun `an Insta360 card - the app says the picker's buttons, then the picker opens, and the recordings are found`() {
        card()
        val s = source()
        val info = s.connect(listener)
        assertEquals(listOf("searching", "found Insta360 drive", "say folder_picker", "pick", "connecting camera drive"), host.log)
        assertEquals("X5", info.model)
        assertEquals(SafCameraSource.serial(drive.tree), info.serial)
        assertNull(info.batteryPercent)
        val list = s.list().sortedByDescending { it.modifiedMs }
        assertEquals(listOf(nameA, nameB, "VID_20261203_070000_00_004.insv"), list.map { it.name })
        assertEquals(listOf(true, true, false), list.map { it.supported })
        assertEquals(a.size.toLong(), list[0].size)
        assertEquals(754.0, list[0].durationS!!, 0.001)
        assertEquals(20.0, list[1].durationS!!, 0.001)
        assertTrue(list[2].note!!.contains("two files"))
        // The small copy of a recording gives the row's picture.
        assertTrue(s.hasThumbnail(list[0].path))
        assertFalse(s.hasThumbnail(list[2].path))
        assertArrayEquals(byteArrayOf(1, 2, 3), s.thumbnail(list[0].path))
        assertNull(s.thumbnail(list[2].path))
        // The folders that the source read: the card, DCIM and Camera01. Not MISC and not Android.
        assertEquals(setOf("root", "root/DCIM", "root/DCIM/Camera01"), drive.queries.toSet())
    }

    @Test
    fun `the time of a recording is the time in its name, and it does not change`() {
        card()
        drive.put("DCIM/Camera01/walk.insv", TestInsv.bytes(50_000, seed = 9), modifiedMs = 1_750_000_000_000)
        val s = source()
        s.connect(listener)
        val first = s.list().associate { it.name to it.modifiedMs }
        assertEquals(RecordingRules.nameTimeMs(nameA), first[nameA])
        // A name with no time: the file time of the drive.
        assertEquals(1_750_000_000_000, first["walk.insv"])
        // The drive gives another file time (the phone's time zone changed): the list gives the same time.
        File(folder, "DCIM/Camera01/$nameA").setLastModified(1_600_000_000_000)
        s.disconnect()
        val again = source()
        again.connect(listener)
        assertEquals(first, again.list().associate { it.name to it.modifiedMs })
    }

    @Test
    fun `a folder that the user chooses directly - the card's DCIM folder, the Camera01 folder, a plain folder`() {
        card()
        drive.put("Walks/$nameA", a)
        drive.put("Walks/old/$nameB", b)
        for ((pick, names) in listOf(
            "root/DCIM" to setOf(nameA, nameB, "VID_20261203_070000_00_004.insv"),
            "root/DCIM/Camera01" to setOf(nameA, nameB, "VID_20261203_070000_00_004.insv"),
            "root/Walks" to setOf(nameA, nameB),
        )) {
            host.answer = drive.tree(pick)
            val s = source()
            s.connect(listener)
            assertEquals(pick, names, s.list().map { it.name }.toSet())
            s.disconnect()
            context.contentResolver.releasePersistableUriPermission(host.answer!!, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    }

    @Test
    fun `the next import of the same card needs no folder picker`() {
        card()
        val first = source().connect(listener)
        assertEquals(1, host.picks)
        host.log.clear()
        val s = source(mapOf("auto" to true))
        val second = s.connect(listener)
        assertEquals(1, host.picks)
        assertEquals(listOf("searching", "connecting camera drive"), host.log)
        assertEquals(first, second)
        assertEquals(3, s.list().size)
    }

    @Test
    fun `no drive - the screen that opens by itself does not open the picker`() {
        host.drive = null
        assertEquals(CameraErr.NOT_FOUND, code { source(mapOf("auto" to true)).connect(listener) })
        assertEquals(0, host.picks)
        assertEquals(listOf("searching"), host.log)
        assertTrue(sleeps.isEmpty())
    }

    @Test
    fun `no drive - the button waits for a drive, then opens the picker with its own line`() {
        card()
        host.drive = null
        val s = source()
        s.connect(listener)
        assertEquals(listOf(1_000L, 1_000L, 1_000L), sleeps)
        assertEquals(listOf("searching", "say folder_picker_no_drive", "pick", "connecting camera drive"), host.log)
        assertEquals(3, s.list().size)
    }

    @Test
    fun `a drive that comes during the search is found`() {
        card()
        host.drive = null
        onSleep = { if (sleeps.size == 2) host.drive = SafDrive("X5 drive") }
        source().connect(listener)
        assertEquals(2, sleeps.size)
        assertEquals(listOf("searching", "found X5 drive", "say folder_picker", "pick", "connecting camera drive"), host.log)
    }

    @Test
    fun `the user goes back in the picker, or chooses a folder with no recordings`() {
        card()
        host.answer = null
        assertEquals(CameraErr.PERMISSION, code { source().connect(listener) })
        host.answer = drive.tree("root/MISC")
        assertEquals(CameraErr.REFUSED, code { source().connect(listener) })
        // The wrong folder is not kept: the next connection opens the picker again.
        assertTrue(context.contentResolver.persistedUriPermissions.isEmpty())
        assertTrue(SafStore(context).trees().isEmpty())
        host.answer = drive.tree
        source().connect(listener)
        assertEquals(3, host.picks)
    }

    @Test
    fun `a recording opens at an offset, and only one file is open at a time`() {
        card()
        val s = source()
        s.connect(listener)
        val list = s.list()
        val ra = list.first { it.name == nameA }
        val rb = list.first { it.name == nameB }
        val one = s.open(ra.path, 150_000)
        assertEquals(150_000L, one.offset)
        val head = ByteArray(1000)
        assertEquals(1000, one.stream.read(head))
        assertArrayEquals(a.copyOfRange(150_000, 151_000), head)
        // While a recording is read, the source reads nothing more from the drive: the list is the last list, and
        // no picture is made.
        val queries = drive.queries.size
        val opens = drive.opens.size
        assertEquals(list, s.list())
        assertNull(s.thumbnail(rb.path))
        assertEquals(s.info().serial, SafCameraSource.serial(drive.tree))
        assertEquals(queries, drive.queries.size)
        assertEquals(opens, drive.opens.size)
        // The next open closes the stream before it.
        val two = s.open(rb.path, 0)
        assertEquals(0L, two.offset)
        try {
            one.stream.read()
            fail("the first stream is open")
        } catch (e: java.io.IOException) {
        }
        assertArrayEquals(b, two.stream.readBytes())
        two.stream.close()
        assertEquals(1, s.maxOpen)
        assertArrayEquals(byteArrayOf(1, 2, 3), s.thumbnail(rb.path))
    }

    @Test
    fun `a drive with no random access - the copy starts again from the first byte`() {
        card()
        val s = source()
        s.connect(listener)
        val ra = s.list().first { it.name == nameA }
        drive.stream = true
        val opened = s.open(ra.path, 50_000)
        assertEquals(0L, opened.offset)
        assertArrayEquals(a, opened.stream.readBytes())
        opened.stream.close()
    }

    @Test
    fun `Android took the permission away - the source says so, and the next connection opens the picker`() {
        card()
        val s = source()
        s.connect(listener)
        val ra = s.list().first { it.name == nameA }
        Thread.sleep(10)
        context.contentResolver.releasePersistableUriPermission(drive.tree, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        drive.denied = true
        SafCameraSource.forget()
        assertEquals(CameraErr.PERMISSION, code { s.info() })
        assertEquals(CameraErr.PERMISSION, code { s.open(ra.path, 0) })
        drive.denied = false
        source(mapOf("auto" to true)).connect(listener)
        assertEquals(2, host.picks)
    }

    // ------------------------------------------------------------------------------ with the copy (Copier)

    private val db by lazy { TransferDb(context, File(context.noBackupFilesDir, "s${System.nanoTime()}.db")) }
    private val dir by lazy { File(context.noBackupFilesDir, "imports${System.nanoTime()}").apply { mkdirs() } }
    private val space = object : Space {
        override fun free() = 100L shl 30
    }

    private class Recorded(val inner: CameraSource) : CameraSource by inner {
        val offsets = ArrayList<Pair<Long, Long>>() // asked, given

        override fun open(path: String, offset: Long): Opened = inner.open(path, offset).also { offsets.add(offset to it.offset) }
    }

    private fun copier() = Copier(db, dir, space, sleep = { sleeps.add(it) }, progressBytes = 10_000)

    private fun select(s: CameraSource, info: CameraInfo, name: String): Long {
        val rec = s.list().first { it.name == name }
        return db.insert(
            Row(
                source = "saf", cameraSerial = info.serial, cameraModel = info.model, cameraPath = rec.path, name = name, size = rec.size,
                modifiedMs = rec.modifiedMs, server = "https://pf.test/mapper/api", user = "ann", state = St.SELECTED, batch = "b1", target = Target(mapId = "m1"),
            ),
        )
    }

    private fun assertCopied(id: Long, bytes: ByteArray) {
        val r = db.get(id)!!
        assertEquals(St.COPIED, r.state)
        assertArrayEquals(bytes, File(r.localPath!!).readBytes())
        assertEquals(Uploader.hex(MessageDigest.getInstance("SHA-256").digest(bytes)), r.sha256)
    }

    @Test
    fun `recordings are copied from the drive to the phone, one file at a time`() {
        card()
        val s = source()
        val info = s.connect(listener)
        val ia = select(s, info, nameA)
        val ib = select(s, info, nameB)
        assertEquals(CopyEnd(CopyEndReason.DONE, 2, 0, 0, 2), copier().run(s, info.serial))
        assertCopied(ia, a)
        assertCopied(ib, b)
        assertEquals(1, s.maxOpen)
    }

    @Test
    fun `the drive goes away in the middle of a copy and comes back - the copy continues by itself from the bytes it has`() {
        card()
        val s = Recorded(source())
        val info = s.connect(listener)
        val ia = select(s, info, nameA)
        drive.cutOnce = 70_000
        drive.onCut = { drive.gone = true }
        // The user connects the cable again after some seconds.
        onSleep = { if (sleeps.size == 3) drive.gone = false }
        assertEquals(CopyEnd(CopyEndReason.DONE, 1, 0, 0, 1), copier().run(s, info.serial))
        assertCopied(ia, a)
        assertEquals(listOf(0L to 0L, 70_000L to 70_000L), s.offsets)
        assertEquals(listOf("drive_gone", "drive_back"), events)
    }

    @Test
    fun `the drive does not come back - the rows wait, and the next connection continues with no picker`() {
        card()
        val first = Recorded(source())
        val info = first.connect(listener)
        val ia = select(first, info, nameA)
        val ib = select(first, info, nameB)
        drive.cutOnce = 70_000
        drive.onCut = { drive.gone = true }
        assertEquals(CopyEnd(CopyEndReason.CAMERA_GONE, 0, 2, 0, 2), copier().run(first, info.serial))
        assertEquals(listOf("drive_gone"), events)
        assertEquals(St.COPY_WAITING, db.get(ia)!!.state)
        assertEquals(70_000L, db.get(ia)!!.copiedBytes)
        assertEquals(Err.CAMERA_GONE, db.get(ib)!!.errorCode)
        // The source waited one time for the drive (5 polls); the tries after that ended at once.
        assertEquals(5, sleeps.count { it == 1_000L })
        assertEquals(CameraErr.GONE, code { first.info() })
        first.disconnect()

        // The cable is in again and the user opens Import.
        drive.gone = false
        val second = Recorded(source(mapOf("auto" to true)))
        val again = second.connect(listener)
        assertEquals(1, host.picks)
        assertEquals(info.serial, again.serial)
        assertEquals(CopyEnd(CopyEndReason.DONE, 2, 0, 0, 2), copier().run(second, again.serial))
        assertCopied(ia, a)
        assertCopied(ib, b)
        assertEquals(listOf(70_000L to 70_000L, 0L to 0L), second.offsets)
    }

    @Test
    fun `a card and a folder of the phone have different names in the queue`() {
        val card = Uri.parse("content://com.android.externalstorage.documents/tree/3A1F-0B2C%3A")
        val dcim = Uri.parse("content://com.android.externalstorage.documents/tree/3A1F-0B2C%3ADCIM")
        val phone = Uri.parse("content://com.android.externalstorage.documents/tree/primary%3ADownload%2Fwalks")
        assertEquals("card-3A1F-0B2C", SafCameraSource.serial(card))
        // The same card through its DCIM folder is the same card: no second copy of a recording.
        assertEquals("card-3A1F-0B2C", SafCameraSource.serial(dcim))
        assertTrue(SafCameraSource.isCard(card))
        assertFalse(SafCameraSource.isCard(phone))
        assertTrue(SafCameraSource.serial(phone).startsWith("folder-"))
        assertEquals("20261205_140500_1", SafCameraSource.key("VID_20261205_140500_00_001.insv"))
        assertEquals(SafCameraSource.key("VID_20261205_140500_00_001.insv"), SafCameraSource.key("LRV_20261205_140500_01_001.lrv"))
        assertNotNull(SafCameraSource.key("LRV_20261205_140500_11_017.lrv"))
        assertNull(SafCameraSource.key("walk.insv"))
    }
}
