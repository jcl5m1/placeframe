package org.outernet.placeframe.placeframe_mobile

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.util.Log
import kotlin.math.sqrt

// Barge-in (user, device test destination-suggest 11-29): while the app asks a question, makes suggestions or says
// "Where am I?", the microphone listens (VOICE_COMMUNICATION source, with the echo canceller and noise suppressor
// when the phone has them) for the user's voice over the app's own speech. Voice = the level more than SPEECH_RATIO
// above the running level of the app's speech for SPEECH_FRAMES frames of 20 ms. Then [onSpeech] runs once (the app
// stops speaking and opens the speech dialog). Nothing is recorded or sent: only the level of each frame is used.
private const val RATE = 16000
private const val FRAME = 320 // 20 ms
private const val SPEECH_RATIO = 3.0 // about +10 dB over the running level
private const val MIN_RMS = 400.0 // of 32768, about -38 dBFS: below this it is not a voice near the phone
private const val SPEECH_FRAMES = 12 // 240 ms
private const val WARMUP_FRAMES = 10 // 200 ms to learn the level of the app's own speech

class BargeIn(private val activity: Activity, private val onSpeech: () -> Unit) {
    @Volatile private var running = false
    private var thread: Thread? = null

    val allowed: Boolean
        get() = activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    fun start(): Boolean {
        if (running) return true
        if (!allowed) return false
        running = true
        thread = Thread({ loop() }, "placeframe-barge-in").also { it.start() }
        return true
    }

    fun stop() {
        running = false
        thread = null
    }

    private fun loop() {
        var rec: AudioRecord? = null
        var aec: AcousticEchoCanceler? = null
        var ns: NoiseSuppressor? = null
        try {
            val min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
            @Suppress("MissingPermission")
            val r = AudioRecord(MediaRecorder.AudioSource.VOICE_COMMUNICATION, RATE, AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT, maxOf(min, FRAME * 8))
            rec = r
            if (AcousticEchoCanceler.isAvailable()) aec = AcousticEchoCanceler.create(r.audioSessionId)?.also { it.enabled = true }
            if (NoiseSuppressor.isAvailable()) ns = NoiseSuppressor.create(r.audioSessionId)?.also { it.enabled = true }
            r.startRecording()
            val buf = ShortArray(FRAME)
            var level = 0.0
            var frames = 0
            var loud = 0
            while (running) {
                val n = r.read(buf, 0, FRAME)
                if (n <= 0) continue
                var sum = 0.0
                for (i in 0 until n) sum += buf[i].toDouble() * buf[i]
                val rms = sqrt(sum / n)
                frames++
                if (frames <= WARMUP_FRAMES) {
                    level = if (frames == 1) rms else level * 0.7 + rms * 0.3
                    continue
                }
                if (rms > MIN_RMS && rms > level * SPEECH_RATIO) {
                    loud++
                    if (loud >= SPEECH_FRAMES) {
                        running = false
                        activity.runOnUiThread { onSpeech() }
                        break
                    }
                } else {
                    loud = 0
                    level = level * 0.95 + rms * 0.05 // the running level of the app's speech and the room
                }
            }
        } catch (e: Exception) {
            Log.w("PF", "barge-in: ${e.message}")
        } finally {
            try { rec?.stop() } catch (_: Exception) {}
            rec?.release()
            aec?.release()
            ns?.release()
        }
    }
}
