package org.outernet.placeframe.placeframe_mobile

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer

// Duplex listening (user, device test barge-in 11-29): the microphone opens when the app starts a question, not after
// it, so the user can answer or interrupt at once. The app's own speech is not taken as an answer: while the app
// speaks, a recognized text whose words run along the question's words is its echo; it is ignored, and listening
// starts again. A text that is not the echo stops the app's speech at once ([onBarge]); the final text, without a
// leading echo of three or more of the question's words, is the answer ([finish], best first; empty: nothing heard
// by [deadlineMs]).
class Duplex(private val activity: Activity, private val speaking: () -> Boolean, private val onBarge: () -> Unit) {
    private val main = Handler(Looper.getMainLooper())
    private var sr: SpeechRecognizer? = null
    private var echo: List<String> = emptyList()
    private var deadline = 0L
    private var barged = false
    private var done: ((List<String>) -> Unit)? = null

    val available: Boolean get() = SpeechRecognizer.isRecognitionAvailable(activity)

    fun start(echoText: String, timeoutMs: Long, finish: (List<String>) -> Unit) {
        stop()
        echo = words(echoText)
        deadline = System.currentTimeMillis() + timeoutMs
        barged = false
        done = finish
        val r = sr ?: SpeechRecognizer.createSpeechRecognizer(activity).also { sr = it }
        r.setRecognitionListener(listener)
        listen()
    }

    fun stop() {
        val d = done
        done = null
        try { sr?.cancel() } catch (_: Exception) {}
        d?.invoke(emptyList())
    }

    fun shutdown() {
        stop()
        sr?.destroy()
        sr = null
    }

    private fun listen() {
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 5)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 2500L)
        }
        try {
            sr?.startListening(intent)
        } catch (e: Exception) {
            finish(emptyList())
        }
    }

    private fun finish(texts: List<String>) {
        val d = done ?: return
        done = null
        d(texts)
    }

    private fun again() {
        if (done == null) return
        if (System.currentTimeMillis() > deadline) return finish(emptyList())
        main.postDelayed({ if (done != null) listen() }, 100)
    }

    private val listener = object : RecognitionListener {
        override fun onPartialResults(b: Bundle?) {
            val t = b?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull() ?: return
            if (!barged && t.isNotBlank() && !isEcho(t)) {
                barged = true
                onBarge()
            }
        }

        override fun onResults(b: Bundle?) {
            val all = b?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION) ?: arrayListOf()
            val answers = all.map { stripEcho(it) }.filter { it.isNotBlank() && !(speaking() && isEcho(it)) }
            if (answers.isEmpty()) again() else finish(answers)
        }

        override fun onError(error: Int) {
            when (error) {
                SpeechRecognizer.ERROR_NO_MATCH, SpeechRecognizer.ERROR_SPEECH_TIMEOUT,
                SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> again()
                else -> finish(emptyList())
            }
        }

        override fun onReadyForSpeech(params: Bundle?) {}
        override fun onBeginningOfSpeech() {}
        override fun onRmsChanged(rmsdB: Float) {}
        override fun onBufferReceived(buffer: ByteArray?) {}
        override fun onEndOfSpeech() {}
        override fun onEvent(eventType: Int, params: Bundle?) {}
    }

    // The words of t run along the question (each in order, at most one not in it): the app's own voice.
    private fun isEcho(t: String): Boolean {
        val w = words(t)
        if (w.isEmpty() || echo.isEmpty()) return w.isEmpty()
        var i = 0
        var miss = 0
        for (x in w) {
            val k = echo.subList(i, echo.size).indexOf(x)
            if (k < 0) miss++ else i += k + 1
        }
        return miss <= if (w.size >= 4) 1 else 0
    }

    // A leading run of three or more words of the question, in order, is its echo: take it off.
    private fun stripEcho(t: String): String {
        val w = words(t)
        var n = 0
        var i = 0
        while (n < w.size) {
            val k = echo.subList(i, echo.size).indexOf(w[n])
            if (k < 0) break
            i += k + 1
            n++
        }
        return if (n >= 3) w.drop(n).joinToString(" ") else t
    }

    private fun words(s: String): List<String> =
        s.lowercase().replace(Regex("[^\\p{L}\\p{N}' ]"), " ").split(Regex("\\s+")).filter { it.isNotEmpty() }
}
