package org.outernet.placeframe.placeframe_mobile.transfer.sdk

import android.app.Application
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.arashivision.inskmp.insble.data.BleDeviceCore
import com.arashivision.sdk.camera.InstaCameraSDK
import com.arashivision.sdk.camera.api.CameraDevice
import com.arashivision.sdk.camera.api.param.listener.BleWakeUpListener
import com.arashivision.sdk.camera.api.param.listener.DisconnectListener
import com.arashivision.sdk.camera.core.callback.BleScanCallback
import com.arashivision.sdk.camera.core.model.CameraType
import com.arashivision.sdk.camera.core.model.ConnectType
import com.arashivision.sdk.camera.core.model.file.MediaFileType
import com.arashivision.sdk.camera.core.model.option.BatteryData
import com.arashivision.sdk.camera.core.model.option.WiFiData
import com.arashivision.sdk.common.callback.Callback
import com.arashivision.sdk.common.exception.NativeException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import org.outernet.placeframe.insta360sdk.BuildConfig
import org.outernet.placeframe.placeframe_mobile.transfer.BleCamera
import org.outernet.placeframe.placeframe_mobile.transfer.CameraWifiLogin
import org.outernet.placeframe.placeframe_mobile.transfer.Insta360Sdk
import org.outernet.placeframe.placeframe_mobile.transfer.Insta360Source
import org.outernet.placeframe.placeframe_mobile.transfer.SdkCameraInfo
import org.outernet.placeframe.placeframe_mobile.transfer.SdkFailure
import org.outernet.placeframe.placeframe_mobile.transfer.SdkKind

// The Insta360 SDK itself is proprietary (Arashi Vision Inc.) and is not covered by this repository's licence
// (see insta360sdk/build.gradle.kts). This file is our own code that calls the SDK's API.
// The Insta360 Camera SDK V2 behind the app's Insta360Sdk interface: each SDK call with a callback becomes a
// blocking call with a time limit. Compiled only in a build with the SDK (Gradle module :insta360sdk). Insta360Sdks
// makes it by its class name, so the app's other code never names an SDK class.
class RealInsta360Sdk(private val context: Context) : Insta360Sdk {
    private var ble: CameraDevice? = null
    private var wifi: CameraDevice? = null
    private var disconnectListener: DisconnectListener? = null

    override fun init() {
        synchronized(RealInsta360Sdk) {
            if (started) return
            val error = AtomicReference<Throwable?>()
            val done = CountDownLatch(1)
            // The SDK makes its handlers on the thread of init: the main thread.
            Handler(Looper.getMainLooper()).post {
                try {
                    InstaCameraSDK.init(context.applicationContext as Application) {
                        cacheDir = context.cacheDir.absolutePath + "/insta360"
                        fileDir = context.noBackupFilesDir.absolutePath + "/insta360"
                    }
                } catch (t: Throwable) {
                    error.set(t)
                } finally {
                    done.countDown()
                }
            }
            done.await(30, TimeUnit.SECONDS)
            error.get()?.let {
                Log.w(TAG, "init", it)
                throw SdkFailure(if (it is UnsatisfiedLinkError) SdkKind.NO_SDK else SdkKind.OTHER, null, it.toString(), it)
            }
            started = true
        }
    }

    override fun scan(timeoutMs: Long): List<BleCamera> {
        val device = CameraDevice.get(ConnectType.BLE)
        ble = device
        val result = AtomicReference<List<BleDeviceCore>>(emptyList())
        val failure = AtomicReference<Throwable?>()
        val done = CountDownLatch(1)
        device.scan(timeoutMs, object : BleScanCallback {
            override fun onStarted() {}

            override fun onScanning(bleDevice: BleDeviceCore) {}

            override fun onFinished(bleDeviceList: List<BleDeviceCore>) {
                result.set(bleDeviceList)
                done.countDown()
            }

            override fun onError(throwable: Throwable) {
                failure.set(throwable)
                done.countDown()
            }
        })
        if (!done.await(timeoutMs + 10_000, TimeUnit.MILLISECONDS)) {
            device.stopScan()
            throw SdkFailure(SdkKind.TIMEOUT, null, "The Bluetooth search did not end.")
        }
        failure.get()?.let { throw failure(it) }
        return result.get().filter { !it.name.isNullOrBlank() }.distinctBy { it.address }.map { BleCamera(it.name ?: "", it.address, it) }
    }

