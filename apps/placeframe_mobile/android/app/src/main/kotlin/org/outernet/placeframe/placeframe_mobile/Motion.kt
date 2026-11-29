package org.outernet.placeframe.placeframe_mobile

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel

// Raw accelerometer samples for the put-down detector (lib/motion.dart, task #288): about 25 Hz, sent in batches
// every 200 ms as {"s": [t_seconds, x, y, z, t, x, y, z, ...]} (m/s^2, device axes).
private const val SAMPLE_NS = 40_000_000L
private const val BATCH_MS = 200L

class Motion(context: Context) : EventChannel.StreamHandler, SensorEventListener {
    private val sensors = context.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private val batch = ArrayList<Double>()
    private var lastNs = 0L
    private val flush = object : Runnable {
        override fun run() {
            if (batch.isNotEmpty()) {
                sink?.success(mapOf("s" to ArrayList(batch)))
                batch.clear()
            }
            if (sink != null) main.postDelayed(this, BATCH_MS)
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
        batch.clear()
        sensors.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)?.let {
            sensors.registerListener(this, it, SensorManager.SENSOR_DELAY_GAME)
        }
        main.postDelayed(flush, BATCH_MS)
    }

    override fun onCancel(arguments: Any?) {
        sensors.unregisterListener(this)
        main.removeCallbacks(flush)
        sink = null
    }

    override fun onSensorChanged(e: SensorEvent) {
        if (e.timestamp - lastNs < SAMPLE_NS) return
        lastNs = e.timestamp
        batch.add(e.timestamp / 1e9); batch.add(e.values[0].toDouble()); batch.add(e.values[1].toDouble()); batch.add(e.values[2].toDouble())
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}
}
