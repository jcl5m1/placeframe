package org.outernet.placeframe.placeframe_mobile.transfer

import java.io.IOException
import java.io.InputStream

// A camera (or a card, or a folder) that has recordings: the one interface between the import and the place where
// the recordings come from (work item #514, design: placeframe-insta360 docs/insta360_app_import.md, section 5).
// The screens, the copy (Copier) and the tests use only this interface. Implementations:
//   FakeCameraSource   OSC over HTTP: the fake camera of the tests (tool/fake_insta360/osc_mock.py)
//   SafCameraSource    a USB drive or a folder through Android's folder picker
//   Insta360Source     the Insta360 SDK over Wi-Fi (work item #516)
//
// Rules for an implementation:
//   - All calls block. The caller is a worker thread, never the main thread.
//   - One call at a time: the caller never reads two files at the same time (the camera fails on parallel reads).
//   - A problem is a CameraException with one of the codes of CameraErr. "The camera is gone" (off, asleep, out of
//     range, cable out) is always CameraErr.GONE, or an IOException from the stream of open().
//   - Read only. This interface has no delete: the app never deletes on the camera.
interface CameraSource {
    // The name of the source in the queue (Row.source) and on the channel: "fake", "saf", "insta360".
    val id: String

    // Finds the camera and connects. [listener] gets each step, so the app can say it. Before the source opens an
    // Android system dialog, it calls listener.beforeDialog and waits until that call returns: the app then said
    // what comes and which button to choose.
    @Throws(CameraException::class)
    fun connect(listener: Listener): CameraInfo

    // The camera's data now (the battery can change). Throws CameraErr.GONE when the camera does not answer.
    @Throws(CameraException::class)
    fun info(): CameraInfo

    // All recordings on the camera. The order is not important: the caller sorts.
    @Throws(CameraException::class)
    fun list(): List<Recording>

    // The bytes of one recording from [offset]. Opened.offset says where the stream really starts: [offset] when
    // the source can continue a broken copy, 0 when it can only start again. The caller closes the stream.
    @Throws(CameraException::class, IOException::class)
    fun open(path: String, offset: Long): Opened

    // A small JPEG picture of the recording, or null when the source has none or when it is not cheap to get.
    fun thumbnail(path: String): ByteArray?

    // True when thumbnail() can give a picture. A source that must read the camera for a picture answers without
    // a read, so the list does not wait for the pictures.
    fun hasThumbnail(path: String): Boolean = thumbnail(path) != null

    // Ends the connection and gives the phone's network back. Safe to call two times.
    fun disconnect()

    interface Listener {
        // A step of connect(): one of CameraStep. [detail] is for example the camera's name.
        fun step(step: String, detail: String? = null)

        // Called before an Android system dialog opens: one of CameraDialog. Returns when the app said its line.
        fun beforeDialog(kind: String)
    }
}

object CameraStep {
    const val SEARCHING = "searching" // looks for the camera
    const val FOUND = "found" // detail: the camera's name
    const val CONNECTING = "connecting"
}

// The Android system dialogs that a source can open. The app has one spoken line for each (lib/import_speech.dart).
object CameraDialog {
    const val BLUETOOTH = "bluetooth_permission" // "Allow Placeframe to find nearby devices?": Allow
    const val WIFI_JOIN = "wifi_join" // "Connect to device?": Connect
    const val FOLDER = "folder_picker" // the folder picker: Use this folder, then Allow
    const val FOLDER_NO_DRIVE = "folder_picker_no_drive" // the folder picker, and the phone sees no camera drive
}

object CameraErr {
    const val NOT_FOUND = "camera_not_found" // no camera answered
    const val GONE = "camera_gone" // the camera was connected and does not answer now
    const val REFUSED = "camera_refused" // the camera answered with an error
    const val PERMISSION = "camera_permission" // the user did not allow a system dialog
    const val NOT_IN_BUILD = "not_in_build" // this build does not have the source
    const val CONSENT = "sdk_consent" // the user did not agree to the Insta360 SDK (Insta360Consent)
}

class CameraException(val code: String, message: String) : Exception(message)

data class CameraInfo(
    val model: String, // "X5"
    val serial: String, // kept in the queue to find duplicates; never sent to the server
    val firmware: String? = null,
    val batteryPercent: Int? = null, // null: the source does not know
)

// One recording on the camera.
data class Recording(
    val path: String, // the source's own address of the file: only open() and thumbnail() read it
    val name: String, // "VID_20261205_140500_00_001.insv"; name + size is the identity of a recording
    val size: Long,
    val modifiedMs: Long, // must be the same in each list() call: it is part of the server's upload fingerprint
    val durationS: Double? = null, // null: not known (the app then shows an estimate from the size)
    val supported: Boolean = true, // false: the app cannot import it (a recording of two files, _00_ and _10_)
    val note: String? = null, // why it is not supported
)

class Opened(val stream: InputStream, val offset: Long)

// Reads the recordings of a camera file list: only single .insv files. A recording that the camera wrote as a pair
// (_00_ and _10_) is one row that is not supported yet.
object RecordingRules {
    private val pair = Regex("^(VID_\\d{8}_\\d{6})_(00|10)_(\\d+)\\.insv$", RegexOption.IGNORE_CASE)
    private val stamp = Regex("^[A-Z]{3}_(\\d{4})(\\d{2})(\\d{2})_(\\d{2})(\\d{2})(\\d{2})_")

    fun recordings(files: List<Recording>): List<Recording> {
        val insv = files.filter { it.name.lowercase().endsWith(".insv") }
        val keys = insv.mapNotNull { f -> pair.find(f.name)?.let { (it.groupValues[1] + "_" + it.groupValues[3]) to it.groupValues[2] } }
        val pairs = keys.filter { it.second == "10" }.map { it.first }.toSet()
        return insv.mapNotNull { f ->
            val m = pair.find(f.name) ?: return@mapNotNull f
            val key = m.groupValues[1] + "_" + m.groupValues[3]
            when {
                key !in pairs -> f
                m.groupValues[2] == "10" -> null // the second file of a pair is not a row
                else -> f.copy(supported = false, note = "A recording of two files. Not supported yet.")
            }
        }
    }

    // The time in an Insta360 file name (VID_20261205_140500_...), as local time in milliseconds, or null.
    fun nameTimeMs(name: String, zone: java.util.TimeZone = java.util.TimeZone.getDefault()): Long? {
        val m = stamp.find(name) ?: return null
        val (y, mo, d, h, mi, s) = m.destructured
        return java.util.GregorianCalendar(zone).apply {
            clear()
            set(y.toInt(), mo.toInt() - 1, d.toInt(), h.toInt(), mi.toInt(), s.toInt())
        }.timeInMillis
    }
}
