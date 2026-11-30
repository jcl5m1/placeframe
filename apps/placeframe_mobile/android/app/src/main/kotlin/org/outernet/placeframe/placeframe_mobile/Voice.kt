package org.outernet.placeframe.placeframe_mobile

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.ToneGenerator
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.speech.RecognizerIntent
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.view.WindowManager
import android.view.accessibility.AccessibilityManager
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

// Spoken directions (task #43): text to speech on the navigation-guidance audio stream (other audio is ducked while
// it speaks), speech recognition through the system dialog (RecognizerIntent: works with TalkBack, no microphone
// permission in this app), vibration patterns, keep-screen-on, and whether a screen reader is on.
// Dart side: lib/voice.dart. Events to Dart: {"event": "start", "id": utterance id} when an utterance starts,
// {"event": "done", "id", "how": "done" | "cut" | "error"} when it ends or is cut.
class Voice(private val activity: Activity) : EventChannel.StreamHandler, TextToSpeech.OnInitListener {
    private var sink: EventChannel.EventSink? = null
    private val main = Handler(Looper.getMainLooper())
    private val audio = activity.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val attributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
        .setAudioAttributes(attributes)
        .build()
    private var tts: TextToSpeech? = null
    private var ready = false
    private var pendingListen: MethodChannel.Result? = null

    companion object {
        const val LISTEN_REQUEST = 4301
        const val LISTEN_SILENCE_MS = 2500L // silence before the recognizer ends the phrase
        const val LISTEN_MINIMUM_MS = 3000L
        const val CHIME_VOLUME = 80 // of 100
        const val CHIME_MS = 150
        const val CHIME_LEAD_MS = 250L // chime, then the dialog opens
    }

    init {
        tts = TextToSpeech(activity, this)
    }

