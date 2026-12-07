package org.outernet.placeframe.placeframe_mobile.transfer

// The recording queue of the app (work item #512, design: placeframe-insta360 docs/insta360_app_import.md,
// sections 5.2 and 7). This file has no Android code: the states, the allowed state changes and one queue row.

object St {
    const val SELECTED = "selected" // chosen on the camera, not copied yet (phase A, a later work item)
    const val COPYING = "copying"
    const val COPY_WAITING = "copy_waiting" // the camera is gone
    const val COPIED = "copied" // the full file is on the phone: ready for the upload
    const val UPLOADING = "uploading"
    const val UPLOAD_WAITING = "upload_waiting" // waits for the server, the network, a retry time or a sign-in
    const val UPLOADED = "uploaded" // the server has the full file; the copy is not cleaned up yet
    const val PROCESSING = "processing" // the server's job builds the map
    const val DONE = "done"
    const val JOB_FAILED = "job_failed"
    const val PAUSED = "paused"
    const val CANCELLED = "cancelled"
    const val FAILED = "failed" // permanent: the server refused the file, or the copy is gone

    // The states that the upload job works on.
    val UPLOADABLE = setOf(COPIED, UPLOADING, UPLOAD_WAITING)

    // The states in which the user can remove the row from the list.
    val FINAL = setOf(DONE, JOB_FAILED, CANCELLED, FAILED)

    // The states that still need the job, the network or the server.
    val ACTIVE = setOf(SELECTED, COPYING, COPY_WAITING, COPIED, UPLOADING, UPLOAD_WAITING, UPLOADED, PROCESSING, PAUSED)

    private val next: Map<String, Set<String>> = mapOf(
        SELECTED to setOf(COPYING, COPY_WAITING, PAUSED, CANCELLED),
        COPYING to setOf(COPIED, COPY_WAITING, PAUSED, CANCELLED, FAILED),
        COPY_WAITING to setOf(COPYING, PAUSED, CANCELLED),
        // copied -> uploaded: the server already has this recording (the check before the upload).
        COPIED to setOf(UPLOADING, UPLOAD_WAITING, UPLOADED, PAUSED, CANCELLED, FAILED),
        UPLOADING to setOf(UPLOADED, UPLOAD_WAITING, PAUSED, CANCELLED, FAILED),
        UPLOAD_WAITING to setOf(UPLOADING, COPIED, PAUSED, CANCELLED, FAILED),
        UPLOADED to setOf(PROCESSING),
        // processing -> copied: the server found the file corrupt or lost it, and the copy is still on the phone.
        PROCESSING to setOf(DONE, JOB_FAILED, COPIED),
        PAUSED to setOf(SELECTED, COPIED, CANCELLED),
        // failed -> selected: Retry of a recording whose copy from the camera failed.
        FAILED to setOf(COPIED, SELECTED, CANCELLED),
        DONE to emptySet(),
        JOB_FAILED to emptySet(),
        CANCELLED to emptySet(),
    )

    fun allowed(from: String, to: String): Boolean = next[from]?.contains(to) == true
}

// Error codes of a row (column error_code). The text for the user is in error_text.
object Err {
    const val SIGN_IN = "sign_in" // the session ended: the row waits until the user signs in again
    const val SERVER_BUSY = "server_busy" // 429 or 507: the server said to wait
    const val NETWORK = "network" // no answer, or a 5xx answer: backoff
    const val NO_NETWORK = "no_network" // the phone lost the network that the upload can use: a wait, not an error
    const val REFUSED = "refused" // 400, 413, 415 and other permanent answers
    const val FILE_GONE = "file_gone" // the copy on the phone is not there
    const val FILE_CHANGED = "file_changed" // the copy's size is not the size in the queue
    const val OTHER_DEVICE = "other_device" // another client uploads this recording now
    const val CORRUPT = "corrupt" // the server's hash of the file was different
    const val JOB = "job" // the server's job failed
    const val CAMERA_GONE = "camera_gone" // the copy from the camera waits: the camera does not answer
    const val NO_SPACE = "no_space" // the copy from the camera waits: the phone's storage is full
    const val BAD_COPY = "bad_copy" // the copy from the camera is not a complete recording
}

// Where the recording goes on the server (column target_json). These are the fields of POST /api/uploads.
data class Target(
    val mapId: String? = null, // an existing map, "gps" (the server picks the map by the recording's GPS), or null for a new map
    val newMap: Boolean = false,
    val group: String? = null, // all recordings of one new map have the same group id
    val folder: String = "",
    val newName: String = "",
    val replace: Boolean = false,
    val allowShared: Boolean = false, // the user agreed that the recording goes into another user's map
    val locationNote: String = "", // the user's text about the place, a hint for the server
) {
    companion object {
        const val GPS = "gps"
    }
}

