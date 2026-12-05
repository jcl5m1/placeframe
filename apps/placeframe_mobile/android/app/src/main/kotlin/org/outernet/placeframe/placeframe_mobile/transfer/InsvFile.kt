package org.outernet.placeframe.placeframe_mobile.transfer

import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.FileChannel

// Bytes of a file at a position. The readers below ask for a few small pieces only: they never read a full file.
interface RandomRead {
    val size: Long

    // Reads exactly [length] bytes at [position], or throws IOException.
    @Throws(IOException::class)
    fun read(position: Long, length: Int): ByteArray
}

class ChannelRead(private val channel: FileChannel) : RandomRead {
    override val size: Long get() = channel.size()

    override fun read(position: Long, length: Int): ByteArray {
        val buf = ByteBuffer.allocate(length)
        var at = position
        while (buf.hasRemaining()) {
            val n = channel.read(buf, at)
            if (n < 0) throw IOException("end of file")
            at += n
        }
        return buf.array()
    }
}

class BytesRead(private val bytes: ByteArray) : RandomRead {
    var reads = 0 // for the tests: how many pieces were read
    var readBytes = 0L
    override val size: Long get() = bytes.size.toLong()

    override fun read(position: Long, length: Int): ByteArray {
        if (position < 0 || position + length > bytes.size) throw IOException("end of file")
        reads++
        readBytes += length
        return bytes.copyOfRange(position.toInt(), position.toInt() + length)
    }
}

// The length of an MP4 recording (an .insv file is an MP4 file with an Insta360 data block at its end), read from
// the file's header with a few small reads: the top-level boxes are stepped over by their sizes until "moov", and in
// "moov" the box "mvhd" has the time scale and the duration. A camera writes "moov" after the video data ("mdat"),
// so the reader needs random access.
object Mp4Header {
    private const val MAX_BOXES = 64

    private class Box(val type: String, val start: Long, val header: Int, val size: Long)

    private fun box(f: RandomRead, at: Long, end: Long): Box? {
        if (at + 8 > end) return null
        val head = ByteBuffer.wrap(f.read(at, if (at + 16 <= end) 16 else 8))
        val size32 = head.int.toLong() and 0xffffffffL
        val type = String(head.array(), 4, 4, Charsets.ISO_8859_1)
        val (header, size) = when (size32) {
            0L -> 8 to end - at // the box goes to the end of the file
            1L -> if (head.capacity() < 16) return null else 16 to head.getLong(8)
            else -> 8 to size32
        }
        if (size < header || at + size > end) return null
        return Box(type, at, header, size)
    }

    private fun find(f: RandomRead, type: String, from: Long, end: Long): Box? {
        var at = from
        repeat(MAX_BOXES) {
            val b = box(f, at, end) ?: return null
            if (b.type == type) return b
            at += b.size
        }
        return null
    }

    // The duration in seconds, or null when the file has no readable header.
    fun durationS(f: RandomRead): Double? = try {
        val size = f.size
        val moov = find(f, "moov", 0, size)
        val mvhd = moov?.let { find(f, "mvhd", it.start + it.header, it.start + it.size) }
        if (mvhd == null || mvhd.size - mvhd.header < 20) {
            null
        } else {
            val b = ByteBuffer.wrap(f.read(mvhd.start + mvhd.header, minOf(32L, mvhd.size - mvhd.header).toInt()))
            val version = b.get(0).toInt()
            val (scale, units) = if (version == 1 && b.capacity() >= 32) {
                (b.getInt(20).toLong() and 0xffffffffL) to b.getLong(24)
            } else {
                (b.getInt(12).toLong() and 0xffffffffL) to (b.getInt(16).toLong() and 0xffffffffL)
            }
            if (scale <= 0 || units < 0) null else units.toDouble() / scale
        }
    } catch (e: IOException) {
        null
    } catch (e: RuntimeException) {
        null
    }
}

// The Insta360 data block at the end of an .insv file (the same format as insv_trailer.py on the server): the last
// 72 bytes are [32 pad][u32 size][u32 version][32 magic]. Records go back from there, each
// [data][u8 format][u8 id][u32 size]. Record 1 is the info record (protobuf): field 2 is the camera model
// ("Insta360 X5"). On the X5 the records are padded, so the walk stops early; there record 0 is an index of 10-byte
// slots [u8 id][u8 format][u32 size][u32 offset from the start of the block].
object InsvTrailer {
    private const val INFO = 1
    private const val MAX_INFO = 256 * 1024 // an info record is a few kilobytes; a larger one is not read
    private const val MAX_STEPS = 32

    // The camera model without "Insta360 " ("X5"), or null when the file has no info record that is cheap to read.
    fun model(f: RandomRead): String? = try {
        info(f)?.let { field(it, 2) }?.let { String(it, Charsets.UTF_8).removePrefix("Insta360 ").trim() }?.takeIf { it.isNotEmpty() && it.length <= 40 }
    } catch (e: IOException) {
        null
    } catch (e: RuntimeException) {
        null
    }

    private fun le(b: ByteArray) = ByteBuffer.wrap(b).order(ByteOrder.LITTLE_ENDIAN)

    private fun info(f: RandomRead): ByteArray? {
        val end = f.size
        if (end < 72) return null
        val foot = f.read(end - 72, 72)
        if (String(foot, 40, 32, Charsets.US_ASCII) != Copier.TRAILER_MAGIC) return null
        val start = end - (le(foot).getInt(32).toLong() and 0xffffffffL)
        if (start < 0) return null
        var pos = end - 72
        var index: Pair<Long, Int>? = null
        repeat(MAX_STEPS) {
            if (pos - 6 < start) return@repeat
            val h = le(f.read(pos - 6, 6))
            val id = h.get(1).toInt() and 0xff
            val size = h.getInt(2).toLong() and 0xffffffffL
            if (size == 0L || size > pos - 6 - start) return@repeat
            val at = pos - 6 - size
            if (id == INFO) return if (size <= MAX_INFO) f.read(at, size.toInt()) else null
            if (id == 0 && index == null && size <= MAX_INFO) index = at to size.toInt()
            pos = at
        }
        val (at, size) = index ?: return null
        val slots = le(f.read(at, size))
        var k = 0
        while (k + 10 <= size) {
            val id = slots.get(k).toInt() and 0xff
            val len = slots.getInt(k + 2).toLong() and 0xffffffffL
            val off = slots.getInt(k + 6).toLong() and 0xffffffffL
            if (id == INFO && len in 1..MAX_INFO && start + off + len <= end) return f.read(start + off, len.toInt())
            k += 10
        }
        return null
    }

    // The first value of a length-delimited top-level field of a protobuf message.
    private fun field(b: ByteArray, number: Int): ByteArray? {
        var i = 0
        fun varint(): Long {
            var v = 0L
            var shift = 0
            while (true) {
                val c = b[i++].toInt() and 0xff
                v = v or ((c and 0x7f).toLong() shl shift)
                shift += 7
                if (c < 0x80 || shift > 63) return v
            }
        }
        while (i < b.size) {
            val key = varint()
            when ((key and 7).toInt()) {
                0 -> varint()
                1 -> i += 8
                5 -> i += 4
                2 -> {
                    val n = varint().toInt()
                    if (n < 0 || i + n > b.size) return null
                    if ((key shr 3).toInt() == number) return b.copyOfRange(i, i + n)
                    i += n
                }
                else -> return null
            }
        }
        return null
    }
}
