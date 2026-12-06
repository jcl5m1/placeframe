package org.outernet.placeframe.placeframe_mobile.transfer

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

// The bytes of a small Insta360 recording as a camera writes it: "ftyp", the video data ("mdat"), "moov" with the
// length in "mvhd", and the Insta360 data block with the info record (the camera model) at the end.
object TestInsv {
    private fun be(n: Int) = ByteBuffer.allocate(4).putInt(n).array()
    private fun be(n: Long) = ByteBuffer.allocate(8).putLong(n).array()
    private fun le(n: Int) = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(n).array()

    fun box(type: String, body: ByteArray, wide: Boolean = false): ByteArray =
        if (wide) be(1) + type.toByteArray() + be(16L + body.size) + body else be(8 + body.size) + type.toByteArray() + body

    fun mvhd(seconds: Double, version: Int = 0): ByteArray {
        val units = (seconds * 1000).toLong()
        val times = if (version == 1) be(0L) + be(0L) + be(1000) + be(units) else be(0) + be(0) + be(1000) + be(units.toInt())
        return box("mvhd", byteArrayOf(version.toByte(), 0, 0, 0) + times + ByteArray(80))
    }

    // The info record: a protobuf message with field 1 (a serial number) and field 2 (the model).
    private fun info(model: String): ByteArray {
        val serial = "IAQEA0000TEST".toByteArray()
        val m = model.toByteArray()
        return byteArrayOf(0x0a, serial.size.toByte()) + serial + byteArrayOf(0x12, m.size.toByte()) + m + byteArrayOf(0x18, 0x05)
    }

    private fun record(id: Int, data: ByteArray) = data + byteArrayOf(1, id.toByte()) + le(data.size)

    // [padded]: as the X5 writes it. The records are padded with zeros, and record 0 is an index that tells where
    // the info record is.
    fun trailer(model: String?, padded: Boolean = false): ByteArray {
        val records = ByteArrayOutputStream()
        if (model != null && padded) {
            val data = info(model)
            records.write(data)
            records.write(ByteArray(300))
            records.write(record(0, byteArrayOf(1, 1) + le(data.size) + le(0)))
        } else if (model != null) {
            records.write(record(1, info(model)))
            records.write(record(3, ByteArray(500) { 7 }))
        }
        val body = records.toByteArray()
        return body + ByteArray(32) + le(body.size + 72) + le(3) + Copier.TRAILER_MAGIC.toByteArray()
    }

    fun bytes(size: Int, seconds: Double = 60.0, model: String? = "Insta360 X5", seed: Int = 1, padded: Boolean = false, wide: Boolean = false, version: Int = 0): ByteArray {
        val ftyp = box("ftyp", "isom".toByteArray() + be(0) + "mp41".toByteArray())
        val moov = box("moov", box("udta", ByteArray(12)) + mvhd(seconds, version))
        val tail = trailer(model, padded)
        val data = ByteArray(size - ftyp.size - moov.size - tail.size - if (wide) 16 else 8)
        java.util.Random(seed.toLong()).nextBytes(data)
        return ftyp + box("mdat", data, wide) + moov + tail
    }
}
