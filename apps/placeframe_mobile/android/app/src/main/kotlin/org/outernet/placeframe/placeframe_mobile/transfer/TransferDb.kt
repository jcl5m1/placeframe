package org.outernet.placeframe.placeframe_mobile.transfer

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import java.io.File
import org.json.JSONObject

// The queue of recordings: SQLite file transfer.db in noBackupFilesDir (not in Android's cloud backup). This class
// is the only owner of the queue state. Each state change is one transaction, so after a process kill the row's
// state and byte counts tell where to continue.
class TransferDb(context: Context, file: File = File(context.noBackupFilesDir, "transfer.db"), private val now: () -> Long = System::currentTimeMillis) :
    SQLiteOpenHelper(context, file.path, null, 2) {

    // Called after each committed change of a row (on the thread that made the change); id only for a removed row.
    @Volatile
    var onChange: ((id: Long, row: Row?) -> Unit)? = null

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """CREATE TABLE transfer (
            id INTEGER PRIMARY KEY AUTOINCREMENT, batch TEXT NOT NULL, source TEXT NOT NULL, camera_serial TEXT,
            camera_model TEXT, camera_path TEXT, name TEXT NOT NULL, size INTEGER NOT NULL, modified_ms INTEGER NOT NULL,
            local_path TEXT, copied_bytes INTEGER NOT NULL DEFAULT 0, sha256 TEXT, server TEXT NOT NULL,
            user TEXT NOT NULL, target_json TEXT NOT NULL, upload_id TEXT, uploaded_bytes INTEGER NOT NULL DEFAULT 0,
            job_id TEXT, job_state TEXT, job_text TEXT, state TEXT NOT NULL, error_code TEXT, error_text TEXT,
            retries INTEGER NOT NULL DEFAULT 0, next_try_ms INTEGER NOT NULL DEFAULT 0,
            keep_copy INTEGER NOT NULL DEFAULT 0, created_ms INTEGER NOT NULL, updated_ms INTEGER NOT NULL,
            server_json TEXT)""",
        )
        db.execSQL("CREATE INDEX transfer_state ON transfer (state)")
    }

    // Version 2 (#545): server_json, what GET /uploads said about the job.
    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) db.execSQL("ALTER TABLE transfer ADD COLUMN server_json TEXT")
    }

    // Adds a row. A recording that is in the queue already (same server, user, camera, name and size, and not
    // cancelled or failed) is not added again: the id of that row comes back. [dedupe] false: a second upload of
    // the same recording on purpose (to another user's map).
    fun insert(r: Row, dedupe: Boolean = true): Long {
        val db = writableDatabase
        var id: Long
        db.beginTransaction()
        try {
            val dup = one(
                db,
                "server=? AND user=? AND name=? AND size=? AND IFNULL(camera_serial,'')=? AND state NOT IN (?,?,?)",
                arrayOf(r.server, r.user, r.name, r.size.toString(), r.cameraSerial ?: "", St.CANCELLED, St.FAILED, St.JOB_FAILED),
            )
            if (dedupe && dup != null) {
                db.setTransactionSuccessful()
                return dup.id
            }
            val t = now()
            id = db.insertOrThrow("transfer", null, values(r.copy(createdMs = t, updatedMs = t)))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        changed(id)
        return id
    }

    fun get(id: Long): Row? = one(readableDatabase, "id=?", arrayOf(id.toString()))

    fun all(): List<Row> = list(readableDatabase, null, null)

    fun inStates(states: Collection<String>): List<Row> =
        list(readableDatabase, "state IN (${states.joinToString(",") { "?" }})", states.toTypedArray())

    // The next row for the upload job: the oldest row of this server and user that can upload. A row that waits
    // for a sign-in is not in the answer. The caller looks at next_try_ms.
    fun nextUpload(server: String, user: String): Row? = list(
        readableDatabase,
        "server=? AND user=? AND state IN (?,?,?) AND NOT (state=? AND IFNULL(error_code,'')=?)",
        arrayOf(server, user, St.COPIED, St.UPLOADING, St.UPLOAD_WAITING, St.UPLOAD_WAITING, Err.SIGN_IN),
        "1",
    ).firstOrNull()

    // One state change in one transaction. It is refused (false) when the row is not in one of [from], or when the
    // queue's rules do not allow the change: for example, the user cancelled the row while the job worked on it.
    fun move(id: Long, from: Collection<String>, to: String, set: Changes.() -> Unit = {}): Boolean {
        val db = writableDatabase
        db.beginTransaction()
        try {
            val r = one(db, "id=?", arrayOf(id.toString())) ?: return false
            if (r.state !in from || (r.state != to && !St.allowed(r.state, to))) return false
            val c = Changes().apply(set)
            c.v.put("state", to)
            c.v.put("updated_ms", now())
            db.update("transfer", c.v, "id=?", arrayOf(id.toString()))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        changed(id)
        return true
    }

    // A change of other columns while the row stays in [state] (for example the byte count of the upload). False:
    // the row left that state.
    fun update(id: Long, state: String, set: Changes.() -> Unit): Boolean {
        val c = Changes().apply(set)
        c.v.put("updated_ms", now())
        val n = writableDatabase.update("transfer", c.v, "id=? AND state=?", arrayOf(id.toString(), state))
        if (n > 0) changed(id)
        return n > 0
    }

    // A new target for the row, in any state: the uploader reads it when it creates the upload.
    fun setTarget(id: Long, t: Target): Boolean {
        val v = ContentValues()
        v.put("target_json", targetJson(t))
        v.put("updated_ms", now())
        val n = writableDatabase.update("transfer", v, "id=?", arrayOf(id.toString()))
        if (n > 0) changed(id)
        return n > 0
    }

    // What the server said about the row's job, in any state. Unchanged information is not written.
    fun setServerInfo(id: Long, info: ServerInfo): Boolean {
        if (get(id)?.serverInfo == info) return false
        val v = ContentValues()
        v.put("server_json", serverJson(info))
        val n = writableDatabase.update("transfer", v, "id=?", arrayOf(id.toString()))
        if (n > 0) changed(id)
        return n > 0
    }

    // Removes a row from the list. Only a row in a final state can go.
    fun remove(id: Long): Boolean {
        val n = writableDatabase.delete(
            "transfer",
            "id=? AND state IN (${St.FINAL.joinToString(",") { "?" }})",
            arrayOf(id.toString()) + St.FINAL.toTypedArray(),
        )
        if (n > 0) onChange?.invoke(id, null)
        return n > 0
    }

    // Rows in 'done' leave the list 30 days after the last change.
    fun removeOldDone(maxAgeMs: Long = 30L * 86_400_000): Int =
        writableDatabase.delete("transfer", "state=? AND updated_ms<?", arrayOf(St.DONE, (now() - maxAgeMs).toString()))

    private fun changed(id: Long) {
        val cb = onChange ?: return
        cb(id, get(id))
    }

    private fun one(db: SQLiteDatabase, where: String, args: Array<String>): Row? = list(db, where, args, "1").firstOrNull()

    private fun list(db: SQLiteDatabase, where: String?, args: Array<String>?, limit: String? = null): List<Row> =
        db.query("transfer", null, where, args, null, null, "id", limit).use { c ->
            generateSequence { if (c.moveToNext()) row(c) else null }.toList()
        }

    // The columns that a state change can set.
    class Changes {
        internal val v = ContentValues()
        fun localPath(p: String?) = v.put("local_path", p)
        fun copiedBytes(n: Long) = v.put("copied_bytes", n)
        fun sha256(s: String?) = v.put("sha256", s)
        fun uploadId(s: String?) = v.put("upload_id", s)
        fun uploadedBytes(n: Long) = v.put("uploaded_bytes", n)
        fun job(id: String?, state: String?, text: String?) {
            v.put("job_id", id)
            v.put("job_state", state)
            v.put("job_text", text)
        }
        fun jobState(state: String?, text: String?) {
            v.put("job_state", state)
            v.put("job_text", text)
        }
        fun error(code: String?, text: String?) {
            v.put("error_code", code)
            v.put("error_text", text)
        }
        fun retries(n: Int) = v.put("retries", n)
        fun serverInfo(i: ServerInfo) = v.put("server_json", serverJson(i))
        fun nextTryMs(t: Long) = v.put("next_try_ms", t)
    }

    companion object {
        @Volatile
        private var instance: TransferDb? = null

        fun get(context: Context): TransferDb =
            instance ?: synchronized(this) { instance ?: TransferDb(context.applicationContext).also { instance = it } }

        private fun values(r: Row) = ContentValues().apply {
            put("batch", r.batch)
            put("source", r.source)
            put("camera_serial", r.cameraSerial)
            put("camera_model", r.cameraModel)
            put("camera_path", r.cameraPath)
            put("name", r.name)
            put("size", r.size)
            put("modified_ms", r.modifiedMs)
            put("local_path", r.localPath)
            put("copied_bytes", r.copiedBytes)
            put("sha256", r.sha256)
            put("server", r.server)
            put("user", r.user)
            put("target_json", targetJson(r.target))
            put("upload_id", r.uploadId)
            put("uploaded_bytes", r.uploadedBytes)
            put("job_id", r.jobId)
            put("job_state", r.jobState)
            put("job_text", r.jobText)
            put("state", r.state)
            put("error_code", r.errorCode)
            put("error_text", r.errorText)
            put("retries", r.retries)
            put("next_try_ms", r.nextTryMs)
            put("keep_copy", if (r.keepCopy) 1 else 0)
            put("created_ms", r.createdMs)
            put("updated_ms", r.updatedMs)
            put("server_json", serverJson(r.serverInfo))
        }

        fun targetJson(t: Target): String = JSONObject().apply {
            put("map_id", t.mapId ?: JSONObject.NULL)
            put("new_map", t.newMap)
            put("group", t.group ?: JSONObject.NULL)
            put("folder", t.folder)
            put("new_name", t.newName)
            put("replace", t.replace)
            put("allow_shared", t.allowShared)
            put("location_note", t.locationNote)
        }.toString()

        fun targetOf(json: String): Target {
            val j = JSONObject(json)
            fun text(k: String) = if (j.isNull(k)) null else j.optString(k)
            return Target(
                text("map_id"), j.optBoolean("new_map"), text("group"), j.optString("folder"), j.optString("new_name"),
                j.optBoolean("replace"), j.optBoolean("allow_shared"), j.optString("location_note"),
            )
        }

        fun serverJson(i: ServerInfo): String = JSONObject().apply {
            put("match_text", i.matchText ?: JSONObject.NULL)
            put("match_gps", i.matchGps ?: JSONObject.NULL)
            put("match_by", i.matchBy ?: JSONObject.NULL)
            put("map_id", i.mapId ?: JSONObject.NULL)
            put("map_name", i.mapName ?: JSONObject.NULL)
            put("location_note", i.locationNote ?: JSONObject.NULL)
            i.shared?.let {
                put("shared", JSONObject().put("map_id", it.mapId).put("name", it.name ?: JSONObject.NULL)
                    .put("owner", it.owner ?: JSONObject.NULL).put("distance_m", it.distanceM ?: JSONObject.NULL))
            }
        }.toString()

        fun serverOf(json: String?): ServerInfo {
            if (json.isNullOrEmpty()) return ServerInfo()
            val j = JSONObject(json)
            fun text(o: JSONObject, k: String) = if (o.isNull(k)) null else o.optString(k).ifEmpty { null }
            val sh = j.optJSONObject("shared")
            return ServerInfo(
                text(j, "match_text"), text(j, "match_gps"), text(j, "match_by"), text(j, "map_id"), text(j, "map_name"),
                text(j, "location_note"),
                sh?.let { SharedCandidate(it.getString("map_id"), text(it, "name"), text(it, "owner"), if (it.isNull("distance_m")) null else it.optLong("distance_m")) },
            )
        }

        private fun row(c: Cursor): Row {
            fun s(k: String): String? = c.getColumnIndexOrThrow(k).let { if (c.isNull(it)) null else c.getString(it) }
            fun l(k: String): Long = c.getLong(c.getColumnIndexOrThrow(k))
            return Row(
                id = l("id"), batch = s("batch")!!, source = s("source")!!, cameraSerial = s("camera_serial"),
                cameraModel = s("camera_model"), cameraPath = s("camera_path"), name = s("name")!!, size = l("size"),
                modifiedMs = l("modified_ms"), localPath = s("local_path"), copiedBytes = l("copied_bytes"),
                sha256 = s("sha256"), server = s("server")!!, user = s("user")!!, target = targetOf(s("target_json")!!),
                uploadId = s("upload_id"), uploadedBytes = l("uploaded_bytes"), jobId = s("job_id"),
                jobState = s("job_state"), jobText = s("job_text"), state = s("state")!!, errorCode = s("error_code"),
                errorText = s("error_text"), retries = l("retries").toInt(), nextTryMs = l("next_try_ms"),
                keepCopy = l("keep_copy") != 0L, createdMs = l("created_ms"), updatedMs = l("updated_ms"),
                serverInfo = serverOf(s("server_json")),
            )
        }
    }
}