// What GET /uploads said about the row's job (column server_json): how the server chose the map, and another
// user's map near the recording. Only the fields that the screens show.
data class ServerInfo(
    val matchText: String? = null,
    val matchGps: String? = null, // good, spotty, none
    val matchBy: String? = null, // gps, time, note, picked
    val mapId: String? = null,
    val mapName: String? = null,
    val locationNote: String? = null,
    val shared: SharedCandidate? = null,
)

data class SharedCandidate(val mapId: String, val name: String?, val owner: String?, val distanceM: Long?)

data class Row(
    val id: Long = 0,
    val batch: String = "",
    val source: String = "local", // local, saf, insta360, fake
    val cameraSerial: String? = null,
    val cameraModel: String? = null,
    val cameraPath: String? = null,
    val name: String, // name + size is the identity of a recording, as on the server
    val size: Long,
    val modifiedMs: Long, // never changes: it is part of the server's fingerprint of an unfinished upload
    val localPath: String? = null,
    val copiedBytes: Long = 0,
    val sha256: String? = null,
    val server: String, // the map updater URL at enqueue time; a row never goes to another server
    val user: String, // the user at enqueue time; a row never goes to another user
    val target: Target = Target(),
    val uploadId: String? = null,
    val uploadedBytes: Long = 0,
    val jobId: String? = null,
    val jobState: String? = null,
    val jobText: String? = null,
    val state: String = St.COPIED,
    val errorCode: String? = null,
    val errorText: String? = null,
    val retries: Int = 0,
    val nextTryMs: Long = 0,
    val keepCopy: Boolean = false,
    val createdMs: Long = 0,
    val updatedMs: Long = 0,
    val serverInfo: ServerInfo = ServerInfo(),
) {
    // The row for the Flutter side (platform channel placeframe/transfer).
    fun toMap(): Map<String, Any?> = mapOf(
        "id" to id, "batch" to batch, "source" to source, "camera_model" to cameraModel, "camera_path" to cameraPath,
        "name" to name, "size" to size, "modified_ms" to modifiedMs, "has_copy" to (localPath != null),
        "copied_bytes" to copiedBytes, "server" to server, "user" to user,
        "map_id" to target.mapId, "new_map" to target.newMap, "folder" to target.folder, "new_name" to target.newName,
        "replace" to target.replace, "upload_id" to uploadId, "uploaded_bytes" to uploadedBytes, "job_id" to jobId,
        "job_state" to jobState, "job_text" to jobText, "state" to state, "error_code" to errorCode,
        "error_text" to errorText, "retries" to retries, "next_try_ms" to nextTryMs, "keep_copy" to keepCopy,
        "created_ms" to createdMs, "updated_ms" to updatedMs, "allow_shared" to target.allowShared,
        "location_note" to (serverInfo.locationNote ?: target.locationNote.ifEmpty { null }),
        "match_text" to serverInfo.matchText, "match_gps" to serverInfo.matchGps, "match_by" to serverInfo.matchBy,
        "server_map_id" to serverInfo.mapId, "server_map_name" to serverInfo.mapName,
        "shared_candidate" to serverInfo.shared?.let {
            mapOf("map_id" to it.mapId, "name" to it.name, "owner" to it.owner, "distance_m" to it.distanceM)
        },
    )
}

// The network that the upload job needs (design 7.1). Kept apart from Android classes, so the rule has a unit test.
data class NetworkNeed(val internet: Boolean, val validated: Boolean, val unmetered: Boolean)

// What a network offers.
data class NetworkHas(val internet: Boolean, val validated: Boolean, val unmetered: Boolean)

object NetworkRule {
    // Always a network with validated internet access that is not metered (Wi-Fi). The upload never uses mobile
    // data, and a metered Wi-Fi (a phone's hotspot) is mobile data too. There is no setting for it.
    val need = NetworkNeed(internet = true, validated = true, unmetered = true)

    // True when the upload can use this network. A missing network is never good.
    fun allows(has: NetworkHas?): Boolean {
        if (has == null) return false
        val n = need
        return (!n.internet || has.internet) && (!n.validated || has.validated) && (!n.unmetered || has.unmetered)
    }
}

// The wait before the next try after a network error or a 5xx answer: 5 s, 10 s, 20 s ... to 5 minutes, plus 0 to
// 20 % (design 7.2). [tries] is 1 for the first failure. [random] is in [0, 1).
fun backoffMs(tries: Int, random: Double): Long {
    val base = minOf(300_000L, 5_000L shl minOf(maxOf(tries, 1) - 1, 6))
    return base + (base * 0.2 * random).toLong()
}
