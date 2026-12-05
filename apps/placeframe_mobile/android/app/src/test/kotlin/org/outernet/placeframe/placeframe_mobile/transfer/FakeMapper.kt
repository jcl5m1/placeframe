package org.outernet.placeframe.placeframe_mobile.transfer

import java.security.MessageDigest
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.RecordedRequest
import org.json.JSONArray
import org.json.JSONObject

// The map updater's upload endpoints in memory, with the rules of placeframe-insta360 mapper/server.py: the
// fingerprint resume in POST /uploads, 409 with the server's offset, 422 for a bad piece checksum, 415 when the
// file is not an MP4, the job at the last piece, and 401 for a token that is not valid.
class FakeMapper : Dispatcher() {
    class Upload(val id: String, val fingerprint: String, val name: String, val size: Long, val sha256: String?, val body: JSONObject) {
        var data = ByteArray(0)
        var complete = false
        var state: String? = null // verifying, corrupt
        var jobState = "queued"
        var error: String? = null
        var mapName: String? = null
    }

    val uploads = LinkedHashMap<String, Upload>()
    val calls = mutableListOf<String>() // "PATCH /uploads/u1 offset=0"
    var validToken = "at1"
    var hasList = true // GET /uploads (a newer server)
    var verifies = 0 // this many status requests answer 'verifying' before the result
    var corruptNext = 0 // this many uploads end 'corrupt'
    var loseAnswers = 0 // this many pieces are stored, but the connection closes before the answer

    // Answers for the next requests of a kind, before the normal rules: "PATCH", "POST /uploads", "GET", "CHECK".
    val next = HashMap<String, ArrayDeque<MockResponse>>()
    fun answer(kind: String, r: MockResponse) = next.getOrPut(kind) { ArrayDeque() }.addLast(r)

    private var n = 0