    override fun wakeUp(model: String, serial: String, timeoutMs: Long) {
        val type = CameraType.entries.firstOrNull { it != CameraType.UNKNOWN && Insta360Source.modelOf(it.displayName) == model }
            ?: throw SdkFailure(SdkKind.NOT_SUPPORTED, null, "No camera type for the model $model.")
        val device = CameraDevice.get(ConnectType.BLE)
        ble = device
        val code = AtomicReference<Int?>()
        val done = CountDownLatch(1)
        // The SDK's device name for the wake-up is the last 6 characters of the serial number.
        device.bleWakeUp(type, serial.takeLast(6), object : BleWakeUpListener {
            override fun onWakeUpSuccess() = done.countDown()

            override fun onWakeUpError(errCode: Int) {
                code.set(errCode)
                done.countDown()
            }
        })
        if (!done.await(timeoutMs, TimeUnit.MILLISECONDS)) throw SdkFailure(SdkKind.TIMEOUT, null, "The camera did not wake up.")
        code.get()?.let { throw SdkFailure(SdkKind.OTHER, it, "The Bluetooth wake-up failed.") }
    }

    override fun connectBle(camera: BleCamera) {
        val device = ble ?: CameraDevice.get(ConnectType.BLE).also { ble = it }
        device.stopScan()
        // isBleOnly = false: Bluetooth is only the control channel before Wi-Fi.
        await<Unit>(CONNECT_MS, "Bluetooth connection") { device.connectBle(camera.handle as BleDeviceCore, false, it) }
    }

    override fun wifi(): CameraWifiLogin {
        val device = ble ?: throw SdkFailure(SdkKind.NOT_CONNECTED, null, "No Bluetooth connection.")
        var data = await<WiFiData>(CALL_MS, "Wi-Fi data") { device.system.fetchWifiData(it) }
        if (data.mode != WiFiData.Mode.AP) {
            // A camera that was in another Wi-Fi mode (for example Wi-Fi Aware) must be an access point again.
            Log.i(TAG, "camera Wi-Fi mode ${data.mode}: set AP")
            await<Unit>(CALL_MS, "Wi-Fi mode") { device.system.setWifiMode(WiFiData.Mode.AP, "", it) }
            repeat(MODE_POLLS) {
                Thread.sleep(MODE_POLL_MS)
                data = await(CALL_MS, "Wi-Fi data") { device.system.fetchWifiData(it) }
                if (data.mode == WiFiData.Mode.AP) return CameraWifiLogin(data.ssid, data.pwd)
            }
            throw SdkFailure(SdkKind.TIMEOUT, null, "The camera's Wi-Fi did not change to access point mode.")
        }
        return CameraWifiLogin(data.ssid, data.pwd)
    }

    override fun activated(): Boolean {
        val device = ble ?: return true
        return (device.system.getActivateTime().getOrNull() ?: 0L) > 0L
    }

    override fun activate(appId: String, secretKey: String) {
        val device = ble ?: throw SdkFailure(SdkKind.NOT_CONNECTED, null, "No Bluetooth connection.")
        await<Unit>(ACTIVATE_MS, "activation") { device.system.activeCamera(appId, secretKey, it) }
    }

    override fun releaseBle() {
        val device = ble ?: return
        ble = null
        try {
            device.release()
        } catch (t: Throwable) {
            Log.w(TAG, "release Bluetooth: $t")
        }
    }

