package org.outernet.placeframe.placeframe_mobile.transfer

import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TokenStoreTest {
    private class MapKv : KeyValue {
        val m = HashMap<String, String>()
        override fun get(key: String): String? = synchronized(m) { m[key] }
        override fun put(values: Map<String, String?>) = synchronized(m) {
            values.forEach { (k, v) -> if (v == null) m.remove(k) else m[k] = v }
        }
    }

    private var clock = 1_000_000L
    private val kv = MapKv()
    private val posts = AtomicInteger()
    private var reply: (Map<String, String>) -> HttpReply = { ok(posts.get()) }
    private val store = TokenStore(kv, { clock }) { url, form ->
        assertEquals("https://pf.test/token", url)
        posts.incrementAndGet()
        reply(form)
    }

    private fun ok(n: Int) = HttpReply(200, """{"access_token":"at$n","refresh_token":"rt$n","expires_in":300,"refresh_expires_in":1800}""")

    private fun signIn() = store.set("at0", clock + 300_000, "rt0", clock + 1_800_000, "https://pf.test/token", "placeframe-mobile", "ann")

    @Test
    fun `the access token is used until 30 s before its end, then one refresh`() {
        signIn()
        assertEquals("at0", store.token())
        clock += 269_000
        assertEquals("at0", store.token())
        assertEquals(0, posts.get())
        clock += 2_000
        var form: Map<String, String>? = null
        reply = { form = it; ok(1) }
        assertEquals("at1", store.token())
        assertEquals(mapOf("grant_type" to "refresh_token", "refresh_token" to "rt0", "client_id" to "placeframe-mobile", "scope" to "openid"), form)
        assertEquals("at1", store.token())
        assertEquals(1, posts.get())
        assertEquals(clock + 1_800_000, store.refreshExpiryMs)
    }

    @Test
    fun `two threads that need a new token share one refresh`() {
        signIn()
        clock += 400_000
        val inPost = CountDownLatch(1)
        val release = CountDownLatch(1)
        reply = {
            inPost.countDown()
            release.await()
            ok(1)
        }
        val got = arrayOfNulls<String>(2)
        val a = Thread { got[0] = store.token() }.apply { start() }
        inPost.await()
        val b = Thread { got[1] = store.refreshAfter401("at0") }.apply { start() }
        Thread.sleep(100)
        release.countDown()
        a.join()
        b.join()
        assertEquals(listOf("at1", "at1"), got.toList())
        assertEquals(1, posts.get())
    }

    @Test
    fun `a 401 from the server for the current token makes one refresh`() {
        signIn()
        assertEquals("at1", store.refreshAfter401("at0"))
        assertEquals("at1", store.refreshAfter401("at0")) // a second thread with the same old token: no new refresh
        assertEquals(1, posts.get())
    }

    @Test
    fun `a refused refresh token ends the session and clears it`() {
        signIn()
        clock += 400_000
        reply = { HttpReply(400, """{"error":"invalid_grant"}""") }
        try {
            store.token()
            fail()
        } catch (e: SignInNeeded) {
        }
        assertFalse(store.signedIn)
        try {
            store.token()
            fail()
        } catch (e: SignInNeeded) {
        }
        assertEquals(1, posts.get()) // no request without a refresh token
        assertEquals("ann", store.user) // the queue still knows whose rows wait
    }

    @Test
    fun `a refresh token that is too old is an ended session, with no request`() {
        signIn()
        clock += 1_800_000
        try {
            store.token()
            fail()
        } catch (e: SignInNeeded) {
        }
        assertEquals(0, posts.get())
    }

    @Test
    fun `a server that does not answer keeps the session`() {
        signIn()
        clock += 400_000
        reply = { throw IOException("no route") }
        try {
            store.token()
            fail()
        } catch (e: IOException) {
        }
        reply = { HttpReply(503, "") }
        try {
            store.token()
            fail()
        } catch (e: IOException) {
        }
        assertTrue(store.signedIn)
        reply = { ok(1) }
        assertEquals("at1", store.token())
    }

    @Test
    fun `the refresh token of the older app version is taken one time, and sign-out gives the token back`() {
        store.configure("https://pf.test/token", "placeframe-mobile", "ann")
        assertTrue(store.importLegacy("old-rt", clock + 1_000_000))
        assertFalse(store.importLegacy("other", clock + 1_000_000))
        assertTrue(store.signedIn)
        var form: Map<String, String>? = null
        reply = { form = it; ok(1) }
        assertEquals("at1", store.token())
        assertEquals("old-rt", form!!["refresh_token"])
        assertEquals("rt1", store.clear())
        assertFalse(store.signedIn)
        assertNull(store.clear())
    }

    @Test
    fun `a new store on the same storage is signed in (app restart, phone restart)`() {
        signIn()
        val again = TokenStore(kv, { clock }) { _, _ -> posts.incrementAndGet(); ok(1) }
        assertTrue(again.signedIn)
        assertEquals("at1", again.token())
        assertEquals(1, posts.get())
    }
}
