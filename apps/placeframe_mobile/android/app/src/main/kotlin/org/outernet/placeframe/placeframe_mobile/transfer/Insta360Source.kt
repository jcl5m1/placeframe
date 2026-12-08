package org.outernet.placeframe.placeframe_mobile.transfer

import android.util.Log
import java.io.IOException
import java.util.concurrent.TimeUnit
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response

// An Insta360 camera over its own Wi-Fi, through the Insta360 Camera SDK (source id "insta360").
//
// connect():
//   1. Bluetooth permission (Android's dialog, said first), Bluetooth on.
//   2. Bluetooth search (10 s). With more than one camera: the camera of the last connection, else the first one.
//      No camera: a Bluetooth wake-up of the last camera, then a second search.
//   3. Bluetooth connection; the camera's Wi-Fi name and password (kept only in memory); the activation with the
//      build's keys when the camera is not activated and the build has keys.
//   4. The phone joins the camera's Wi-Fi as a local network (Android's "Connect to device?" dialog, said first).
//      The phone's process is never bound to that network.
//   5. The Bluetooth connection ends; the SDK connects over Wi-Fi on that network.
// list(): the SDK lists the videos; the app asks the camera's HTTP server for each size with a one-byte range
//   request, which also shows if the camera accepts Range. With Range, the duration comes from the MP4 header.
// open(): the app's own HTTP GET through the camera's network, with Range from the offset when the camera accepts it.
//   The SDK's own download is not used: it opens its connection on the default network, which works only when the
//   whole app process is bound to the camera's network.
class Insta360Source(
    private val sdk: Insta360Sdk,
    private val network: CameraNetwork,
    private val bluetooth: BluetoothAccess,
    private val memory: CameraMemory,
    private val appId: String = "",
    private val secretKey: String = "",
    private val scanMs: Long = 10_000,
    private val joinMs: Long = 90_000,
    private val readTimeoutMs: Long = 20_000,
    private val http: OkHttpClient = OkHttpClient(),
    // The user agreed to the Insta360 SDK (Insta360Consent). Without it, connect stops before the SDK starts.
    private val consented: () -> Boolean = { false },
) : CameraSource {
    override val id = "insta360"

    @Volatile private var joined: JoinedNetwork? = null
    @Volatile private var client: OkHttpClient? = null
    @Volatile private var base: String = ""
    @Volatile private var sdkGone = false
    private val probed = HashMap<String, Probe>() // path -> size, Range, duration of the last list
    private var bleName = ""

    private class Probe(val size: Long, val range: Boolean, val durationS: Double?)

    override fun connect(listener: CameraSource.Listener): CameraInfo {
        // Licence clause 16: the SDK starts only after the user's consent (the app's dialog asks first). Before the
        // try: without the consent, no call goes to the SDK, also not the release of disconnect().
        if (!consented()) throw CameraException(CameraErr.CONSENT, CONSENT_TEXT)
        try {
            return connectSteps(listener)
        } catch (e: SdkFailure) {
            Log.w(Transfers.TAG, "insta360 connect: ${e.logText}")
            disconnect()
            throw toCameraException(e, connecting = true)
        } catch (e: CameraException) {
            disconnect()
            throw e
        }
    }

    private fun connectSteps(listener: CameraSource.Listener): CameraInfo {
        listener.step(CameraStep.SEARCHING)
        if (!bluetooth.granted()) {
            listener.beforeDialog(CameraDialog.BLUETOOTH)
            if (!bluetooth.request()) {
                throw CameraException(CameraErr.PERMISSION, "The app may not use Bluetooth. Choose Search again, and in the Android dialog choose Allow.")
            }
        }
        if (!bluetooth.on()) throw CameraException(CameraErr.REFUSED, "Bluetooth is off on the phone. Turn on Bluetooth and search again.")
        sdk.init()
        val camera = find()
        listener.step(CameraStep.FOUND, modelOf(camera.name))
        listener.step(CameraStep.CONNECTING, modelOf(camera.name))
        sdk.connectBle(camera)
        bleName = camera.name
        val login = sdk.wifi()
        if (appId.isNotEmpty() && secretKey.isNotEmpty() && !sdk.activated()) {
            // The activation goes to Insta360 over the phone's normal network, so it is done before the Wi-Fi change.
            try {
                sdk.activate(appId, secretKey)
            } catch (e: SdkFailure) {
                Log.w(Transfers.TAG, "insta360 activation: ${e.logText}")
            }
        }
        listener.beforeDialog(CameraDialog.WIFI_JOIN)
        val net = network.join(login, joinMs)
        joined = net
        sdk.releaseBle()
        sdkGone = false
        sdk.connectWifi(net.handle) { cause ->
            // null: a disconnect that the app asked for.
            if (cause != null) Log.w(Transfers.TAG, "insta360 disconnected: $cause")
            sdkGone = true
        }
        base = sdk.endpoint().trimEnd('/')
        client = http.newBuilder()
            .socketFactory(net.socketFactory)
            .connectTimeout(minOf(readTimeoutMs, 5_000), TimeUnit.MILLISECONDS)
            .readTimeout(readTimeoutMs, TimeUnit.MILLISECONDS)
            .retryOnConnectionFailure(false)
            .build()
        val info = info()
        memory.remember(CameraMemory.Remembered(camera.name, info.model, info.serial))
        return info
    }

    // The Bluetooth search, with one wake-up of the last camera when no camera answers.
    private fun find(): BleCamera {
        val last = memory.last()
        var found = sdk.scan(scanMs)
        if (found.isEmpty() && last != null && last.serial.isNotEmpty()) {
            try {
                sdk.wakeUp(last.model, last.serial, scanMs)
                found = sdk.scan(scanMs)
            } catch (e: SdkFailure) {
                Log.i(Transfers.TAG, "insta360 wake-up: ${e.logText}")
            }
        }
        if (found.isEmpty()) throw CameraException(CameraErr.NOT_FOUND, "No camera found over Bluetooth.")
        return found.firstOrNull { it.name == last?.bleName } ?: found.first()
    }

    override fun info(): CameraInfo {
        checkConnected()
        val i = try {
            sdk.info()
        } catch (e: SdkFailure) {
            Log.w(Transfers.TAG, "insta360 info: ${e.logText}")
            throw toCameraException(e, connecting = false)
        }
        return CameraInfo(model = modelOf(i.model), serial = i.serial, firmware = i.firmware, batteryPercent = i.batteryPercent)
    }

    override fun list(): List<Recording> {
        checkConnected()
        val paths = try {
            sdk.listVideos()
        } catch (e: SdkFailure) {
            Log.w(Transfers.TAG, "insta360 list: ${e.logText}")
            throw toCameraException(e, connecting = false)
        }
        val files = paths.map { it.substringAfterLast('/') to it }.filter { it.first.lowercase().endsWith(".insv") }.map { (name, path) ->
            val p = probe(path)
            Recording(
                path = path, name = name, size = p.size, modifiedMs = RecordingRules.nameTimeMs(name) ?: 0,
                durationS = p.durationS,
            )
        }
        return RecordingRules.recordings(files)
    }

    override fun open(path: String, offset: Long): Opened {
        checkConnected()
        val ranged = offset > 0 && probed[path]?.range != false
        val r = get(path, if (ranged) "bytes=$offset-" else null)
        val body = r.body
        return when {
            r.code == 206 && body != null && ranged -> Opened(body.byteStream(), offset)
            r.code == 200 && body != null -> Opened(body.byteStream(), 0)
            else -> {
                r.close()
                throw CameraException(CameraErr.REFUSED, "The camera did not send the recording (answer ${r.code}).")
            }
        }
    }

    override fun thumbnail(path: String): ByteArray? = null

    override fun hasThumbnail(path: String) = false

    override fun disconnect() {
        client?.connectionPool?.evictAll()
        client = null
        try {
            sdk.release()
        } catch (e: Exception) {
            Log.w(Transfers.TAG, "insta360 release: $e")
        }
        joined?.release()
        joined = null
        synchronized(probed) { probed.clear() }
    }

    private fun checkConnected() {
        val net = joined
        if (net == null || net.lost || sdkGone || client == null) throw CameraException(CameraErr.GONE, Copier.CAMERA_GONE_TEXT)
    }

    // Size, Range and duration of one file: a request for its first byte. The answer 206 has the size in
    // Content-Range and shows that the camera accepts Range; the answer 200 has the size in Content-Length.
    private fun probe(path: String): Probe {
        synchronized(probed) { probed[path] }?.let { return it }
        val p = get(path, "bytes=0-0").use { r ->
            when (r.code) {
                206 -> Probe(r.header("Content-Range")?.substringAfterLast('/')?.toLongOrNull() ?: -1, true, null)
                200 -> Probe(r.header("Content-Length")?.toLongOrNull() ?: -1, false, null)
                else -> throw CameraException(CameraErr.REFUSED, "The camera did not give the file ${path.substringAfterLast('/')} (answer ${r.code}).")
            }
        }
        if (p.size < 0) throw CameraException(CameraErr.REFUSED, "The camera did not give the size of ${path.substringAfterLast('/')}.")
        val duration = if (p.range) {
            try {
                Mp4Header.durationS(HttpRead(path, p.size))
            } catch (e: IOException) {
                null
            }
        } else {
            null
        }
        return Probe(p.size, p.range, duration).also { synchronized(probed) { probed[path] = it } }
    }

    private fun url(path: String) = base + (if (path.startsWith("/")) path else "/$path")

    private fun get(path: String, range: String?): Response {
        val c = client ?: throw CameraException(CameraErr.GONE, Copier.CAMERA_GONE_TEXT)
        val req = Request.Builder().url(url(path)).apply { if (range != null) header("Range", range) }.build()
        return try {
            c.newCall(req).execute()
        } catch (e: IOException) {
            throw CameraException(CameraErr.GONE, Copier.CAMERA_GONE_TEXT)
        }
    }

    // Random access to a file on the camera with Range requests: for the MP4 header reader.
    private inner class HttpRead(private val path: String, override val size: Long) : RandomRead {
        override fun read(position: Long, length: Int): ByteArray {
            if (position < 0 || position + length > size) throw IOException("end of file")
            return get(path, "bytes=$position-${position + length - 1}").use { r ->
                val b = r.body?.bytes() ?: throw IOException("no body")
                if (r.code != 206 || b.size != length) throw IOException("range answer ${r.code}, ${b.size} bytes")
                b
            }
        }
    }

    companion object {
        const val CONSENT_TEXT = "The Insta360 connection is off. Agree to the Insta360 SDK first, or use a cable or a card."

        // "Insta360 X5" or the Bluetooth name "X5 1A2B3C" -> "X5".
        fun modelOf(name: String): String {
            val n = name.removePrefix("Insta360").trim()
            return n.split(' ').firstOrNull { it.isNotEmpty() }?.let { first -> if (n.startsWith("ONE ") || n.startsWith("X4 Air")) n.split(' ').take(2).joinToString(" ") else first } ?: "camera"
        }

        // The texts for an SDK failure, each with what to do. The SDK's code is in the log only.
        fun toCameraException(e: SdkFailure, connecting: Boolean): CameraException = when (e.kind) {
            SdkKind.NOT_FOUND -> CameraException(CameraErr.NOT_FOUND, "No camera found over Bluetooth.")
            SdkKind.BLUETOOTH_OFF -> CameraException(CameraErr.REFUSED, "Bluetooth is off on the phone. Turn on Bluetooth and search again.")
            SdkKind.REJECTED -> CameraException(
                CameraErr.REFUSED,
                "The camera refused the connection. Close the Insta360 app on all phones, turn the camera off and on, and search again.",
            )
            SdkKind.NOT_CONNECTED, SdkKind.TIMEOUT ->
                if (connecting) CameraException(CameraErr.NOT_FOUND, "The camera stopped answering. Turn the camera off and on, keep it near the phone, and search again.")
                else CameraException(CameraErr.GONE, Copier.CAMERA_GONE_TEXT)
            SdkKind.NOT_SUPPORTED -> CameraException(CameraErr.REFUSED, "This camera model is not supported over Wi-Fi. Use a cable or a card.")
            SdkKind.NO_SDK -> CameraException(CameraErr.NOT_IN_BUILD, "The Insta360 connection cannot start on this phone. Use a cable or a card.")
            else -> CameraException(CameraErr.REFUSED, "The camera answered with an error${e.nativeCode?.let { " (code $it)" } ?: ""}. Turn the camera off and on and search again.")
        }
    }
}
