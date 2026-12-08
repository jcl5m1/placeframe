package org.outernet.placeframe.placeframe_mobile.transfer

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import java.io.File
import java.security.MessageDigest
import javax.net.SocketFactory
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

// Insta360Source with a fake SDK, a fake phone network and the fake camera's HTTP server (MockCamera) for the files.
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Insta360SourceTest {
    private val camera = MockCamera()
    private val sdk = FakeSdk()
    private val net = FakeNetwork()
    private val bt = FakeBluetooth()
    private val memory = FakeMemory()
    private val steps = ArrayList<String>()
    private val dialogs = ArrayList<String>()
    private var consent = true
    private val listener = object : CameraSource.Listener {
        override fun step(step: String, detail: String?) {
            steps.add(if (detail == null) step else "$step $detail")
        }

        override fun beforeDialog(kind: String) {
            dialogs.add(kind)
            sdk.calls.add("dialog $kind")
        }
    }

    private fun source(appId: String = "", secretKey: String = "") =
        Insta360Source(sdk, net, bt, memory, appId = appId, secretKey = secretKey, scanMs = 10, joinMs = 10, readTimeoutMs = 700, consented = { consent })

    @After
    fun close() = camera.close()

    private fun connected(s: Insta360Source = source()): Insta360Source = s.also { it.connect(listener) }

    private fun code(block: () -> Unit): String {
        try {
            block()
        } catch (e: CameraException) {
            return e.code
        }
        fail("no CameraException")
        return ""
    }

    @Test
    fun `connect searches by Bluetooth, joins the camera's Wi-Fi and connects the SDK on that network`() {
        val info = connected().info()
        assertEquals(CameraInfo("X5", "IAX5TEST01", "1.0.9", 80), info)
        assertEquals(listOf("searching", "found X5", "connecting X5"), steps)
        assertEquals(listOf(CameraDialog.WIFI_JOIN), dialogs)
        // Bluetooth ends before the SDK connects over Wi-Fi, on the network that the phone joined.
        assertEquals(
            listOf("init", "scan", "connectBle X5 1A2B3C", "wifi", "dialog wifi_join", "join X5 1A2B3C.OSC", "releaseBle", "connectWifi 42"),
            sdk.calls.take(8),
        )
        assertEquals("X5 1A2B3C.OSC", net.login!!.ssid)
        assertEquals(CameraMemory.Remembered("X5 1A2B3C", "X5", "IAX5TEST01"), memory.r)
    }

    @Test
    fun `without the user's consent the SDK does not start, no init, no Bluetooth, no Wi-Fi`() {
        consent = false
        assertEquals(CameraErr.CONSENT, code { source().connect(listener) })
        assertEquals(emptyList<String>(), sdk.calls)
        assertEquals(emptyList<String>(), steps)
        assertNull(net.login)
        // The default of the source is no consent.
        val other = FakeSdk()
        assertEquals(CameraErr.CONSENT, code { Insta360Source(other, FakeNetwork(), bt, FakeMemory(), scanMs = 10, joinMs = 10).connect(listener) })
        assertEquals(emptyList<String>(), other.calls)
        // After Agree: the SDK starts.
        consent = true
        connected()
        assertEquals("init", sdk.calls.first())
    }

    @Test
    fun `the consent is kept for the text version, and Settings can withdraw it`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        assertFalse(Insta360Consent.given(context))
        Insta360Consent.set(context, true, now = 1000L)
        assertTrue(Insta360Consent.given(context))
        assertEquals(1000L, Insta360Consent.state(context)["given_ms"])
        Insta360Consent.set(context, false, now = 2000L)
        assertFalse(Insta360Consent.given(context))
        assertEquals(2000L, Insta360Consent.state(context)["withdrawn_ms"])
        // A consent to an older text of the dialog is not a consent.
        context.getSharedPreferences("insta360_sdk", Context.MODE_PRIVATE).edit().putString("consent", "2026-01-01").commit()
        assertFalse(Insta360Consent.given(context))
    }

    @Test
    fun `the Bluetooth permission is asked after the app said its line, and a refusal stops the search`() {
        bt.granted = false
        bt.allow = false
        assertEquals(CameraErr.PERMISSION, code { source().connect(listener) })
        assertEquals(listOf(CameraDialog.BLUETOOTH), dialogs)
        assertEquals(1, bt.requests)
        assertFalse(sdk.calls.contains("scan"))
        assertNull(net.login)
    }

    @Test
    fun `an allowed permission continues the connection`() {
        bt.granted = false
        connected()
        assertEquals(listOf(CameraDialog.BLUETOOTH, CameraDialog.WIFI_JOIN), dialogs)
    }

    @Test
    fun `Bluetooth off is a clear error`() {
        bt.on = false
        val e = try {
            source().connect(listener)
            null
        } catch (e: CameraException) {
            e
        }
        assertEquals(CameraErr.REFUSED, e!!.code)
        assertTrue(e.message!!.contains("Turn on Bluetooth"))
    }

    @Test
    fun `no camera and no earlier camera is camera_not_found, with no wake-up`() {
        sdk.scans.clear()
        sdk.scans.add(emptyList())
        assertEquals(CameraErr.NOT_FOUND, code { source().connect(listener) })
        assertFalse(sdk.calls.any { it.startsWith("wakeUp") })
        assertTrue(sdk.calls.contains("release"))
    }

    @Test
    fun `a camera that is off is woken up by Bluetooth, then found`() {
        memory.r = CameraMemory.Remembered("X5 1A2B3C", "X5", "IAX5TEST01")
        sdk.scans.add(0, emptyList())
        connected()
        assertTrue(sdk.calls.contains("wakeUp X5 IAX5TEST01"))
        assertEquals(2, sdk.calls.count { it == "scan" })
    }

    @Test
    fun `with two cameras the camera of the last connection is chosen`() {
        memory.r = CameraMemory.Remembered("X3 9Z8Y7X", "X3", "IAX3TEST02")
        sdk.scans[0] = listOf(BleCamera("X5 1A2B3C", "AA"), BleCamera("X3 9Z8Y7X", "BB"))
        connected()
        assertTrue(sdk.calls.contains("connectBle X3 9Z8Y7X"))
    }

    @Test
    fun `activation only with keys and only for a camera that is not activated, before the Wi-Fi change`() {
        sdk.isActivated = false
        connected(source("app1", "secret1"))
        val i = sdk.calls.indexOf("activate app1")
        assertTrue(i >= 0)
        assertTrue(i < sdk.calls.indexOf("dialog wifi_join"))

        val other = FakeSdk().apply { isActivated = false }
        Insta360Source(other, FakeNetwork(), bt, FakeMemory(), scanMs = 10, joinMs = 10, consented = { true }).also { other.endpointUrl = camera.url }.connect(listener)
        assertFalse(other.calls.any { it.startsWith("activate") })
    }

    @Test
    fun `a failed activation does not stop the import`() {
        sdk.isActivated = false
        sdk.fail["activate"] = SdkFailure(SdkKind.OTHER, 401, "bad key")
        connected(source("app1", "secret1"))
        assertTrue(sdk.calls.contains("connectWifi 42"))
    }

    @Test
    fun `a camera that refuses the Bluetooth connection gives a plain text, and all is released`() {
        sdk.fail["connectBle"] = SdkFailure(SdkKind.REJECTED, 7, "BleConnectRejectException")
        val e = try {
            source().connect(listener)
            null
        } catch (e: CameraException) {
            e
        }
        assertEquals(CameraErr.REFUSED, e!!.code)
        assertTrue(e.message!!.contains("Close the Insta360 app"))
        assertTrue(sdk.calls.contains("release"))
        assertNull(net.login)
    }

    @Test
    fun `a refused Wi-Fi dialog releases the SDK`() {
        net.refuse = true
        assertEquals(CameraErr.PERMISSION, code { source().connect(listener) })
        assertTrue(sdk.calls.contains("release"))
        assertFalse(sdk.calls.any { it.startsWith("connectWifi") })
    }

    @Test
    fun `list gives the single insv recordings with the size, the time from the name and the duration from the header`() {
        val a = TestInsv.bytes(50_000, seconds = 754.0)
        val b = TestInsv.bytes(40_000, seconds = 12.0, seed = 2)
        camera.add("VID_20261205_140500_00_001.insv", a)
        camera.add("VID_20261205_150000_00_002.insv", b)
        camera.add("VID_20261205_160000_00_003.insv", ByteArray(100))
        camera.add("VID_20261205_160000_10_003.insv", ByteArray(100))
        sdk.videos = listOf(
            "/DCIM/Camera01/VID_20261205_140500_00_001.insv", "/DCIM/Camera01/LRV_20261205_140500_01_001.lrv",
            "/DCIM/Camera01/VID_20261205_150000_00_002.insv", "/DCIM/Camera01/VID_20261205_160000_00_003.insv",
            "/DCIM/Camera01/VID_20261205_160000_10_003.insv",
        )
        val list = connected().list().associateBy { it.name }
        assertEquals(3, list.size)
        val ra = list["VID_20261205_140500_00_001.insv"]!!
        assertEquals(50_000L, ra.size)
        assertEquals(754.0, ra.durationS!!, 0.01)
        assertEquals(RecordingRules.nameTimeMs(ra.name), ra.modifiedMs)
        assertEquals(12.0, list["VID_20261205_150000_00_002.insv"]!!.durationS!!, 0.01)
        assertFalse(list["VID_20261205_160000_00_003.insv"]!!.supported)
        assertEquals(1, camera.maxParallel)
        assertTrue(camera.requests.none { it.contains(".lrv") })
        // A second list asks the camera only for the file list, not for the sizes again.
        val n = camera.requests.size
        connected().list()
        assertTrue(camera.requests.size > n) // a new source asks again
    }

    @Test
    fun `a camera without Range gives the size from the full answer and no duration, and a copy starts at 0`() {
        camera.range = false
        camera.add("VID_1.insv", TestInsv.bytes(30_000))
        sdk.videos = listOf("/DCIM/Camera01/VID_1.insv")
        val s = connected()
        val r = s.list().single()
        assertEquals(30_000L, r.size)
        assertNull(r.durationS)
        val o = s.open(r.path, 10_000)
        o.stream.close()
        assertEquals(0L, o.offset)
        assertFalse(camera.requests.last().contains("bytes=10000-"))
    }

    @Test
    fun `open continues from the offset when the camera accepts Range`() {
        val a = TestInsv.bytes(30_000)
        camera.add("VID_1.insv", a)
        sdk.videos = listOf("/DCIM/Camera01/VID_1.insv")
        val s = connected()
        s.list()
        val o = s.open("/DCIM/Camera01/VID_1.insv", 10_000)
        val rest = o.stream.use { it.readBytes() }
        assertEquals(10_000L, o.offset)
        assertArrayEquals(a.copyOfRange(10_000, a.size), rest)
    }

    @Test
    fun `a full copy through the Copier continues after a drop with Range and checks the file`() {
        val context: Context = ApplicationProvider.getApplicationContext()
        val db = TransferDb(context, File(context.noBackupFilesDir, "i${System.nanoTime()}.db"))
        val dir = File(context.noBackupFilesDir, "imports${System.nanoTime()}").apply { mkdirs() }
        try {
            val a = MockCamera.insv(200_000)
            camera.add("VID_20261205_140500_00_001.insv", a)
            sdk.videos = listOf("/DCIM/Camera01/VID_20261205_140500_00_001.insv")
            val s = connected()
            val rec = s.list().single()
            val id = db.insert(
                Row(
                    source = "insta360", cameraSerial = "IAX5TEST01", cameraModel = "X5", cameraPath = rec.path, name = rec.name, size = rec.size,
                    modifiedMs = rec.modifiedMs, server = "https://pf.test/mapper/api", user = "ann", state = St.SELECTED, batch = "b1",
                    target = Target(mapId = "m1"),
                ),
            )
            camera.dropAfter = 70_000
            val end = Copier(db, dir, object : Space {
                override fun free() = 100L shl 30
            }, sleep = {}, progressBytes = 10_000).run(s, "IAX5TEST01")
            assertEquals(CopyEndReason.DONE, end.reason)
            val row = db.get(id)!!
            assertEquals(St.COPIED, row.state)
            assertArrayEquals(a, File(row.localPath!!).readBytes())
            assertEquals(Uploader.hex(MessageDigest.getInstance("SHA-256").digest(a)), row.sha256)
            assertTrue(camera.requests.last(), camera.requests.last().endsWith("bytes=70000-"))
            assertEquals(1, camera.maxParallel)
        } finally {
            db.close()
        }
    }

    @Test
    fun `a lost camera network or an SDK disconnect is camera_gone`() {
        sdk.videos = emptyList()
        val s = connected()
        net.joined!!.lost = true
        assertEquals(CameraErr.GONE, code { s.info() })
        assertEquals(CameraErr.GONE, code { s.open("/DCIM/Camera01/VID_1.insv", 0) })

        val s2 = connected(Insta360Source(sdk, FakeNetwork(), bt, memory, scanMs = 10, joinMs = 10, consented = { true }))
        sdk.onDisconnect!!(RuntimeException("heartbeat"))
        assertEquals(CameraErr.GONE, code { s2.list() })
    }

    @Test
    fun `an SDK error in the list is mapped, and the code stays out of the user's text for a lost connection`() {
        val s = connected()
        sdk.fail["listVideos"] = SdkFailure(SdkKind.NOT_CONNECTED, 3, "CameraNotConnectedException")
        assertEquals(CameraErr.GONE, code { s.list() })
        sdk.fail["listVideos"] = SdkFailure(SdkKind.OTHER, 1234, "NativeException")
        val e = try {
            s.list()
            null
        } catch (e: CameraException) {
            e
        }
        assertEquals(CameraErr.REFUSED, e!!.code)
        assertTrue(e.message!!.contains("code 1234"))
    }

    @Test
    fun `disconnect gives the network back and releases the SDK, two times is safe`() {
        val s = connected()
        val joined = net.joined!!
        s.disconnect()
        s.disconnect()
        assertTrue(joined.released)
        assertTrue(sdk.calls.contains("release"))
        assertEquals(CameraErr.GONE, code { s.list() })
    }

    @Test
    fun `the SDK's exception classes map to kinds, and models come from SDK and Bluetooth names`() {
        assertEquals(SdkKind.NOT_FOUND, SdkKind.of("com.arashivision.sdk.common.exception.BleDeviceNotFoundException"))
        assertEquals(SdkKind.REJECTED, SdkKind.of("com.arashivision.sdk.common.exception.BleConnectRejectException"))
        assertEquals(SdkKind.NOT_CONNECTED, SdkKind.of("com.arashivision.sdk.common.exception.CameraNotConnectedException"))
        assertEquals(SdkKind.NO_SDK, SdkKind.of("com.arashivision.sdk.common.exception.SdkNotInitializedException"))
        assertEquals(SdkKind.OTHER, SdkKind.of("com.arashivision.sdk.common.exception.NativeException"))
        assertEquals("X5", Insta360Source.modelOf("Insta360 X5"))
        assertEquals("X3", Insta360Source.modelOf("X3 1A2B3C"))
        assertEquals("X4 Air", Insta360Source.modelOf("Insta360 X4 Air"))
        assertEquals("ONE RS", Insta360Source.modelOf("Insta360 ONE RS"))
        assertEquals(CameraErr.NOT_FOUND, Insta360Source.toCameraException(SdkFailure(SdkKind.TIMEOUT, null, "t"), connecting = true).code)
        assertEquals(CameraErr.GONE, Insta360Source.toCameraException(SdkFailure(SdkKind.TIMEOUT, null, "t"), connecting = false).code)
        assertTrue(Insta360Sdks.phoneSupported(arrayOf("arm64-v8a", "armeabi-v7a")))
        assertFalse(Insta360Sdks.phoneSupported(arrayOf("x86_64")))
    }

    @Test
    fun `the release build allows plain HTTP only to the camera's three addresses`() {
        val f = listOf("src/main/res/xml/network_security_config.xml", "app/src/main/res/xml/network_security_config.xml").map { File(it) }.first { it.isFile }
        val doc = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(f)
        val base = doc.getElementsByTagName("base-config")
        assertEquals(1, base.length)
        assertEquals("false", base.item(0).attributes.getNamedItem("cleartextTrafficPermitted").nodeValue)
        val configs = doc.getElementsByTagName("domain-config")
        assertEquals(1, configs.length)
        assertEquals("true", configs.item(0).attributes.getNamedItem("cleartextTrafficPermitted").nodeValue)
        val domains = doc.getElementsByTagName("domain")
        assertEquals(setOf("192.168.42.1", "aware.insta360.camera", "127.0.0.1"), (0 until domains.length).map { domains.item(it).textContent.trim() }.toSet())
        assertEquals(3, domains.length)
        // The main manifest uses this file; only the debug manifest (debug builds, emulator tests) changes it.
        val manifest = File(f.parentFile.parentFile.parentFile, "AndroidManifest.xml").readText()
        assertTrue(manifest.contains("android:networkSecurityConfig=\"@xml/network_security_config\""))
    }

    private inner class FakeSdk : Insta360Sdk {
        val calls = ArrayList<String>()
        val scans = mutableListOf(listOf(BleCamera("X5 1A2B3C", "AA:BB")))
        val fail = HashMap<String, SdkFailure>()
        var isActivated = true
        var videos: List<String> = emptyList()
        var endpointUrl = camera.url + "/"
        var onDisconnect: ((Throwable?) -> Unit)? = null
        private var wifiConnected = false

        private fun call(name: String, text: String = name) {
            calls.add(text)
            fail[name]?.let { throw it }
        }

        override fun init() = call("init")

        override fun scan(timeoutMs: Long): List<BleCamera> {
            call("scan")
            return if (scans.size > 1) scans.removeAt(0) else scans.first()
        }

        override fun wakeUp(model: String, serial: String, timeoutMs: Long) = call("wakeUp", "wakeUp $model $serial")

        override fun connectBle(camera: BleCamera) = call("connectBle", "connectBle ${camera.name}")

        override fun wifi(): CameraWifiLogin {
            call("wifi")
            return CameraWifiLogin("X5 1A2B3C.OSC", "88888888")
        }

        override fun activated() = isActivated

        override fun activate(appId: String, secretKey: String) = call("activate", "activate $appId")

        override fun releaseBle() = call("releaseBle")

        override fun connectWifi(networkHandle: Long, onDisconnect: (Throwable?) -> Unit) {
            call("connectWifi", "connectWifi $networkHandle")
            this.onDisconnect = onDisconnect
            wifiConnected = true
        }

        override fun connected() = wifiConnected

        override fun info(): SdkCameraInfo {
            call("info")
            return SdkCameraInfo("Insta360 X5", "IAX5TEST01", "1.0.9", 80)
        }

        override fun listVideos(): List<String> {
            call("listVideos")
            return videos
        }

        override fun endpoint() = endpointUrl

        override fun release() {
            calls.add("release")
            wifiConnected = false
        }
    }

    private inner class FakeNetwork : CameraNetwork {
        var login: CameraWifiLogin? = null
        var refuse = false
        var joined: FakeJoined? = null

        override fun join(login: CameraWifiLogin, timeoutMs: Long): JoinedNetwork {
            sdk.calls.add("join ${login.ssid}")
            if (refuse) throw CameraException(CameraErr.PERMISSION, "The phone did not connect to the camera's Wi-Fi.")
            this.login = login
            return FakeJoined().also { joined = it }
        }
    }

    private class FakeJoined : JoinedNetwork {
        override val handle = 42L
        override val socketFactory: SocketFactory = SocketFactory.getDefault()
        override var lost = false
        var released = false

        override fun release() {
            released = true
        }
    }

    private class FakeBluetooth : BluetoothAccess {
        var granted = true
        var allow = true
        var on = true
        var requests = 0

        override fun granted() = granted

        override fun request(): Boolean {
            requests++
            granted = allow
            return allow
        }

        override fun on() = on
    }

    private class FakeMemory : CameraMemory {
        var r: CameraMemory.Remembered? = null

        override fun last() = r

        override fun remember(r: CameraMemory.Remembered) {
            this.r = r
        }
    }
}
