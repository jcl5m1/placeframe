package org.outernet.placeframe.placeframe_mobile.transfer

import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject

// A fake camera for the unit tests: a small HTTP server that speaks the Open Spherical Camera API (file list, files
// with Range) and can fail in the ways a real camera fails.
class MockCamera {
    class File(val name: String, val bytes: ByteArray, val time: String = "2026:12:05 14:05:00-08:00", val seconds: Double? = 60.0)

    val server = MockWebServer()
    val files = ArrayList<File>()
    val requests = ArrayList<String>() // "GET /DCIM/Camera01/VID_1.insv bytes=100-"

    // Faults.
    @Volatile var range = true // false: the camera ignores Range and sends the file from the start
    @Volatile var dropAfter = -1L // closes the connection after this many bytes of a file answer; one time
    @Volatile var dropAlways = -1L // the same, on each file answer
    @Volatile var gone = false // the camera does not answer at all
    @Volatile var stallOnce = false // one file request gets no answer
    @Volatile var slowBytesPerSecond = 0L
    @Volatile var battery: Double? = 0.8
    @Volatile var onFileRequest: (() -> Unit)? = null
    private val open = AtomicInteger()
    @Volatile var maxParallel = 0

    val url: String get() = server.url("/").toString().trimEnd('/')

    init {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (gone) return MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
                val path = request.path ?: ""
                return when {
                    path == "/osc/info" -> json(
                        JSONObject().put("model", "Insta360 X5").put("serialNumber", "IAX5TEST01").put("firmwareVersion", "1.0.9")
                            .apply { battery?.let { put("_batteryLevel", it) } },
                    )
                    path == "/osc/commands/execute" -> json(JSONObject().put("name", "camera.listFiles").put("state", "done").put("results", JSONObject().put("entries", entries())))
                    path.startsWith("/DCIM/") -> file(request, path)
                    else -> MockResponse().setResponseCode(404)
                }
            }
        }
        server.start()
    }

    fun close() = server.shutdown()

    fun add(name: String, bytes: ByteArray, seconds: Double? = 60.0, time: String = "2026:12:05 14:05:00-08:00") = File(name, bytes, time, seconds).also { files.add(it) }

    private fun entries() = JSONArray().apply {
        files.forEach { f ->
            put(
                JSONObject().put("name", f.name).put("fileUrl", "$url/DCIM/Camera01/${f.name}").put("size", f.bytes.size)
                    .put("dateTimeZone", f.time).put("thumbnail", "/9j/").apply { f.seconds?.let { put("_recordTime", it) } },
            )
        }
    }

    private fun json(j: JSONObject) = MockResponse().setHeader("Content-Type", "application/json").setBody(j.toString())

    private fun file(request: RecordedRequest, path: String): MockResponse {
        val f = files.firstOrNull { path.endsWith("/" + it.name) } ?: return MockResponse().setResponseCode(404)
        val rangeHeader = request.getHeader("Range")
        synchronized(requests) { requests.add("GET $path ${rangeHeader ?: ""}".trim()) }
        maxParallel = maxOf(maxParallel, open.incrementAndGet())
        try {
            onFileRequest?.invoke()
            if (gone) return MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
            if (stallOnce) {
                stallOnce = false
                return MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE)
            }
            // "bytes=<from>-" or "bytes=<from>-<last>"
            val spec = rangeHeader?.removePrefix("bytes=")
            val ranged = range && spec != null
            val from = if (ranged) spec!!.substringBefore('-').toLong() else 0L
            val last = if (ranged) minOf(spec!!.substringAfter('-').toLongOrNull() ?: Long.MAX_VALUE, f.bytes.size - 1L) else f.bytes.size - 1L
            if (from >= f.bytes.size) return MockResponse().setResponseCode(416)
            val full = last - from + 1
            var send = full
            if (dropAfter >= 0) {
                send = minOf(full, dropAfter)
                dropAfter = -1
            } else if (dropAlways >= 0) {
                send = minOf(full, dropAlways)
            }
            val r = MockResponse().setResponseCode(if (ranged) 206 else 200)
                .setBody(Buffer().write(f.bytes, from.toInt(), send.toInt()))
                // The camera promised the full file: a shorter answer is a broken connection for the client.
                .setHeader("Content-Length", full)
            if (ranged) r.setHeader("Content-Range", "bytes $from-$last/${f.bytes.size}")
            if (send < full) r.setSocketPolicy(SocketPolicy.DISCONNECT_AT_END)
            if (slowBytesPerSecond > 0) r.throttleBody(slowBytesPerSecond / 10, 100, TimeUnit.MILLISECONDS)
            return r
        } finally {
            open.decrementAndGet()
        }
    }

    companion object {
        // The bytes of a small Insta360 recording: an MP4 start ("ftyp" at bytes 4 to 8), data, and the Insta360
        // trailer magic at the end.
        fun insv(size: Int, seed: Int = 1, trailer: Boolean = true): ByteArray {
            val b = ByteArray(size)
            java.util.Random(seed.toLong()).nextBytes(b)
            byteArrayOf(0, 0, 0, 0x1c).copyInto(b)
            "ftyp".toByteArray().copyInto(b, 4)
            if (trailer) Copier.TRAILER_MAGIC.toByteArray().copyInto(b, size - 32)
            return b
        }
    }
}
