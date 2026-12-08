package org.outernet.placeframe.placeframe_mobile.transfer

import java.io.File
import java.io.IOException
import org.json.JSONObject

// A request of the user that the server refused (403, 404), or that the queue cannot do. [code] goes to the
// Flutter side as the error code, the message is the text for the user.
class InfoRefused(val code: String, message: String) : Exception(message)

// Late information for a row (#545, the app's side of the web page's #541): another target, or the location note.
// The upload never waits for it. This class has no Android code.
class UploadInfo(private val db: TransferDb, private val client: (server: String) -> UploadClient) {
    // [fields]: the keys of POST /uploads/{id}/info that the user changed: map_id, new_map, new_name, folder,
    // replace, location_note. The row keeps them, so that an upload that is not created yet sends them with
    // POST /uploads. A row with an upload id sends them to the server now. The answer: {applied: [...],
    // not_applied: {field: reason}, sent: Boolean}. When the server did not take the map fields (its job
    // started), the row keeps its old target.
    fun send(id: Long, fields: Map<String, Any?>): Map<String, Any?> {
        val before = db.get(id) ?: throw InfoRefused("no_row", "The recording is not in the list any more.")
        db.setTarget(id, merged(before.target, before.batch, fields))
        val row = db.get(id)!!
        val uploadId = row.uploadId
            ?: return mapOf("applied" to applied(fields), "not_applied" to emptyMap<String, String>(), "sent" to false)
        val r = client(row.server).info(uploadId, body(row.target, fields))
        when (r.code) {
            200 -> {}
            403, 404 -> {
                db.setTarget(id, before.target)
                throw InfoRefused(if (r.code == 403) "forbidden" else "not_found", UploadClient.detail(r))
            }
            else -> {
                // The row keeps the information: a note goes with a new upload, a target until the job starts.
                throw IOException("The server did not take the change now (${UploadClient.detail(r)}). Try again later.")
            }
        }
        val j = UploadClient.json(r)
        val notApplied = j.optJSONObject("not_applied")?.let { o -> o.keys().asSequence().associateWith { o.optString(it) } } ?: emptyMap()
        if (notApplied.keys.any { it != "location_note" }) {
            // Too late for the map: the server's target stays, and so does the row's.
            db.setTarget(id, before.target.copy(locationNote = row.target.locationNote))
        }
        val applied = j.optJSONArray("applied")?.let { a -> (0 until a.length()).map { a.optString(it) } } ?: emptyList()
        val now = db.get(id)!!.serverInfo
        db.setServerInfo(
            id,
            now.copy(
                mapId = Uploader.text(j, "map_id") ?: now.mapId,
                mapName = Uploader.text(j, "map_name") ?: now.mapName,
                locationNote = if (j.has("location_note")) Uploader.text(j, "location_note") else now.locationNote,
            ),
        )
        return mapOf("applied" to applied, "not_applied" to notApplied, "sent" to true)
    }

    // Adds the recording of row [id] to another user's map [mapId] as well, after the user agreed (#517, #545): a
    // new row with allow_shared, so a second upload and a second job. The new row takes the copy on the phone when
    // the first upload does not need it any more; else it copies the recording from the camera again. Returns the
    // new row's id and whether it waits for the camera.
    fun addToShared(id: Long, mapId: String): Pair<Long, Boolean> {
        val r = db.get(id) ?: throw InfoRefused("no_row", "The recording is not in the list any more.")
        val target = Target(mapId = mapId, allowShared = true, locationNote = r.target.locationNote)
        val done = r.state in listOf(St.PROCESSING, St.DONE, St.JOB_FAILED)
        val copy = r.localPath?.let(::File)?.takeIf { done && it.isFile && it.length() == r.size && !it.path.endsWith(".part") }
        val base = Row(
            batch = r.batch, source = r.source, cameraSerial = r.cameraSerial, cameraModel = r.cameraModel,
            cameraPath = r.cameraPath, name = r.name, size = r.size, modifiedMs = r.modifiedMs, server = r.server,
            user = r.user, target = target, keepCopy = r.keepCopy,
        )
        return when {
            copy != null -> {
                db.update(id, r.state) { localPath(null) }
                db.insert(base.copy(localPath = copy.path, copiedBytes = r.size, sha256 = r.sha256, state = St.COPIED), dedupe = false) to false
            }
            r.cameraPath != null -> db.insert(base.copy(state = St.SELECTED), dedupe = false) to true
            else -> throw InfoRefused("no_copy", "The recording is not on the phone any more. Import it again to add it to that map.")
        }
    }

    companion object {
        // The fields of the request that the user changed, by the server's names: the target fields are "map".
        private fun applied(fields: Map<String, Any?>): List<String> =
            fields.keys.map { if (it in TARGET_KEYS) "map" else it }.distinct()

        private val TARGET_KEYS = setOf("map_id", "new_map", "group", "allow_shared")

        fun merged(t: Target, batch: String, f: Map<String, Any?>): Target {
            var out = t
            if ("map_id" in f || "new_map" in f) {
                val newMap = f["new_map"] == true
                val mapId = if (newMap) null else f["map_id"] as? String
                out = out.copy(mapId = mapId, newMap = mapId == null, group = if (mapId == null) batch else null, allowShared = false)
            }
            (f["new_name"] as? String)?.let { out = out.copy(newName = it.trim()) }
            (f["folder"] as? String)?.let { out = out.copy(folder = it.trim()) }
            (f["replace"] as? Boolean)?.let { out = out.copy(replace = it) }
            (f["location_note"] as? String)?.let { out = out.copy(locationNote = it.trim().take(NOTE_MAX)) }
            return out
        }

        fun body(t: Target, f: Map<String, Any?>): JSONObject {
            val j = JSONObject()
            if ("map_id" in f || "new_map" in f) {
                if (t.newMap) j.put("new_map", true).put("group", t.group) else j.put("map_id", t.mapId)
            }
            if ("new_name" in f) j.put("new_name", t.newName)
            if ("folder" in f) j.put("folder", t.folder)
            if ("replace" in f) j.put("replace", t.replace)
            if ("location_note" in f) j.put("location_note", t.locationNote)
            return j
        }

        // The server's information of an item of GET /uploads.
        fun serverInfoOf(item: JSONObject, before: ServerInfo): ServerInfo {
            val m = item.optJSONObject("match")
            val sc = item.optJSONObject("shared_candidate")
            return ServerInfo(
                matchText = m?.let { Uploader.text(it, "text") } ?: before.matchText,
                matchGps = m?.let { Uploader.text(it, "gps") } ?: before.matchGps,
                matchBy = m?.let { Uploader.text(it, "by") } ?: before.matchBy,
                mapId = Uploader.text(item, "map_id") ?: before.mapId,
                mapName = Uploader.text(item, "map_name") ?: before.mapName,
                locationNote = if (item.has("location_note")) Uploader.text(item, "location_note") else before.locationNote,
                shared = sc?.optString("map_id")?.ifEmpty { null }?.let {
                    SharedCandidate(it, Uploader.text(sc, "name"), Uploader.text(sc, "owner"), if (sc.isNull("distance_m")) null else sc.optLong("distance_m"))
                } ?: before.shared,
            )
        }

        const val NOTE_MAX = 500
    }
}