    override fun connectWifi(networkHandle: Long, onDisconnect: (Throwable?) -> Unit) {
        val device = CameraDevice.get(ConnectType.WIFI)
        wifi = device
        val listener = object : DisconnectListener {
            override fun onDisconnect(throwable: Throwable?) = onDisconnect(throwable)
        }
        disconnectListener = listener
        device.registerDisconnectListener(listener)
        await<Unit>(CONNECT_MS, "Wi-Fi connection") { device.connect(networkHandle, it) }
    }

    override fun connected(): Boolean = wifi?.isConnected() == true

    override fun info(): SdkCameraInfo {
        val device = wifi ?: throw SdkFailure(SdkKind.NOT_CONNECTED, null, "No Wi-Fi connection.")
        val s = device.system
        val battery = try {
            await<BatteryData>(CALL_MS, "battery") { s.fetchBatteryData(it) }
        } catch (e: SdkFailure) {
            s.getBatteryData().getOrNull()
        }
        return SdkCameraInfo(
            model = s.getCameraType().getOrNull()?.displayName ?: "camera",
            serial = s.getSerialNumber().getOrNull() ?: "",
            firmware = s.getFirmwareRevision().getOrNull(),
            batteryPercent = battery?.let { if (it.scale > 0) it.level * 100 / it.scale else it.level },
        )
    }

    override fun listVideos(): List<String> {
        val device = wifi ?: throw SdkFailure(SdkKind.NOT_CONNECTED, null, "No Wi-Fi connection.")
        // includeRecording = false: not the file of a recording that runs now.
        return await(LIST_MS, "file list") { device.file.listMediaFiles(MediaFileType.VIDEO, false, it) }
    }

    override fun endpoint(): String {
        val device = wifi ?: throw SdkFailure(SdkKind.NOT_CONNECTED, null, "No Wi-Fi connection.")
        return device.file.getEndpoint()
    }

    override fun release() {
        wifi?.let { device ->
            disconnectListener?.let { device.unregisterDisconnectListener(it) }
            try {
                device.release()
            } catch (t: Throwable) {
                Log.w(TAG, "release Wi-Fi: $t")
            }
        }
        wifi = null
        disconnectListener = null
        releaseBle()
    }

    private fun <T> await(timeoutMs: Long, what: String, call: (Callback<T>) -> Unit): T {
        val value = AtomicReference<Any?>()
        val failure = AtomicReference<Throwable?>()
        val done = CountDownLatch(1)
        try {
            call(object : Callback<T> {
                override fun onSuccess(t: T) {
                    value.set(t)
                    done.countDown()
                }

                override fun onThrowable(throwable: Throwable) {
                    failure.set(throwable)
                    done.countDown()
                }
            })
        } catch (t: Throwable) {
            throw failure(t)
        }
        if (!done.await(timeoutMs, TimeUnit.MILLISECONDS)) throw SdkFailure(SdkKind.TIMEOUT, null, "No answer for the $what.")
        failure.get()?.let { throw failure(it) }
        @Suppress("UNCHECKED_CAST")
        return value.get() as T
    }

    private fun failure(t: Throwable) = SdkFailure(SdkKind.of(t.javaClass.name), (t as? NativeException)?.nativeErrorCode, t.message ?: t.javaClass.simpleName, t)

    companion object {
        private const val TAG = "PFTransfer"
        private const val CALL_MS = 15_000L
        private const val CONNECT_MS = 30_000L
        private const val ACTIVATE_MS = 30_000L
        private const val LIST_MS = 60_000L
        private const val MODE_POLLS = 10
        private const val MODE_POLL_MS = 500L
        @Volatile private var started = false

        // The activation keys of this build, from the SDK folder's activation.properties ("" when there is none).
        @JvmStatic fun appId(): String = BuildConfig.INSTA360_APP_ID

        @JvmStatic fun secretKey(): String = BuildConfig.INSTA360_SECRET_KEY
    }
}
