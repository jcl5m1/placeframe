package org.outernet.placeframe.placeframe_mobile.transfer

import androidx.test.core.app.ApplicationProvider
import java.io.File
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

// #545: the map by GPS, late information with POST /uploads/{id}/info (UploadClient.info, UploadInfo), the server's
// match and shared_candidate in the job poll, and a second upload to another user's map.
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UploadInfoTest {
    private val piece = 64 * 1024
    private lateinit var server: MockWebServer
    private lateinit var mapper: FakeMapper
    private lateinit var db: TransferDb
    private lateinit var dir: File
    private lateinit var base: String

    private val tokens = object : TokenSource {
        override fun token(): String = "at1"
        override fun refreshAfter401(stale: String): String = "at1"
    }

    @Before
    fun setUp() {
        mapper = FakeMapper()
        server = MockWebServer().apply { dispatcher = mapper; start() }
        base = server.url("/api").toString()
        dir = File(ApplicationProvider.getApplicationContext<android.content.Context>().noBackupFilesDir, "imports").apply { mkdirs() }
        db = TransferDb(ApplicationProvider.getApplicationContext(), File(dir, "i${System.nanoTime()}.db"))
    }

    @After
    fun tearDown() {
        db.close()
        server.shutdown()
    }

    private fun client() = UploadClient(base, tokens, OkHttpClient())
    private fun info() = UploadInfo(db) { client() }
    private fun row(id: Long) = db.get(id)!!

    private fun add(target: Target = Target(mapId = Target.GPS), keep: Boolean = false, camera: String? = null, name: String = "VID_1.insv"): Long {
        val n = piece + 10
        val data = ByteArray(n) { (it * 7).toByte() }.also { "ftyp".toByteArray().copyInto(it, 4) }
        val f = File(dir, "${System.nanoTime()}_$name").apply { writeBytes(data) }
        return db.insert(
            Row(name = name, size = n.toLong(), modifiedMs = 5, localPath = f.path, server = base, user = "ann",
                target = target, keepCopy = keep, cameraPath = camera, source = if (camera != null) "saf" else "local"),
        )
    }

    private fun upload() {
        val waiter = object : Waiter {
            override fun sleep(ms: Long): Boolean = true
        }
        Uploader(db, { UploadClient(it, tokens, OkHttpClient()) }, waiter, { false }, { 0L }, { 0.5 }, piece, { true }).runQueue(base, "ann")
    }

    @Test
    fun `the map by GPS sends map_id gps, no new map, and the note`() {
        add(Target(mapId = Target.GPS, locationNote = "Lake house"))
        upload()
        val b = mapper.uploads["u1"]!!.body
        assertEquals("gps", b.getString("map_id"))
        assertFalse(b.getBoolean("new_map"))
        assertFalse(b.has("group"))
        assertFalse(b.has("allow_shared"))
        assertEquals("Lake house", b.getString("location_note"))
    }

    @Test
    fun `UploadClient info posts the fields to the upload's info endpoint`() {
        add()
        upload()
        val r = client().info("u1", JSONObject().put("location_note", "Library, 2nd floor"))
        assertEquals(200, r.code)
        assertEquals("Library, 2nd floor", mapper.uploads["u1"]!!.infos.single().getString("location_note"))
        assertEquals("location_note", UploadClient.json(r).getJSONArray("applied").getString(0))
        assertTrue(mapper.calls.contains("POST /uploads/u1/info"))
    }

    @Test
    fun `before the upload is created the row keeps the change, and POST uploads sends it`() {
        val id = add()
        val out = info().send(id, mapOf("new_map" to true, "new_name" to " Garden ", "folder" to "home", "location_note" to "Back yard"))
        assertEquals(false, out["sent"])
        assertEquals(listOf("map", "new_name", "folder", "location_note"), out["applied"])
        val t = row(id).target
        assertTrue(t.newMap)
        assertNull(t.mapId)
        assertEquals("Garden", t.newName)
        upload()
        val b = mapper.uploads["u1"]!!.body
        assertTrue(b.getBoolean("new_map"))
        assertEquals(row(id).batch, b.getString("group"))
        assertEquals("home", b.getString("folder"))
        assertEquals("Back yard", b.getString("location_note"))
        assertTrue(mapper.calls.none { it.endsWith("/info") })
    }

    @Test
    fun `after the upload the change goes to the server while the job waits`() {
        val id = add()
        upload()
        val out = info().send(id, mapOf("map_id" to "map7", "new_name" to "Lake 2", "replace" to true))
        assertEquals(true, out["sent"])
        assertEquals(emptyMap<String, String>(), out["not_applied"])
        val sent = mapper.uploads["u1"]!!.infos.single()
        assertEquals("map7", sent.getString("map_id"))
        assertEquals("Lake 2", sent.getString("new_name"))
        assertTrue(sent.getBoolean("replace"))
        assertFalse(sent.has("location_note"))
        assertEquals("map7", row(id).target.mapId)
    }

    @Test
    fun `too late for the map, the server's reason comes back, and the row keeps its old target but the note`() {
        val id = add()
        upload()
        mapper.uploads["u1"]!!.jobState = "running"
        val out = info().send(id, mapOf("map_id" to "map7", "location_note" to "Kitchen"))
        @Suppress("UNCHECKED_CAST")
        val notApplied = out["not_applied"] as Map<String, String>
        assertTrue(notApplied["map"]!!.startsWith("the job of this upload has started"))
        assertEquals(Target.GPS, row(id).target.mapId)
        assertEquals("Kitchen", row(id).target.locationNote)
        assertEquals("Kitchen", row(id).serverInfo.locationNote)
    }

    @Test
    fun `an upload that the server does not know is refused, and the row keeps its old target`() {
        val id = add()
        upload()
        mapper.uploads.clear()
        val e = assertThrows(InfoRefused::class.java) { info().send(id, mapOf("map_id" to "map7")) }
        assertEquals("not_found", e.code)
        assertEquals(Target.GPS, row(id).target.mapId)
    }

    @Test
    fun `the job poll keeps the match, the GPS state and another user's map`() {
        val id = add()
        upload()
        mapper.uploads["u1"]!!.apply {
            jobState = "running"
            match = JSONObject().put("outcome", JSONObject.NULL).put("by", "time").put("gps", "none").put("text", "Grouped by time.")
            shared = JSONObject().put("map_id", "m9").put("name", "Library").put("owner", "bob").put("distance_m", 120)
        }
        JobPoller(db) { client() }.poll(base, "ann")
        val i = row(id).serverInfo
        assertEquals("Grouped by time.", i.matchText)
        assertEquals("none", i.matchGps)
        assertEquals(SharedCandidate("m9", "Library", "bob", 120), i.shared)
        val m = row(id).toMap()
        assertEquals("none", m["match_gps"])
        assertEquals(mapOf("map_id" to "m9", "name" to "Library", "owner" to "bob", "distance_m" to 120L), m["shared_candidate"])
        // Kept in the database, also after a restart (a new TransferDb reads the column).
        assertEquals(i, TransferDb.serverOf(TransferDb.serverJson(i)))
    }

    @Test
    fun `another user's map, a new row with allow_shared takes the kept copy`() {
        val id = add(keep = true)
        upload()
        val path = row(id).localPath!!
        val (newId, camera) = info().addToShared(id, "m9")
        assertFalse(camera)
        assertNull(row(id).localPath)
        val n = row(newId)
        assertEquals(St.COPIED, n.state)
        assertEquals(path, n.localPath)
        assertEquals(Target(mapId = "m9", allowShared = true), n.target)
        upload()
        // A second upload on purpose: the check of the server (which has the recording) does not end it.
        assertEquals(St.PROCESSING, row(newId).state)
        assertEquals("u2", row(newId).uploadId)
        val b = mapper.uploads["u2"]!!.body
        assertEquals("m9", b.getString("map_id"))
        assertTrue(b.getBoolean("allow_shared"))
    }

    @Test
    fun `another user's map without a copy, from the camera again, else refused`() {
        val cam = add(camera = "content://drive/VID_1.insv")
        upload()
        val (newId, camera) = info().addToShared(cam, "m9")
        assertTrue(camera)
        assertEquals(St.SELECTED, row(newId).state)
        assertEquals("content://drive/VID_1.insv", row(newId).cameraPath)
        val local = add(name = "VID_2.insv")
        db.move(local, listOf(St.COPIED), St.PAUSED)
        db.move(local, listOf(St.PAUSED), St.CANCELLED) { localPath(null) }
        assertEquals("no_copy", assertThrows(InfoRefused::class.java) { info().addToShared(local, "m9") }.code)
    }
}
