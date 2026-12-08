package org.outernet.placeframe.placeframe_mobile.transfer

import java.util.concurrent.TimeUnit
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject

// The map updater's recording upload protocol (placeframe-insta360 mapper/server.py), as the web upload page uses
// it. [base] is the map updater API, for example https://host/mapper/api.
//   POST  /uploads/check   {files: [{name, size}]}  -> [{name, size, status: new|paused|uploading|uploaded, ...}]
//   POST  /uploads         {filename, size, last_modified, map_id ("gps": the server picks it) | new_map + group,
//                           folder, new_name, replace, allow_shared?, location_note?, sha256, client}
//                                                    -> {id, offset, size, resumed}
//   GET   /uploads/{id}                              -> {offset, size, complete, job_id, state?, error?}
//   PATCH /uploads/{id}    body: one piece; headers Upload-Offset, X-Chunk-SHA256
//                                                    -> {offset, complete, job_id?, state?}
//   GET   /uploads?ids=a,b                           -> {uploads: [...]}  (a newer server only)
//   POST  /uploads/{id}/info {location_note?, map_id | new_map + group?, new_name?, folder?, replace?, allow_shared?}
//                                                    -> {applied: [...], not_applied: {field: reason}, map_id, map_name, ...}
//         Information after the upload began (#541, #545). The map fields are taken until the server's job starts;
//         later they come back in not_applied with the reason. location_note is always taken.
// Each request has "Authorization: Bearer <access token>". On 401 the client asks for one token refresh and sends
// the request one more time. A second 401 is SignInNeeded.
class UploadClient(private val base: String, private val tokens: TokenSource, http: OkHttpClient) {
    // A piece that is slower than 100 kB/s is given up: a dead connection must not hold the upload.
    private val http = http.newBuilder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .writeTimeout(60, TimeUnit.SECONDS)
        .callTimeout(30 + PIECE / 100_000L, TimeUnit.SECONDS)
        // No silent second try on a new connection: after each interruption the uploader asks the server
        // for its offset.
        .retryOnConnectionFailure(false)
        .build()

    fun check(name: String, size: Long): HttpReply {
        val files = JSONArray().put(JSONObject().put("name", name).put("size", size))
        return call("POST", "/uploads/check", JSONObject().put("files", files).toString().toRequestBody(JSON))
    }

    // The check for many files in one request: the list of the camera's recordings.
    fun checkAll(files: List<Pair<String, Long>>): HttpReply {
        val list = JSONArray()
        files.forEach { (name, size) -> list.put(JSONObject().put("name", name).put("size", size)) }
        return call("POST", "/uploads/check", JSONObject().put("files", list).toString().toRequestBody(JSON))
    }

    fun create(r: Row): HttpReply {
        val t = r.target
        val body = JSONObject()
            .put("filename", r.name).put("size", r.size).put("last_modified", r.modifiedMs)
            .put("map_id", t.mapId ?: JSONObject.NULL).put("new_map", t.newMap)
            .put("folder", t.folder).put("new_name", t.newName).put("replace", t.replace)
            .put("client", CLIENT)
        if (t.newMap && t.group != null) body.put("group", t.group)
        if (t.allowShared) body.put("allow_shared", true)
        if (t.locationNote.isNotEmpty()) body.put("location_note", t.locationNote)
        // An older server does not know sha256 and client and does not read them.
        if (r.sha256 != null) body.put("sha256", r.sha256)
        return call("POST", "/uploads", body.toString().toRequestBody(JSON))
    }

    fun status(uploadId: String): HttpReply = call("GET", "/uploads/$uploadId", null)

    fun piece(uploadId: String, offset: Long, data: ByteArray, length: Int, sha256: String): HttpReply =
        call("PATCH", "/uploads/$uploadId", data.toRequestBody(BYTES, 0, length), mapOf("Upload-Offset" to offset.toString(), "X-Chunk-SHA256" to sha256))

    // The user's uploads with their job states. An older server answers 405 (or 404).
    fun list(ids: Collection<String>): HttpReply = call("GET", "/uploads?ids=" + ids.joinToString(","), null)

    // Optional information for an upload that began: the location note, or another target (#545).
    fun info(uploadId: String, fields: JSONObject): HttpReply = call("POST", "/uploads/$uploadId/info", fields.toString().toRequestBody(JSON))

    private fun call(method: String, path: String, body: RequestBody?, headers: Map<String, String> = emptyMap()): HttpReply {
        var token = tokens.token()
        for (attempt in 0..1) {
            val rq = Request.Builder().url(base.trimEnd('/') + path).method(method, body).header("Authorization", "Bearer $token")
            headers.forEach { (k, v) -> rq.header(k, v) }
            val reply = http.newCall(rq.build()).execute().use { r ->
                HttpReply(r.code, r.body?.string() ?: "", r.header("Retry-After")?.trim()?.toLongOrNull())
            }
            if (reply.code != 401) return reply
            if (attempt == 1) break
            token = tokens.refreshAfter401(token)
        }
        throw SignInNeeded()
    }

    companion object {
        const val PIECE = 8 * 1024 * 1024 // the server takes pieces up to 64 MB
        const val CLIENT = "app"
        private val JSON = "application/json".toMediaType()
        private val BYTES = "application/octet-stream".toMediaType()

        // The text of an error answer: FastAPI sends {"detail": "..."}.
        fun detail(r: HttpReply): String = try {
            JSONObject(r.body).optString("detail").ifEmpty { "HTTP ${r.code}" }
        } catch (e: Exception) {
            "HTTP ${r.code}"
        }

        fun json(r: HttpReply): JSONObject = try {
            JSONObject(r.body)
        } catch (e: Exception) {
            JSONObject()
        }
    }
}
