package org.outernet.placeframe.placeframe_mobile.transfer

import android.Manifest
import android.app.Activity
import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import android.util.Log
import java.lang.ref.WeakReference
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.net.SocketFactory

// The phone's side of the Wi-Fi path: join the camera's own Wi-Fi as a local network. The app never binds its
// process to that network (ConnectivityManager.bindProcessToNetwork): the server calls of the app stay on the
// default network, and only the camera's connections use the socket factory of the camera's network.
interface CameraNetwork {
    // Asks Android for the camera's Wi-Fi. Android shows its "Connect to device?" dialog. Throws CameraException.
    fun join(login: CameraWifiLogin, timeoutMs: Long): JoinedNetwork
}

interface JoinedNetwork {
    val handle: Long // Network.getNetworkHandle(): the SDK opens its sockets on this network
    val socketFactory: SocketFactory // for the app's own HTTP connections to the camera
    val lost: Boolean // Android reported the network as lost (camera off, out of range)
    fun release() // gives the network back: the phone returns to its normal Wi-Fi. Safe to call two times.
}

class AndroidCameraNetwork(private val context: Context) : CameraNetwork {
    override fun join(login: CameraWifiLogin, timeoutMs: Long): JoinedNetwork {
        if (Build.VERSION.SDK_INT < 29) throw CameraException(CameraErr.REFUSED, "The Wi-Fi import needs Android 10 or later.")
        val wifi = context.getSystemService(WifiManager::class.java)
        if (!wifi.isWifiEnabled) throw CameraException(CameraErr.REFUSED, "Wi-Fi is off on the phone. Turn on Wi-Fi and search again.")
        val cm = context.getSystemService(ConnectivityManager::class.java)
        val spec = WifiNetworkSpecifier.Builder().setSsid(login.ssid).setWpa2Passphrase(login.password).build()
        // A network from a specifier has no internet: the camera's Wi-Fi never becomes the phone's default network.
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .setNetworkSpecifier(spec)
            .build()
        val joined = AndroidJoined(cm, wifi)
        cm.requestNetwork(request, joined.callback, timeoutMs.toInt())
        if (!joined.ready.await(timeoutMs + 5_000, TimeUnit.MILLISECONDS) || joined.network == null) {
            joined.release()
            throw CameraException(
                CameraErr.PERMISSION,
                "The phone did not connect to the camera's Wi-Fi. Choose Search again, and in the Android dialog choose Connect.",
            )
        }
        return joined
    }

    private class AndroidJoined(private val cm: ConnectivityManager, wifi: WifiManager) : JoinedNetwork {
        val ready = CountDownLatch(1)
        @Volatile var network: Network? = null
        @Volatile override var lost = false
        @Volatile private var released = false

        // Keeps the phone's Wi-Fi radio awake during a long copy with the screen off.
        @Suppress("DEPRECATION")
        private val lock = wifi.createWifiLock(
            if (Build.VERSION.SDK_INT >= 29) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else WifiManager.WIFI_MODE_FULL_HIGH_PERF,
            "placeframe:camera",
        ).apply { setReferenceCounted(false) }

        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(n: Network) {
                network = n
                lost = false
                if (!lock.isHeld) lock.acquire()
                ready.countDown()
            }

            override fun onUnavailable() {
                ready.countDown()
            }

            override fun onLost(n: Network) {
                if (n == network) lost = true
            }
        }

        override val handle: Long get() = network?.networkHandle ?: -1
        override val socketFactory: SocketFactory get() = network?.socketFactory ?: throw CameraException(CameraErr.GONE, Copier.CAMERA_GONE_TEXT)

        override fun release() {
            if (released) return
            released = true
            if (lock.isHeld) lock.release()
            try {
                cm.unregisterNetworkCallback(callback)
            } catch (e: IllegalArgumentException) {
                Log.w(Transfers.TAG, "camera network: $e")
            }
        }
    }
}

// Bluetooth for the camera search: the runtime permission and the radio's state.
interface BluetoothAccess {
    fun granted(): Boolean

    // Opens Android's permission dialog and waits for the answer. True when the user allowed it.
    fun request(): Boolean

    fun on(): Boolean
}

object BtAccess : BluetoothAccess {
    const val REQUEST = 5160
    private var activity = WeakReference<Activity>(null)
    @Volatile private var latch: CountDownLatch? = null

    fun attach(a: Activity) {
        activity = WeakReference(a)
    }

    private fun permissions(): Array<String> = if (Build.VERSION.SDK_INT >= 31) {
        arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
    } else {
        arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
    }

    override fun granted(): Boolean {
        val a = activity.get() ?: return false
        return permissions().all { a.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }
    }

    override fun request(): Boolean {
        val a = activity.get() ?: return false
        val wait = CountDownLatch(1)
        latch = wait
        a.runOnUiThread { a.requestPermissions(permissions(), REQUEST) }
        wait.await(5, TimeUnit.MINUTES)
        latch = null
        return granted()
    }

    // True: the result was for this request.
    fun onResult(requestCode: Int): Boolean {
        if (requestCode != REQUEST) return false
        latch?.countDown()
        return true
    }

    override fun on(): Boolean {
        val a = activity.get() ?: return false
        return a.getSystemService(BluetoothManager::class.java)?.adapter?.isEnabled == true
    }
}

// The last Insta360 camera that the phone connected to: its Bluetooth name (to choose it when the search finds more
// than one camera) and its model and serial (for the Bluetooth wake-up of a camera that is off).
interface CameraMemory {
    fun last(): Remembered?
    fun remember(r: Remembered)

    data class Remembered(val bleName: String, val model: String, val serial: String)
}

class Insta360Memory(context: Context) : CameraMemory {
    private val prefs = context.getSharedPreferences("insta360_camera", Context.MODE_PRIVATE)

    override fun last(): CameraMemory.Remembered? {
        val name = prefs.getString("ble_name", null) ?: return null
        return CameraMemory.Remembered(name, prefs.getString("model", "") ?: "", prefs.getString("serial", "") ?: "")
    }

    override fun remember(r: CameraMemory.Remembered) {
        prefs.edit().putString("ble_name", r.bleName).putString("model", r.model).putString("serial", r.serial).apply()
    }
}