    @Synchronized
    override fun dispatch(request: RecordedRequest): MockResponse {
        val path = request.requestUrl!!.encodedPath.removePrefix("/api")
        val method = request.method!!
        calls += "$method $path" + (request.getHeader("Upload-Offset")?.let { " offset=$it" } ?: "")
        if (request.getHeader("Authorization") != "Bearer $validToken") return json(401, JSONObject().put("detail", "session expired — sign in again"))
        val kind = when {
            method == "PATCH" -> "PATCH"
            method == "POST" && path == "/uploads" -> "POST /uploads"
            method == "POST" && path == "/uploads/check" -> "CHECK"
            else -> "GET"
        }
        next[kind]?.removeFirstOrNull()?.let { return it }
        if (kind == "CHECK") {
            val out = JSONArray()
            val files = JSONObject(request.body.readUtf8()).getJSONArray("files")
            for (i in 0 until files.length()) {
                val f = files.getJSONObject(i)
                val u = uploads.values.filter { it.name == f.getString("name") && it.size == f.getLong("size") && it.state != "corrupt" }
                    .let { c -> c.firstOrNull { it.complete } ?: c.firstOrNull() }
                val item = JSONObject().put("name", f.getString("name")).put("size", f.getLong("size"))
                when {
                    u == null -> item.put("status", "new")
                    u.complete -> item.put("status", "uploaded").put("upload_id", u.id).put("job_state", u.jobState).put("job_id", u.id)
                        .put("map_name", u.mapName ?: JSONObject.NULL).put("error", u.error ?: JSONObject.NULL)
                    else -> item.put("status", "paused").put("upload_id", u.id).put("offset", u.data.size)
                }
                out.put(item)
            }
            return MockResponse().setResponseCode(200).setBody(out.toString())
        }
        if (kind == "POST /uploads") {
            val b = JSONObject(request.body.readUtf8())
            val name = b.getString("filename")
            if (!name.endsWith(".insv")) return json(400, JSONObject().put("detail", "upload the raw .insv recording"))
            val fp = "$name|${b.getLong("size")}|${b.optLong("last_modified")}"
            uploads.values.firstOrNull { it.fingerprint == fp && !it.complete && it.state != "corrupt" }?.let {
                return json(200, JSONObject().put("id", it.id).put("offset", it.data.size).put("size", it.size).put("resumed", true))
            }
            val u = Upload("u${++n}", fp, name, b.getLong("size"), if (b.has("sha256")) b.getString("sha256") else null, b)
            uploads[u.id] = u
            return json(200, JSONObject().put("id", u.id).put("offset", 0).put("size", u.size).put("resumed", false))
        }
        if (method == "GET" && path == "/uploads") {
            if (!hasList) return json(405, JSONObject().put("detail", "Method Not Allowed"))
            val ids = request.requestUrl!!.queryParameter("ids")?.split(",") ?: uploads.keys.toList()
            val out = JSONArray()
            ids.mapNotNull { uploads[it] }.forEach { u ->
                out.put(
                    JSONObject().put("id", u.id).put("filename", u.name).put("size", u.size).put("offset", u.data.size)
                        .put("complete", u.complete).put("state", u.state ?: if (u.complete) "uploaded" else "paused")
                        .put("job_id", if (u.complete) u.id else JSONObject.NULL).put("job_state", if (u.complete) u.jobState else JSONObject.NULL)
                        .put("current", if (u.jobState == "running") "stitch" else JSONObject.NULL)
                        .put("error", u.error ?: JSONObject.NULL).put("map_name", u.mapName ?: JSONObject.NULL),
                )
            }
            return json(200, JSONObject().put("uploads", out))
        }
        val u = uploads[path.removePrefix("/uploads/")] ?: return json(404, JSONObject().put("detail", "unknown upload"))
        if (method == "GET") {
            if (u.state == "verifying") {
                if (verifies > 0) verifies-- else seal(u)
            }
            return json(200, status(u))
        }
        // PATCH
        if (u.state == "corrupt") return json(410, JSONObject().put("detail", "the upload is corrupt"))
        if (u.complete) return json(200, status(u))
        val data = request.body.readByteArray()
        val sum = request.getHeader("X-Chunk-SHA256") ?: ""
        if (sum.isNotEmpty() && sha(data) != sum.lowercase()) return json(422, JSONObject().put("detail", "chunk checksum mismatch — resend"))
        val offset = request.getHeader("Upload-Offset")!!.toLong()
        if (offset != u.data.size.toLong()) return json(409, JSONObject().put("offset", u.data.size))
        if (u.data.size + data.size > u.size) return json(400, JSONObject().put("detail", "chunk overruns declared size"))
        if (u.data.isEmpty() && !(data.size >= 8 && String(data, 4, 4) == "ftyp")) {
            return json(415, JSONObject().put("detail", "not an Insta360 recording (.insv is an MP4 file)"))
        }
        u.data += data
        if (loseAnswers > 0) {
            loseAnswers--
            if (u.data.size.toLong() == u.size) seal(u)
            return MockResponse().setSocketPolicy(okhttp3.mockwebserver.SocketPolicy.DISCONNECT_AFTER_REQUEST)
        }
        if (u.data.size.toLong() == u.size) {
            if (u.sha256 != null && verifies > 0) u.state = "verifying" else seal(u)
        }
        return json(200, status(u))
    }

    private fun seal(u: Upload) {
        if (corruptNext > 0 || (u.sha256 != null && sha(u.data) != u.sha256)) {
            if (corruptNext > 0) corruptNext--
            u.state = "corrupt"
            u.error = "the file's SHA-256 is different"
        } else {
            u.state = null
            u.complete = true
        }
    }

    private fun status(u: Upload) = JSONObject().put("id", u.id).put("offset", u.data.size).put("size", u.size).put("complete", u.complete)
        .put("job_id", if (u.complete) u.id else JSONObject.NULL).apply {
            if (u.state != null) put("state", u.state)
            if (u.error != null) put("error", u.error)
        }

    companion object {
        fun json(code: Int, j: JSONObject): MockResponse = MockResponse().setResponseCode(code).setBody(j.toString())
        fun sha(b: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }
    }
}
