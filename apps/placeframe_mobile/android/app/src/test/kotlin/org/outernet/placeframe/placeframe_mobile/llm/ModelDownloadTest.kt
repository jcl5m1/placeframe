package org.outernet.placeframe.placeframe_mobile.llm

import androidx.work.NetworkType
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.security.MessageDigest
import kotlin.random.Random
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import okio.Buffer
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.outernet.placeframe.placeframe_mobile.transfer.TokenSource

// The model download against a fake Placeframe server that has the rules of GET /api/voice/models/{id}/file:
// a token is needed, HTTP Range, the ETag is the SHA-256. A cut connection resumes; a wrong file is deleted.
class ModelDownloadTest {
    private lateinit var server: MockWebServer
    private lateinit var dir: File
    private val data = Random(7).nextBytes(300_000)
    private val sha = MessageDigest.getInstance("SHA-256").digest(data).joinToString("") { "%02x".format(it) }
    private var cutAt = -1 // the first full answer stops after this many bytes
    private val ranges = mutableListOf<String?>()
    private var token = "at1"

    private class Tokens(val owner: ModelDownloadTest) : TokenSource {
        override fun token() = owner.token
        override fun refreshAfter401(stale: String): String {
            owner.token = "at2"
            return "at2"
        }
    }

    @Before
    fun setUp() {
        dir = Files.createTempDirectory("models").toFile()
        server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.getHeader("Authorization") != "Bearer $token") return MockResponse().setResponseCode(401)
                val range = request.getHeader("Range")
                ranges.add(range)
                val from = range?.removePrefix("bytes=")?.removeSuffix("-")?.toInt() ?: 0
                val body = data.copyOfRange(from, data.size)
                val r = MockResponse().setHeader("ETag", "\"$sha\"")
                    .setResponseCode(if (range != null) 206 else 200).setBody(Buffer().write(body))
                if (cutAt > 0 && range == null) {
                    r.setBody(Buffer().write(body.copyOfRange(0, cutAt))).setHeader("Content-Length", body.size)
                    r.socketPolicy = SocketPolicy.DISCONNECT_AT_END
                    cutAt = -1
                }
                return r
            }
        }
        server.start()
    }

    @After
    fun tearDown() {
        server.shutdown()
        dir.deleteRecursively()
    }

    private fun fetcher() = ModelFetcher(OkHttpClient(), Tokens(this))
    private val url get() = server.url("/mapper/api/voice/models/e2b/file").toString()

    @Test
    fun aCutDownloadResumesWithRangeAndHasTheRightSha256() {
        cutAt = 100_000
        val dest = File(dir, "m.litertlm")
        try {
            fetcher().fetch(url, dest, sha, data.size.toLong())
            fail("the first try must fail at the cut")
        } catch (e: IOException) {
            // the worker retries
        }
        assertFalse(dest.exists())
        val part = File(dir, "m.litertlm.part")
        assertTrue(part.length() in 1..data.size.toLong() - 1)
        val have = part.length()
        fetcher().fetch(url, dest, sha, data.size.toLong())
        assertEquals("bytes=$have-", ranges.last())
        assertArrayEquals(data, dest.readBytes())
        assertFalse(part.exists())
    }

    @Test
    fun aWrongSha256IsRejectedAndTheFileDeleted() {
        val dest = File(dir, "m.litertlm")
        try {
            fetcher().fetch(url, dest, "00".repeat(32), data.size.toLong())
            fail("a wrong SHA-256 must fail")
        } catch (e: ModelFetcher.Wrong) {
            assertEquals("sha256_mismatch", e.message)
        }
        assertFalse(dest.exists())
        assertFalse(File(dir, "m.litertlm.part").exists())
    }

    @Test
    fun anOldTokenIsRefreshedOnce() {
        token = "at2" // the server wants a new token; the source gives at1 first
        val tokens = object : TokenSource {
            override fun token() = "at1"
            override fun refreshAfter401(stale: String) = "at2"
        }
        val dest = File(dir, "m.litertlm")
        ModelFetcher(OkHttpClient(), tokens).fetch(url, dest, sha, data.size.toLong())
        assertArrayEquals(data, dest.readBytes())
    }

    @Test
    fun theWorkWaitsForAnUnmeteredNetwork() {
        val req = ModelDownload.request("https://pf.invalid/f", "m.litertlm", sha, 1)
        assertEquals(NetworkType.UNMETERED, req.workSpec.constraints.requiredNetworkType)
        assertTrue(req.workSpec.constraints.requiresStorageNotLow())
    }
}
