package org.outernet.placeframe.placeframe_mobile.transfer

import java.io.IOException
import java.util.concurrent.TimeUnit
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject

// A camera that speaks the Open Spherical Camera API over HTTP, as Insta360 cameras do on their own Wi-Fi:
//   GET  /osc/info                                   -> {model, serialNumber, firmwareVersion, _batteryLevel?}
//   POST /osc/commands/execute {name: camera.listFiles, parameters: {fileType, entryCount, maxThumbSize}}
//                                                    -> {results: {entries: [{name, fileUrl, size, dateTimeZone,
//                                                        _recordTime?, thumbnail?}]}}
//   GET  <fileUrl> with "Range: bytes=<offset>-"     -> 206 from the offset, or 200 from the start
// The tests use it with the fake camera (tool/fake_insta360/osc_mock.py, and MockCamera in the unit tests). It
// needs no Android dialog. [baseUrl] is the camera's address, for example http://10.0.2.2:8765.
class FakeCameraSource(
    private val baseUrl: String,
    http: OkHttpClient = OkHttpClient(),
    readTimeoutMs: Long = 20_000,
) : CameraSource {
    override val id = "fake"

    // A camera that sends nothing for [readTimeoutMs] is gone: the copy must not wait for ever.
    private val http = http.newBuilder()
        .connectTimeout(minOf(readTimeoutMs, 5_000), TimeUnit.MILLISECONDS)
        .readTimeout(readTimeoutMs, TimeUnit.MILLISECONDS)
        .retryOnConnectionFailure(false)
        .build()
    private val thumbs = HashMap<String, ByteArray>()

    override fun connect(listener: CameraSource.Listener): CameraInfo {
        listener.step(CameraStep.SEARCHING)
        val info = try {
            info()
        } catch (e: CameraException) {
            throw if (e.code == CameraErr.GONE) CameraException(CameraErr.NOT_FOUND, "No camera answered at $baseUrl.") else e
        }
        listener.step(CameraStep.FOUND, info.model)
        listener.step(CameraStep.CONNECTING, info.model)
        return info
    }

    override fun info(): CameraInfo {
        val j = json(Request.Builder().url("$baseUrl/osc/info").headers(HEADERS).build())
        return CameraInfo(
            model = j.optString("model", "camera").removePrefix("Insta360 ").trim(),
            serial = j.optString("serialNumber"),
            firmware = j.optString("firmwareVersion").ifEmpty { null },
            batteryPercent = if (j.has("_batteryLevel")) (j.optDouble("_batteryLevel") * 100).toInt() else null,
        )
    }

    override fun list(): List<Recording> {
        val body = JSONObject()
            .put("name", "camera.listFiles")
            .put("parameters", JSONObject().put("fileType", "video").put("entryCount", 1000).put("maxThumbSize", 160))
        val j = json(Request.Builder().url("$baseUrl/osc/commands/execute").headers(HEADERS).post(body.toString().toRequestBody(JSON)).build())
        val entries = j.optJSONObject("results")?.optJSONArray("entries") ?: return emptyList()
        val files = (0 until entries.length()).map { entries.getJSONObject(it) }.map { e ->
            val name = e.getString("name")
            val url = e.getString("fileUrl")
            e.optString("thumbnail").takeIf { it.isNotEmpty() }?.let {
                try {
                    thumbs[url] = java.util.Base64.getDecoder().decode(it)
                } catch (_: IllegalArgumentException) {
                }
            }
            Recording(
                path = url, name = name, size = e.getLong("size"),
                modifiedMs = oscTimeMs(e.optString("dateTimeZone")) ?: RecordingRules.nameTimeMs(name) ?: 0,
                durationS = if (e.has("_recordTime")) e.optDouble("_recordTime") else null,
            )
        }
        return RecordingRules.recordings(files)
    }

    override fun open(path: String, offset: Long): Opened {
        val req = Request.Builder().url(path).apply { if (offset > 0) header("Range", "bytes=$offset-") }.build()
        val r = try {
            http.newCall(req).execute()
        } catch (e: IOException) {
            throw CameraException(CameraErr.GONE, "The camera does not answer.")
        }
        val body = r.body
        return when {
            r.code == 206 && body != null -> Opened(body.byteStream(), offset)
            r.code == 200 && body != null -> Opened(body.byteStream(), 0)
            else -> {
                r.close()
                throw CameraException(CameraErr.REFUSED, "The camera did not send the recording (answer ${r.code}).")
            }
        }
    }

    override fun thumbnail(path: String): ByteArray? = thumbs[path]

    override fun disconnect() {
        thumbs.clear()
        http.connectionPool.evictAll()
    }

    private fun json(req: Request): JSONObject = try {
        http.newCall(req).execute().use { r ->
            if (!r.isSuccessful) throw CameraException(CameraErr.REFUSED, "The camera answered with an error (${r.code}).")
            JSONObject(r.body?.string() ?: "{}")
        }
    } catch (e: IOException) {
        throw CameraException(CameraErr.GONE, "The camera does not answer.")
    } catch (e: org.json.JSONException) {
        throw CameraException(CameraErr.REFUSED, "The camera's answer could not be read.")
    }

    companion object {
        private val JSON = "application/json;charset=utf-8".toMediaType()
        private val HEADERS = okhttp3.Headers.headersOf("Accept", "application/json", "X-XSRF-Protected", "1")
        private val OSC_TIME = Regex("^(\\d{4}):(\\d{2}):(\\d{2}) (\\d{2}):(\\d{2}):(\\d{2})([+-])(\\d{2}):(\\d{2})$")

        // "2026:12:05 14:05:00-08:00" (the OSC time format) in milliseconds, or null.
        fun oscTimeMs(text: String): Long? {
            val m = OSC_TIME.find(text.trim()) ?: return null
            val g = m.groupValues
            val cal = java.util.GregorianCalendar(java.util.TimeZone.getTimeZone("UTC")).apply {
                clear()
                set(g[1].toInt(), g[2].toInt() - 1, g[3].toInt(), g[4].toInt(), g[5].toInt(), g[6].toInt())
            }
            val zone = (g[8].toInt() * 60 + g[9].toInt()) * 60_000L * (if (g[7] == "-") -1 else 1)
            return cal.timeInMillis - zone
        }
    }
}
