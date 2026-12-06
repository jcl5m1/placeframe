package org.outernet.placeframe.placeframe_mobile.transfer

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class InsvFileTest {
    @Test
    fun `the length is read from the header with a few small reads`() {
        val f = BytesRead(TestInsv.bytes(300_000, seconds = 754.5))
        assertEquals(754.5, Mp4Header.durationS(f)!!, 0.001)
        assertTrue("reads: ${f.reads}", f.reads <= 6)
        assertTrue("bytes: ${f.readBytes}", f.readBytes <= 200)
    }

    @Test
    fun `a video box with a 64-bit size and a version 1 header are read`() {
        assertEquals(12.0, Mp4Header.durationS(BytesRead(TestInsv.bytes(50_000, seconds = 12.0, wide = true)))!!, 0.001)
        assertEquals(3600.25, Mp4Header.durationS(BytesRead(TestInsv.bytes(50_000, seconds = 3600.25, version = 1)))!!, 0.001)
    }

    @Test
    fun `a file that is not an MP4 file has no length`() {
        assertNull(Mp4Header.durationS(BytesRead(ByteArray(5000) { 0x55 })))
        assertNull(Mp4Header.durationS(BytesRead(ByteArray(4))))
        assertNull(Mp4Header.durationS(BytesRead(MockCamera.insv(5000))))
        // A file that was cut in the middle of the video data: the header at the end is missing.
        assertNull(Mp4Header.durationS(BytesRead(TestInsv.bytes(50_000).copyOf(20_000))))
    }

    @Test
    fun `the camera model is read from the data block at the end`() {
        val f = BytesRead(TestInsv.bytes(300_000, model = "Insta360 X3"))
        assertEquals("X3", InsvTrailer.model(f))
        assertTrue("reads: ${f.reads}", f.reads <= 5)
        assertTrue("bytes: ${f.readBytes}", f.readBytes <= 1000)
    }

    @Test
    fun `the camera model of a padded data block is found through its index`() {
        val f = BytesRead(TestInsv.bytes(300_000, model = "Insta360 X5", padded = true))
        assertEquals("X5", InsvTrailer.model(f))
        assertTrue("reads: ${f.reads}", f.reads <= 6)
    }

    @Test
    fun `a file with no info record has no model`() {
        assertNull(InsvTrailer.model(BytesRead(TestInsv.bytes(50_000, model = null))))
        assertNull(InsvTrailer.model(BytesRead(MockCamera.insv(5000))))
        assertNull(InsvTrailer.model(BytesRead(ByteArray(5000))))
        assertNull(InsvTrailer.model(BytesRead(ByteArray(10))))
    }

    @Test
    fun `a test recording passes the copy check`() {
        val bytes = TestInsv.bytes(50_000)
        val file = java.io.File.createTempFile("rec", ".insv").apply { writeBytes(bytes); deleteOnExit() }
        assertNull(Copier.check(file, bytes.size.toLong()))
    }
}
