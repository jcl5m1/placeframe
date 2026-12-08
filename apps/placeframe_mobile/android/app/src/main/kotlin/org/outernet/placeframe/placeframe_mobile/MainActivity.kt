package org.outernet.placeframe.placeframe_mobile

import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.outernet.placeframe.placeframe_mobile.transfer.BtAccess
import org.outernet.placeframe.placeframe_mobile.transfer.TransferPlugin

class MainActivity : FlutterActivity() {
    private lateinit var ar: ArFrameStreamer
    private var voice: Voice? = null
    private var transfer: TransferPlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        ar = ArFrameStreamer(this)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        // The recording upload queue, the upload job and the token store (transfer/).
        transfer = TransferPlugin(this, messenger)
        Links.register(this, messenger) // the Terms and Privacy links (lib/consent.dart)
        EventChannel(messenger, "placeframe/ar/frames").setStreamHandler(ar)
        val v = Voice(this)
        voice = v
        EventChannel(messenger, "placeframe/voice/events").setStreamHandler(v)
        EventChannel(messenger, "placeframe/motion").setStreamHandler(Motion(this))
        // Google Play Age Signals: the age category for the server's adults-only rule (AgeSignals.kt, #610).
        val age = AgeSignals(this)
        MethodChannel(messenger, "placeframe/age").setMethodCallHandler { call, result ->
            try {
                age.handle(call, result)
            } catch (e: Exception) {
                result.success(mapOf("status" to "error", "error" to (e.message ?: e.javaClass.simpleName)))
            }
        }
        // The phone capture upload (lib/capture_upload.dart) runs only on an unmetered network (Wi-Fi only, #601).
        MethodChannel(messenger, "placeframe/network").setMethodCallHandler { call, result ->
            when (call.method) {
                "unmetered" -> {
                    val cm = getSystemService(ConnectivityManager::class.java)
                    val caps = cm?.getNetworkCapabilities(cm.activeNetwork)
                    result.success(caps != null && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                        caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED))
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(messenger, "placeframe/voice").setMethodCallHandler { call, result ->
            try {
                v.handle(call, result)
            } catch (e: Exception) {
                result.error("voice", e.message, null)
            }
        }
        MethodChannel(messenger, "placeframe/ar").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "available" -> result.success(ar.available())
                    "start" -> {
                        ar.start(call.argument<Double>("interval") ?: 1.0, call.argument<Int>("quality") ?: 90)
                        result.success(null)
                    }
                    "stop" -> {
                        ar.stop()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("arcore", e.message, null)
            }
        }
    }

    override fun onPause() {
        // The app's own speech dialog covers the activity: AR keeps running, so the position and the directions go on
        // after the user said a destination (device test poi-navigate 11-29: the AR session stopped here and never
        // started again, so no instruction came after a spoken destination).
        if (voice?.listening != true) ar.pause()
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        if (::ar.isInitialized) ar.resume()
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (transfer?.onActivityResult(requestCode, resultCode, data) == true) return
        if (voice?.onActivityResult(requestCode, resultCode, data) != true) super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        // The Bluetooth permission for the Insta360 camera search (transfer/CameraWifi.kt).
        if (!BtAccess.onResult(requestCode)) super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onDestroy() {
        voice?.shutdown()
        super.onDestroy()
    }
}
