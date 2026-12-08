package org.outernet.placeframe.placeframe_mobile.transfer

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.RandomAccessFile
import java.security.MessageDigest

// The free storage of the phone, behind an interface so the rules have unit tests.
interface Space {
    // The bytes that the app can still write.
    fun free(): Long

    // Keeps [bytes] for [file] before the copy starts, so another app cannot take the space in the middle.
    fun reserve(file: File, bytes: Long) {}
}

object SpaceRule {
    const val RESERVE = 2L shl 30 // the phone keeps 2 GB free after all selected recordings are copied
    const val FLOOR = 1L shl 30 // below 1 GB free, the copy stops: "The phone's storage is full"

    // How many of the recordings fit, in the given order (oldest first): each one that fits with all the ones
    // before it, and leaves the reserve free.
    fun fit(sizes: List<Long>, free: Long, reserve: Long = RESERVE): Int {
        var sum = 0L
        return sizes.takeWhile { s ->
            sum += s
            sum + reserve <= free
        }.size
    }

    // The bytes that are missing for all recordings.
    fun missing(sizes: List<Long>, free: Long, reserve: Long = RESERVE): Long = maxOf(0L, sizes.sum() + reserve - free)
}

// Why a copy run ended.
object CopyEndReason {
    const val DONE = "done" // each row was copied, cancelled, paused or failed
    const val CAMERA_GONE = "camera_gone" // the camera does not answer: the rows wait
    const val STORAGE_FULL = "storage_full"
    const val STOPPED = "stopped" // the service was stopped
}

data class CopyEnd(val reason: String, val copied: Int, val waiting: Int, val failed: Int, val total: Int)