    override fun onInit(status: Int) {
        val t = tts ?: return
        ready = status == TextToSpeech.SUCCESS
        if (!ready) return
        t.setAudioAttributes(attributes)
        val r = t.setLanguage(Locale.getDefault())
        if (r == TextToSpeech.LANG_MISSING_DATA || r == TextToSpeech.LANG_NOT_SUPPORTED) t.setLanguage(Locale.US)
        t.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
            override fun onStart(id: String?) {
                main.post { sink?.success(mapOf("event" to "start", "id" to id)) }
            }
            override fun onDone(id: String?) = finished(id, "done")
            @Deprecated("Deprecated in Java")
            override fun onError(id: String?) = finished(id, "error")
            override fun onStop(id: String?, interrupted: Boolean) = finished(id, "cut")
        })
    }

    // how: "done" (said in full), "cut" (stopped by a newer utterance or stop), "error".
    private fun finished(id: String?, how: String) {
        if (tts?.isSpeaking != true) audio.abandonAudioFocusRequest(focus)
        main.post { sink?.success(mapOf("event" to "done", "id" to id, "how" to how)) }
    }

    private var appVoice: android.speech.tts.Voice? = null
    private var altVoice: android.speech.tts.Voice? = null
    private var altChecked = false

    // An offline voice of the app voice's language other than the app's voice, or null.
    private fun guideVoice(t: TextToSpeech): android.speech.tts.Voice? {
        if (altChecked) return altVoice
        altChecked = true
        val base = appVoice ?: return null
        altVoice = try {
            t.voices?.filter { it.locale == base.locale && it.name != base.name && !it.isNetworkConnectionRequired &&
                !it.features.contains(TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED) }
                ?.sortedBy { it.name }?.firstOrNull()
        } catch (e: Exception) {
            null
        }
        return altVoice
    }

    private var duplexPending: MethodChannel.Result? = null
    private val duplex = Duplex(activity, { tts?.isSpeaking == true }) {
        tts?.stop()
        sink?.success(mapOf("event" to "barge"))
    }

    private val barge = BargeIn(activity) {
        tts?.stop()
        sink?.success(mapOf("event" to "barge"))
    }

    // The speech dialog is open (MainActivity keeps AR running meanwhile).
    val listening: Boolean get() = pendingListen != null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "speak" -> {
                val t = tts
                if (t == null || !ready) return result.success(false)
                val text = call.argument<String>("text") ?: ""
                val id = call.argument<String>("id") ?: ""
                t.setSpeechRate((call.argument<Double>("rate") ?: 1.0).toFloat())
                // The work item guide: its own pitch and, when the phone has one, another voice of the same language.
                t.setPitch((call.argument<Double>("pitch") ?: 1.0).toFloat())
                val alt = call.argument<Boolean>("alt_voice") == true
                if (appVoice == null) appVoice = t.voice
                val want = if (alt) guideVoice(t) ?: appVoice else appVoice
                if (want != null && want != t.voice) t.voice = want
                audio.requestAudioFocus(focus)
                val mode = if (call.argument<Boolean>("flush") == true) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD
                val params = Bundle().apply { putString(TextToSpeech.Engine.KEY_PARAM_UTTERANCE_ID, id) }
                result.success(t.speak(text, mode, params, id) == TextToSpeech.SUCCESS)
            }
            "ttsInfo" -> {
                // The engine and voice that speak (Settings > Text-to-speech), for the log and the emulator tests.
                val t = tts
                if (t == null || !ready) return result.success(mapOf("ready" to false))
                result.success(mapOf(
                    "ready" to true,
                    "engine" to (t.defaultEngine ?: ""),
                    "engines" to t.engines.map { it.name },
                    "voice" to (t.voice?.name ?: ""),
                    "locale" to (t.voice?.locale?.toLanguageTag() ?: ""),
                    "network" to (t.voice?.isNetworkConnectionRequired ?: false),
                    "quality" to (t.voice?.quality ?: 0),
                ))
            }
            "stop" -> {
                tts?.stop()
                audio.abandonAudioFocusRequest(focus)
                result.success(null)
            }
            "vibrate" -> {
                val pattern = (call.argument<List<Int>>("pattern") ?: listOf(0, 80)).map { it.toLong() }.toLongArray()
                vibrator()?.vibrate(VibrationEffect.createWaveform(pattern, -1))
                result.success(null)
            }
            "keepScreenOn" -> {
                if (call.argument<Boolean>("on") == true) {
                    activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                } else {
                    activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
                result.success(null)
            }
            "screenReader" -> {
                val am = activity.getSystemService(Context.ACCESSIBILITY_SERVICE) as AccessibilityManager
                result.success(am.isEnabled && am.isTouchExplorationEnabled)
            }
            "listenDuplex" -> {
                // The microphone opens now, while the app says the question (Duplex.kt). Null: not possible here
                // (no microphone permission or no recognizer): the app uses the speech dialog after the question.
                if (!duplex.available || !barge.allowed) return result.success(null)
                barge.stop()
                duplex.stop() // an older question ends (its result: nothing heard)
                duplexPending?.success(emptyList<String>())
                duplexPending = result
                duplex.start(call.argument<String>("echo") ?: "", (call.argument<Int>("timeout_ms") ?: 12000).toLong()) { texts ->
                    val r = duplexPending
                    duplexPending = null
                    r?.success(texts)
                }
            }
            "stopDuplex" -> {
                duplex.stop()
                result.success(null)
            }
            "bargeIn" -> {
                // Listen for the user's voice over the app's speech (BargeIn.kt), or stop listening.
                if (call.argument<Boolean>("on") == true) result.success(barge.start()) else {
                    barge.stop()
                    result.success(true)
                }
            }
            "listen" -> {
                barge.stop() // the speech dialog needs the microphone
                // The system speech dialog; the result comes back in onActivityResult.
                pendingListen?.success(null)
                pendingListen = result
                val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                    putExtra(RecognizerIntent.EXTRA_PROMPT, call.argument<String>("prompt") ?: "Where to?")
                    putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 5)
                    // Wait longer before the end of speech (user note 11-29: it stopped listening too soon). The
                    // recognizer may ignore these hints; they are the documented way to ask for it.
                    putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, LISTEN_SILENCE_MS)
                    putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, LISTEN_SILENCE_MS)
                    putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_MINIMUM_LENGTH_MILLIS, LISTEN_MINIMUM_MS)
                }
                // A chime says the microphone opens (user note 11-29); the dialog opens after it, so the chime is
                // not heard by the microphone.
                chime(ToneGenerator.TONE_PROP_BEEP)
                Handler(Looper.getMainLooper()).postDelayed({
                    try {
                        activity.startActivityForResult(intent, LISTEN_REQUEST)
                    } catch (e: Exception) {
                        pendingListen = null
                        result.error("no_recognizer", "No speech recognition on this phone", null)
                    }
                }, CHIME_LEAD_MS)
            }
            else -> result.notImplemented()
        }
    }

    // All recognized phrases, best first; empty when cancelled.
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != LISTEN_REQUEST) return false
        val r = pendingListen ?: return true
        pendingListen = null
        chime(ToneGenerator.TONE_PROP_ACK) // the microphone closed
        val texts = if (resultCode == Activity.RESULT_OK) {
            data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS) ?: arrayListOf()
        } else arrayListOf<String>()
        r.success(texts)
        return true
    }

    private fun chime(tone: Int) {
        try {
            val g = ToneGenerator(AudioManager.STREAM_MUSIC, CHIME_VOLUME)
            g.startTone(tone, CHIME_MS)
            Handler(Looper.getMainLooper()).postDelayed({ g.release() }, CHIME_MS + 200L)
        } catch (e: RuntimeException) {
            // No tone generator (rare): the dialog still opens.
        }
    }

    private fun vibrator(): Vibrator? = if (Build.VERSION.SDK_INT >= 31) {
        (activity.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager).defaultVibrator
    } else {
        @Suppress("DEPRECATION")
        activity.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    fun shutdown() {
        barge.stop()
        duplex.shutdown()
        tts?.shutdown()
        tts = null
    }
}
