package org.outernet.placeframe.placeframe_mobile.transfer

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RulesTest {
    @Test
    fun `the queue's state changes`() {
        val path = listOf(St.SELECTED, St.COPYING, St.COPIED, St.UPLOADING, St.UPLOADED, St.PROCESSING, St.DONE)
        path.zipWithNext().forEach { (a, b) -> assertTrue("$a -> $b", St.allowed(a, b)) }
        assertTrue(St.allowed(St.COPYING, St.COPY_WAITING))
        assertTrue(St.allowed(St.COPY_WAITING, St.COPYING))
        assertTrue(St.allowed(St.UPLOADING, St.UPLOAD_WAITING))
        assertTrue(St.allowed(St.UPLOAD_WAITING, St.UPLOADING))
        assertTrue(St.allowed(St.PROCESSING, St.JOB_FAILED))
        assertTrue(St.allowed(St.FAILED, St.COPIED)) // Retry
        // The user can pause and cancel until the server has the file.
        for (s in listOf(St.SELECTED, St.COPYING, St.COPY_WAITING, St.COPIED, St.UPLOADING, St.UPLOAD_WAITING)) {
            assertTrue(St.allowed(s, St.PAUSED))
            assertTrue(St.allowed(s, St.CANCELLED))
        }
        for (s in listOf(St.UPLOADED, St.PROCESSING, St.DONE)) {
            assertFalse(St.allowed(s, St.PAUSED))
            assertFalse(St.allowed(s, St.CANCELLED))
        }
        // No way out of a final state, and no jump over the upload.
        for (s in listOf(St.DONE, St.JOB_FAILED, St.CANCELLED)) for (t in St.ACTIVE) assertFalse(St.allowed(s, t))
        assertFalse(St.allowed(St.COPIED, St.PROCESSING))
        assertFalse(St.allowed(St.SELECTED, St.UPLOADING))
        assertFalse(St.allowed("no such state", St.COPIED))
    }

    @Test
    fun `the network rule, Wi-Fi only by default`() {
        assertEquals(NetworkNeed(internet = true, validated = true, unmetered = true), NetworkRule.need(allowMetered = false))
        assertEquals(NetworkNeed(internet = true, validated = true, unmetered = false), NetworkRule.need(allowMetered = true))
        val wifi = NetworkHas(internet = true, validated = true, unmetered = true)
        val mobile = NetworkHas(internet = true, validated = true, unmetered = false)
        val hotelWifi = NetworkHas(internet = true, validated = false, unmetered = true) // a sign-in page, no internet yet
        val camera = NetworkHas(internet = false, validated = false, unmetered = true) // the camera's own Wi-Fi
        assertTrue(NetworkRule.allows(wifi, allowMetered = false))
        assertFalse(NetworkRule.allows(mobile, allowMetered = false))
        assertTrue(NetworkRule.allows(mobile, allowMetered = true))
        assertTrue(NetworkRule.allows(wifi, allowMetered = true))
        for (allow in listOf(false, true)) {
            assertFalse(NetworkRule.allows(hotelWifi, allow))
            assertFalse(NetworkRule.allows(camera, allow))
            assertFalse(NetworkRule.allows(null, allow))
        }
    }

    @Test
    fun `the backoff, 5 s to 5 minutes plus 0 to 20 percent`() {
        assertEquals(listOf(5_000L, 10_000L, 20_000L, 40_000L, 80_000L, 160_000L, 300_000L, 300_000L), (1..8).map { backoffMs(it, 0.0) })
        assertEquals(6_000L, backoffMs(1, 1.0))
        assertEquals(360_000L, backoffMs(50, 1.0))
        assertEquals(5_000L, backoffMs(0, 0.0))
    }
}
