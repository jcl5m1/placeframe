package org.outernet.placeframe.placeframe_mobile

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import io.flutter.plugin.common.EventChannel
import kotlin.math.abs
import kotlin.math.sqrt

// Put down or picked up (task #288), from the accelerometer: "still" when the phone lies flat (gravity along the
// screen normal) and the acceleration changes by less than STILL_DEV for STILL_MS; "moving" again when it changes by
// more than MOVE_DEV or the phone is no longer flat. Only the changes are sent: {"still": true|false}.
private const val STILL_DEV = 0.15 // m/s^2, deviation of |a| from its mean over the window
private const val MOVE_DEV = 0.6
private const val FLAT = 0.9 // |a_z| / |a|
private const val STILL_MS = 3000L
private const val WINDOW_MS = 1000L

class Motion(context: Context) : EventChannel.StreamHandler, SensorEventListener {
    private val sensors = context.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    private var sink: EventChannel.EventSink? = null
    private val samples = ArrayDeque<Pair<Long, Double>>()
    private var quietSince = 0L
    private var still = false

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
        still = false
        quietSince = 0L
        samples.clear()
        sensors.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)?.let {
            sensors.registerListener(this, it, SensorManager.SENSOR_DELAY_UI)
        }
    }

    override fun onCancel(arguments: Any?) {
        sensors.unregisterListener(this)
        sink = null
    }

    override fun onSensorChanged(e: SensorEvent) {
        val now = e.timestamp / 1_000_000L
        val (x, y, z) = Triple(e.values[0].toDouble(), e.values[1].toDouble(), e.values[2].toDouble())
        val g = sqrt(x * x + y * y + z * z)
        samples.addLast(now to g)
        while (samples.isNotEmpty() && now - samples.first().first > WINDOW_MS) samples.removeFirst()
        val mean = samples.sumOf { it.second } / samples.size
        val dev = samples.maxOf { abs(it.second - mean) }
        val flat = g > 1e-3 && abs(z) / g >= FLAT
        if (!still) {
            if (flat && dev < STILL_DEV) {
                if (quietSince == 0L) quietSince = now
                if (now - quietSince >= STILL_MS) send(true)
            } else {
                quietSince = 0L
            }
        } else if (dev > MOVE_DEV || !flat) {
            quietSince = 0L
            send(false)
        }
    }

    private fun send(s: Boolean) {
        still = s
        sink?.success(mapOf("still" to s))
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}
}