// Phase A of an import: copies the queue's rows of one camera from the camera to the phone, one file at a time,
// oldest row first. This class has no Android code. The queue state is in TransferDb and the bytes are in the
// .part file, so the copy continues correctly after a broken connection and after a process kill.
//
// One row: selected | copy_waiting -> copying -> copied. The file is <dir>/<id>_<name>.part during the copy and
// <dir>/<id>_<name> (it ends with .insv) when it is complete and checked. A complete copy has the size of the
// camera's list, "ftyp" at bytes 4 to 8 and the Insta360 trailer magic at its end. The SHA-256 of the file is
// computed during the copy and kept in the row for the upload.
//
// A broken stream: the copy opens the file again from the byte count on the phone. The source says if it continued
// (Opened.offset) or started again. After [maxTries] tries with no new byte the camera is gone: this row and all
// rows after it go to copy_waiting, and the next run continues them.
//
// The log (#533, the tag PFTransfer as a warning, so that it is in a phone's log without a debugger): one line for
// each file at its end with the bytes, the time and the speed of this run, and one line for each I/O error of the
// camera's stream (a cable that drops, a card reader that fails).
class Copier(
    private val db: TransferDb,
    private val dir: File,
    private val space: Space,
    private val stopped: () -> Boolean = { false },
    private val sleep: (Long) -> Unit = { Thread.sleep(it) },
    private val onCopied: (Row) -> Unit = {},
    private val maxTries: Int = 3,
    private val retryMs: Long = 2_000,
    private val progressBytes: Long = 4L shl 20,
    private val log: (String) -> Unit = {},
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private class Complete : Exception()

    private enum class RowEnd { COPIED, SKIPPED, FAILED, GONE, FULL, STOPPED }

    // The numbers of one file in this run, for the log.
    private class Stats(val startMs: Long) {
        var startBytes = -1L
        var bytes = 0L
        var ioErrors = 0
        var restarts = 0
    }

    // The rows of this camera that the copy still has to do, oldest first.
    fun pending(sourceId: String, serial: String): List<Row> =
        db.inStates(COPY_STATES).filter { it.source == sourceId && (it.cameraSerial ?: "") == serial }

    fun run(source: CameraSource, serial: String): CopyEnd {
        val rows = pending(source.id, serial)
        var copied = 0
        var failed = 0
        for ((i, row) in rows.withIndex()) {
            val end = if (stopped()) RowEnd.STOPPED else logged(source, row)
            when (end) {
                RowEnd.COPIED -> copied++
                RowEnd.FAILED -> failed++
                RowEnd.SKIPPED -> {}
                RowEnd.GONE, RowEnd.FULL, RowEnd.STOPPED -> {
                    val (code, text) = when (end) {
                        RowEnd.FULL -> Err.NO_SPACE to STORAGE_FULL_TEXT
                        RowEnd.GONE -> Err.CAMERA_GONE to CAMERA_GONE_TEXT
                        else -> null to null
                    }
                    val waiting = rows.drop(i).count { r -> db.move(r.id, COPY_STATES, St.COPY_WAITING) { error(code, text) } }
                    val reason = when (end) {
                        RowEnd.FULL -> CopyEndReason.STORAGE_FULL
                        RowEnd.GONE -> CopyEndReason.CAMERA_GONE
                        else -> CopyEndReason.STOPPED
                    }
                    return CopyEnd(reason, copied, waiting, failed, rows.size)
                }
            }
        }
        return CopyEnd(CopyEndReason.DONE, copied, 0, failed, rows.size)
    }

    private fun logged(source: CameraSource, row: Row): RowEnd {
        val st = Stats(clock())
        val end = copyRow(source, row, st)
        if (end != RowEnd.SKIPPED || st.startBytes >= 0) log(speedLine(row.name, source.id, st.bytes - maxOf(0L, st.startBytes), clock() - st.startMs, st.ioErrors, st.restarts, end.name.lowercase()))
        return end
    }

    private fun copyRow(source: CameraSource, row: Row, st: Stats): RowEnd {
        val done = File(dir, "${row.id}_${row.name}")
        val part = File(dir, "${row.id}_${row.name}.part")
        // The user cancelled or paused the row before its turn: move() refuses.
        if (!db.move(row.id, COPY_STATES, St.COPYING) { localPath(part.path); error(null, null) }) return RowEnd.SKIPPED
        val path = row.cameraPath ?: return fail(row.id, "The recording has no address on the camera.")
        var tries = 0 // tries in a row with no new byte
        var lost = 0 // times the camera started the file again from byte 0
        var badFiles = 0
        var digest = MessageDigest.getInstance("SHA-256")
        var hashed = 0L // the bytes of the .part file that are in [digest]
        while (true) {
            if (stopped()) return RowEnd.STOPPED
            var have = if (part.exists()) part.length() else 0L
            if (have > row.size) {
                part.delete()
                have = 0
            }
            if (space.free() < maxOf(SpaceRule.FLOOR, row.size - have)) return RowEnd.FULL
            var count = have
            if (st.startBytes < 0) st.startBytes = have
            var left = false
            try {
                // A complete .part file (the process stopped before the check): only the check is left.
                if (have == row.size) {
                    if (hashed != have) {
                        digest = MessageDigest.getInstance("SHA-256")
                        hashInto(digest, part)
                        hashed = have
                    }
                    throw Complete()
                }
                val opened = source.open(path, have)
                opened.stream.use { input ->
                    if (opened.offset != have) {
                        // The source cannot continue: the file starts again.
                        if (opened.offset != 0L) throw IOException("the camera sent a wrong offset")
                        if (have > 0) {
                            lost++
                            st.restarts++
                        }
                        RandomAccessFile(part, "rw").use { it.setLength(0) }
                        have = 0
                        count = 0
                    }
                    if (hashed != have) {
                        digest = MessageDigest.getInstance("SHA-256")
                        if (have > 0) hashInto(digest, part)
                        hashed = have
                    }
                    if (have == 0L) space.reserve(part, row.size)
                    FileOutputStream(part, true).use { out ->
                        val buf = ByteArray(256 * 1024)
                        var reported = count
                        while (count < row.size) {
                            val n = input.read(buf, 0, minOf(buf.size.toLong(), row.size - count).toInt())
                            if (n < 0) break
                            out.write(buf, 0, n)
                            digest.update(buf, 0, n)
                            count += n
                            st.bytes += n
                            hashed = count
                            if (count - reported >= progressBytes || count == row.size) {
                                reported = count
                                if (!db.update(row.id, St.COPYING) { copiedBytes(count) }) {
                                    left = true
                                    break
                                }
                                if (stopped()) break
                            }
                        }
                        out.fd.sync()
                    }
                }
            } catch (e: Complete) {
            } catch (e: CameraException) {
                if (e.code != CameraErr.GONE) return fail(row.id, e.message ?: "The camera refused the recording.")
            } catch (e: IOException) {
                // The stream broke: the next try continues from the bytes on the phone.
                st.ioErrors++
                log("copy ${row.name} (${source.id}): I/O error at ${gb(count)}, try ${tries + 1}: ${e.message ?: e.javaClass.simpleName}")
            }
            if (left) {
                // Cancelled or paused by the user. A cancel deletes the part; a pause keeps it for the resume.
                if (db.get(row.id)?.state == St.CANCELLED) part.delete()
                return RowEnd.SKIPPED
            }
            if (count < row.size) {
                if (stopped()) return RowEnd.STOPPED
                db.update(row.id, St.COPYING) { copiedBytes(count) }
                tries = if (count > have) 0 else tries + 1
                if (tries >= maxTries || lost > MAX_LOST) return RowEnd.GONE
                sleep(retryMs * maxOf(1, tries))
                continue
            }
            val problem = check(part, row.size)
            if (problem != null) {
                part.delete()
                hashed = -1
                if (++badFiles > 1) return fail(row.id, problem)
                continue
            }
            if (!part.renameTo(done)) return fail(row.id, "The copy could not be saved on the phone.")
            val sha = Uploader.hex(digest.digest())
            if (!db.move(row.id, listOf(St.COPYING), St.COPIED) { localPath(done.path); copiedBytes(row.size); sha256(sha); error(null, null) }) {
                if (db.get(row.id)?.state == St.CANCELLED) done.delete() else done.renameTo(part)
                return RowEnd.SKIPPED
            }
            db.get(row.id)?.let(onCopied)
            return RowEnd.COPIED
        }
    }

    private fun fail(id: Long, text: String): RowEnd {
        db.get(id)?.localPath?.let { File(it).delete() }
        db.move(id, COPY_STATES, St.FAILED) { error(Err.BAD_COPY, text); localPath(null); copiedBytes(0) }
        return RowEnd.FAILED
    }

    private fun hashInto(digest: MessageDigest, file: File) {
        file.inputStream().use { input ->
            val buf = ByteArray(1 shl 20)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                digest.update(buf, 0, n)
            }
        }
    }

    companion object {
        val COPY_STATES = listOf(St.SELECTED, St.COPY_WAITING, St.COPYING)
        const val MAX_LOST = 3
        const val TRAILER_MAGIC = "8db42d694ccc418790edff439fe026bf"
        const val CAMERA_GONE_TEXT = "The camera is not connected."
        const val STORAGE_FULL_TEXT = "The phone's storage is full."

        // "copy VID_1.insv (saf): 5.8 GB in 412 s, 14.1 MB/s, 1 I/O error, 0 restarts, copied"
        fun speedLine(name: String, source: String, bytes: Long, ms: Long, ioErrors: Int, restarts: Int, end: String): String {
            val mbs = if (ms <= 0) 0.0 else bytes / 1e6 / (ms / 1000.0)
            return "copy $name ($source): ${gb(bytes)} in ${"%.0f".format(ms / 1000.0)} s, ${"%.1f".format(mbs)} MB/s, " +
                "$ioErrors I/O error${if (ioErrors == 1) "" else "s"}, $restarts restart${if (restarts == 1) "" else "s"}, $end"
        }

        fun gb(bytes: Long): String = if (bytes >= 1_000_000_000L) "%.1f GB".format(bytes / 1e9) else "%.1f MB".format(bytes / 1e6)

        // Null when [file] is a complete Insta360 recording of [size] bytes, else what is wrong.
        fun check(file: File, size: Long): String? {
            if (file.length() != size) return "The copy has ${file.length()} bytes, the camera said $size."
            if (size < 8 + TRAILER_MAGIC.length) return "The file is too small for an Insta360 recording."
            RandomAccessFile(file, "r").use { f ->
                val head = ByteArray(8)
                f.readFully(head)
                if (String(head, 4, 4, Charsets.US_ASCII) != "ftyp") return "The file is not a video recording."
                val tail = ByteArray(TRAILER_MAGIC.length)
                f.seek(size - tail.size)
                f.readFully(tail)
                if (String(tail, Charsets.US_ASCII) != TRAILER_MAGIC) return "The end of the recording is missing (no Insta360 data block)."
            }
            return null
        }
    }
}
