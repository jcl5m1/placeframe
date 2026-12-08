package org.outernet.placeframe.placeframe_mobile.transfer

import android.content.Context
import android.os.Build
import android.util.Log

// The parts of the Insta360 Camera SDK (V2) that Insta360Source uses, as blocking calls (work item #516, design:
// placeframe-insta360 docs/insta360_app_import.md, sections 2.3, 2.4 and 6.1).
//
// The real implementation (transfer/sdk/RealInsta360Sdk.kt) is in the source folder src/insta360/kotlin. The build
// adds that folder and the Gradle module :insta360sdk (the SDK from Insta360's Maven repository, and the activation
// keys) only when the SDK folder is on the build computer (android/local.properties key insta360.sdk.dir, or the
// environment variable PF_INSTA360_SDK_DIR). A build without the folder has no SDK: Insta360Sdks.factory() then
// gives null and the source list has no "insta360". The unit tests use a fake of this interface.
//
// All calls block (the caller is a worker thread) and throw SdkFailure.
interface Insta360Sdk {
    // Starts the SDK. Safe to call two times.
    fun init()

    // Searches by Bluetooth for [timeoutMs] and gives the Insta360 cameras that answered.
    fun scan(timeoutMs: Long): List<BleCamera>

    // Wakes a camera that is off (Bluetooth wake-up). [model] and [serial] are from an earlier connection.
    fun wakeUp(model: String, serial: String, timeoutMs: Long)

    // Connects to the camera by Bluetooth, as the control channel before Wi-Fi.
    fun connectBle(camera: BleCamera)

    // Over Bluetooth: sets the camera's Wi-Fi to access point mode when it is not, and gives its Wi-Fi name and
    // password. The password is kept only in memory.
    fun wifi(): CameraWifiLogin

    // Over Bluetooth: the activation state, and the activation with the keys from Insta360 (the request goes to
    // Insta360 over the phone's default network).
    fun activated(): Boolean
    fun activate(appId: String, secretKey: String)

    // Ends the Bluetooth connection. Safe to call when there is none.
    fun releaseBle()

    // Connects the SDK to the camera over the camera's Wi-Fi. [networkHandle] is Network.getNetworkHandle() of the
    // camera's network: the SDK opens its own sockets on that network.
    fun connectWifi(networkHandle: Long, onDisconnect: (Throwable?) -> Unit)

    fun connected(): Boolean

    fun info(): SdkCameraInfo

    // The paths of the videos on the camera, for example /DCIM/Camera01/VID_20261205_140500_00_001.insv.
    fun listVideos(): List<String>

    // The camera's HTTP address for files, for example http://192.168.42.1:80/
    fun endpoint(): String

    // Ends all connections of the SDK. Safe to call two times.
    fun release()
}

class BleCamera(val name: String, val address: String, val handle: Any? = null) {
    override fun toString() = "$name ($address)"
}

class CameraWifiLogin(val ssid: String, val password: String) {
    override fun toString() = "CameraWifiLogin($ssid)" // never the password in a log
}

data class SdkCameraInfo(
    val model: String, // the SDK's display name, for example "Insta360 X5"
    val serial: String,
    val firmware: String?,
    val batteryPercent: Int?,
)

// A failure of the SDK. [kind] is one of SdkKind; [nativeCode] is the SDK's own error code when it gives one. The
// code goes to the app log and to the issue report; the user hears a plain text (design section 7.7).
class SdkFailure(val kind: String, val nativeCode: Int?, message: String, cause: Throwable? = null) : Exception(message, cause) {
    // "BleConnectRejectException code=12: ..." for the log.
    val logText: String get() = "$kind${nativeCode?.let { " code=$it" } ?: ""}: $message"
}

object SdkKind {
    const val NOT_FOUND = "not_found" // no camera answered
    const val REJECTED = "rejected" // the camera refused the connection (for example, another phone is connected)
    const val NOT_CONNECTED = "not_connected" // the connection is gone
    const val BLUETOOTH_OFF = "bluetooth_off"
    const val TIMEOUT = "timeout" // the SDK gave no answer in time
    const val NOT_SUPPORTED = "not_supported" // this camera or this phone cannot do it
    const val NO_SDK = "no_sdk" // the SDK cannot start on this phone (no native library for its processor)
    const val OTHER = "other"

    // The kind of an SDK exception, from its class name (com.arashivision.sdk.common.exception.*).
    fun of(className: String): String = when (className.substringAfterLast('.')) {
        "BleDeviceNotFoundException" -> NOT_FOUND
        "BleConnectRejectException", "BleScanRejectException", "CameraConnectingException" -> REJECTED
        "CameraNotConnectedException", "AlreadyReleasedException" -> NOT_CONNECTED
        "CameraNotSupportException", "CameraTypeNotSupportException" -> NOT_SUPPORTED
        "SdkNotInitializedException" -> NO_SDK
        "TimeoutCancellationException" -> TIMEOUT
        else -> OTHER
    }
}

// Finds the SDK implementation of this build.
object Insta360Sdks {
    const val IMPL = "org.outernet.placeframe.placeframe_mobile.transfer.sdk.RealInsta360Sdk"

    // The SDK has native code for 64-bit ARM only (arm64-v8a). The emulators of the tests are x86_64.
    fun phoneSupported(abis: Array<String> = Build.SUPPORTED_ABIS): Boolean = "arm64-v8a" in abis

    // True when this build has the SDK (the folder src/insta360 was compiled in).
    fun inBuild(): Boolean = try {
        Class.forName(IMPL)
        true
    } catch (e: ClassNotFoundException) {
        false
    }

    // The activation keys of this build ("" when the build has none) and a new SDK object.
    class Made(val sdk: Insta360Sdk, val appId: String, val secretKey: String)

    fun make(context: Context): Made {
        val cls = Class.forName(IMPL)
        val sdk = cls.getConstructor(Context::class.java).newInstance(context.applicationContext) as Insta360Sdk
        fun key(name: String) = try {
            cls.getMethod(name).invoke(null) as? String ?: ""
        } catch (e: Exception) {
            ""
        }
        return Made(sdk, key("appId"), key("secretKey"))
    }

    // The factory line for Cameras.factories, or null when this build or this phone has no SDK.
    fun factory(): ((Context, Map<String, Any?>) -> CameraSource)? {
        if (!inBuild()) return null
        if (!phoneSupported()) {
            Log.i(Transfers.TAG, "insta360: the SDK is in this build, but this phone's processor is not 64-bit ARM")
            return null
        }
        return { context, _ ->
            val made = make(context)
            Insta360Source(
                made.sdk, AndroidCameraNetwork(context.applicationContext), BtAccess, Insta360Memory(context.applicationContext),
                appId = made.appId, secretKey = made.secretKey,
                consented = { Insta360Consent.given(context) },
            )
        }
    }
}
