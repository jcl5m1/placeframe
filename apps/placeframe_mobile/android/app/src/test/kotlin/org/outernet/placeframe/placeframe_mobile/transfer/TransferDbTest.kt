package org.outernet.placeframe.placeframe_mobile.transfer

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import java.io.File
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TransferDbTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val file = File(context.noBackupFilesDir, "q${System.nanoTime()}.db")
    private var clock = 1_000L
    private var db = TransferDb(context, file) { clock }

    @After
    fun close() = db.close()

    private fun row(name: String = "VID_1.insv", user: String = "ann", serial: String? = null) = Row(
        name = name, size = 100, modifiedMs = 7, localPath = "/x/$name", server = "https://pf.test/mapper/api", user = user,
        cameraSerial = serial, batch = "b1", target = Target(newMap = true, group = "g1", folder = "home", newName = "Lake house", replace = true),
    )

    @Test
    fun `a row keeps all its values, also after the database opens again`() {
        val id = db.insert(row())
        db.move(id, listOf(St.COPIED), St.UPLOADING) { uploadId("u1"); uploadedBytes(40); sha256("ab") }
        db.close()
        db = TransferDb(context, file) { clock }
        val r = db.get(id)!!
        assertEquals(St.UPLOADING, r.state)
        assertEquals("u1", r.uploadId)
        assertEquals(40, r.uploadedBytes)
        assertEquals("ab", r.sha256)
        assertEquals(7, r.modifiedMs)
        assertEquals(Target(null, true, "g1", "home", "Lake house", true), r.target)
        assertEquals("https://pf.test/mapper/api", r.server)
        assertEquals("ann", r.user)
        assertEquals(true, r.toMap()["has_copy"])
        assertFalse(r.toMap().containsKey("local_path"))
    }

    @Test
    fun `the same recording is not added two times`() {
        val a = db.insert(row())
        assertEquals(a, db.insert(row()))
        assertTrue(db.insert(row(name = "VID_2.insv")) != a)
        assertTrue(db.insert(row(user = "bob")) != a) // another user's row is another row
        assertTrue(db.insert(row(serial = "X5-1")) != a) // the same name on another camera
        assertEquals(4, db.all().size)
        // After a cancel, the recording can be added again.
        db.move(a, listOf(St.COPIED), St.CANCELLED)
        assertTrue(db.insert(row()) != a)
    }

    @Test
    fun `a state change is refused when the row is in another state or the rules do not allow it`() {
        val id = db.insert(row())
        assertFalse(db.move(id, listOf(St.UPLOADING), St.UPLOADED))
        assertFalse(db.move(id, listOf(St.COPIED), St.DONE))
        assertEquals(St.COPIED, db.get(id)!!.state)
        assertTrue(db.move(id, listOf(St.COPIED), St.CANCELLED))
        // The job's change comes after the user's cancel: it does not undo the cancel.
        assertFalse(db.move(id, St.UPLOADABLE, St.UPLOADING))
        assertFalse(db.update(id, St.UPLOADING) { uploadedBytes(50) })
        assertEquals(0, db.get(id)!!.uploadedBytes)
        assertFalse(db.move(999, listOf(St.COPIED), St.UPLOADING))
    }

    @Test
    fun `each change tells the listener and sets the change time`() {
        val seen = mutableListOf<String?>()
        db.onChange = { _, r -> seen += r?.state }
        val id = db.insert(row())
        clock = 2_000
        db.move(id, listOf(St.COPIED), St.UPLOADING)
        db.update(id, St.UPLOADING) { uploadedBytes(10) }
        assertEquals(2_000, db.get(id)!!.updatedMs)
        assertEquals(1_000, db.get(id)!!.createdMs)
        db.move(id, listOf(St.UPLOADING), St.FAILED) { error(Err.REFUSED, "no") }
        assertFalse(db.remove(999))
        assertTrue(db.remove(id))
        assertEquals(listOf(St.COPIED, St.UPLOADING, St.UPLOADING, St.FAILED, null), seen)
    }

    @Test
    fun `only a row in a final state can be removed, and old done rows go after 30 days`() {
        val id = db.insert(row())
        assertFalse(db.remove(id))
        db.move(id, listOf(St.COPIED), St.UPLOADED)
        db.move(id, listOf(St.UPLOADED), St.PROCESSING)
        db.move(id, listOf(St.PROCESSING), St.DONE)
        val failed = db.insert(row(name = "VID_2.insv"))
        db.move(failed, listOf(St.COPIED), St.FAILED)
        clock += 29L * 86_400_000
        assertEquals(0, db.removeOldDone())
        clock += 2L * 86_400_000
        assertEquals(1, db.removeOldDone())
        assertNull(db.get(id))
        assertEquals(St.FAILED, db.get(failed)!!.state) // a failed row stays until the user removes it
    }

    @Test
    fun `the next row for the upload is the oldest one of this server and user, and no row that waits for a sign-in`() {
        val a = db.insert(row("VID_1.insv"))
        val b = db.insert(row("VID_2.insv"))
        db.insert(row("VID_3.insv", user = "bob"))
        assertEquals(a, db.nextUpload("https://pf.test/mapper/api", "ann")!!.id)
        db.move(a, listOf(St.COPIED), St.PAUSED)
        assertEquals(b, db.nextUpload("https://pf.test/mapper/api", "ann")!!.id)
        db.move(b, listOf(St.COPIED), St.UPLOAD_WAITING) { error(Err.SIGN_IN, "Sign in again") }
        assertNull(db.nextUpload("https://pf.test/mapper/api", "ann"))
        assertNull(db.nextUpload("https://other.test/mapper/api", "bob"))
        db.move(b, listOf(St.UPLOAD_WAITING), St.COPIED) { error(null, null) }
        assertEquals(b, db.nextUpload("https://pf.test/mapper/api", "ann")!!.id)
    }
}
