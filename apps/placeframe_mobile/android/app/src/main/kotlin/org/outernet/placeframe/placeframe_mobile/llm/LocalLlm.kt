package org.outernet.placeframe.placeframe_mobile.llm

import android.app.ActivityManager
import android.content.Context
import android.os.Debug
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.os.SystemClock
import android.util.Log
import com.google.ai.edge.litertlm.Backend
import com.google.ai.edge.litertlm.Contents
import com.google.ai.edge.litertlm.Conversation
import com.google.ai.edge.litertlm.ConversationConfig
import com.google.ai.edge.litertlm.Engine
import com.google.ai.edge.litertlm.EngineConfig
import com.google.ai.edge.litertlm.ExperimentalApi
import com.google.ai.edge.litertlm.ExperimentalFlags
import com.google.ai.edge.litertlm.LogSeverity
import com.google.ai.edge.litertlm.OpenApiTool
import com.google.ai.edge.litertlm.ResponseFormat
import com.google.ai.edge.litertlm.SamplerConfig
import com.google.ai.edge.litertlm.ThinkingConfig
import com.google.ai.edge.litertlm.tool
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong
import org.json.JSONArray
import org.json.JSONObject

// The on-device language model of voice understanding (work item #573, design docs/voice_llm_design.md of
// placeframe-insta360, sections 4, 12): LiteRT-LM with one model file (Gemma 4 E2B), on the GPU, CPU with 4 threads
// when the GPU does not load. Method channel 'placeframe/llm':
//   load {path, device: gpu|cpu, threads}         -> {device, load_ms}   (GPU failure: CPU; both fail: error)
//   prepare {system, mode: json|tools, schema, tools} -> {prepare_ms}  the fixed part of every request
//   route {text, timeout_ms}                      -> {raw, calls, ms, ttft_ms, prefill_tokens, decode_tokens,
//                                                     prepared, cancelled, error}
//   cancel, unload, status, memory, free_bytes {path}
// Event channel 'placeframe/llm/events': {type: unloaded, why} and the download events (ModelDownload.kt).
//
// Rules from the phone benchmark (section 12):
//  - Prepared conversation: after load, after prepare and after each request, the next conversation is made in idle
//    time with the system text in the model's cache (prefillPrefaceOnInit). A request reads only the context and
//    the user text: 1.4 s against 3.7 s with a new conversation. One conversation for one request; never
//    Conversation.clone on the GPU (each request was slower than the one before).
//  - One thread does all model work, so load, prepare, route and unload never run at the same time.
//  - The model is unloaded when Android says memory is low (onTrimMemory), when free memory falls below
//    [minFreeBytes], when the app is in the background for [backgroundUnloadMs], and on 'unload'.
class LocalLlm(private val context: Context) : EventChannel.StreamHandler {
    private val worker = Executors.newSingleThreadExecutor { r -> Thread(r, "pf-llm").apply { priority = Thread.NORM_PRIORITY - 1 } }
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null

    // Only the worker thread changes these (except [current], which cancel() reads).
    private var engine: Engine? = null
    private var enginePath = ""
    private var engineDevice = ""
    private var loadMs = 0L
    private var config: ConversationConfig? = null
    private var mode = "json"
    private var schema = ""
    private var next: Conversation? = null // the prepared conversation for the next request
    private var lastPrepareMs = 0L
    @Volatile private var current: Conversation? = null // the conversation of the running request
    @Volatile private var cancelled = false
    @Volatile var loaded = false
        private set
    private val generation = AtomicLong() // a new value at each unload: a queued prepare of an old engine does nothing

    init {
        instance = this
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
        pendingBench?.let { events?.success(it) }
        pendingBench = null
    }

    // The test run of a query file (adb: am start ... --es voice_bench <job file>), for the screen's test runner.
    private var pendingBench: Map<String, Any?>? = null

    // hold: an adb run on a locked phone (the app is then 'in the background'): no background unload for 45 min.
    // The low-memory unload stays.
    fun bench(job: String, label: String, hold: Boolean = false) {
        if (hold) benchHoldUntil = System.currentTimeMillis() + 45 * 60_000L
        val e = mapOf("type" to "bench", "job" to job, "label" to label)
        if (sink == null) pendingBench = e else emit(e)
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    fun emit(event: Map<String, Any?>) = main.post { sink?.success(event) }

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "load" -> work(result) {
                load(call.argument<String>("path")!!, call.argument<String>("device") ?: "gpu", call.argument<Int>("threads") ?: 4)
            }
            "prepare" -> work(result) {
                prepare(call.argument<String>("system")!!, call.argument<String>("mode") ?: "json", call.argument<String>("schema") ?: "",
                    call.argument<String>("tools") ?: "[]")
            }
            "route" -> work(result) { route(call.argument<String>("text")!!, (call.argument<Int>("timeout_ms") ?: 4000).toLong()) }
            "cancel" -> {
                cancel()
                result.success(null)
            }
            "unload" -> work(result) {
                unloadNow(call.argument<String>("why") ?: "app")
                mapOf("ok" to true)
            }
            "idle" -> work(result) {
                prepareNext()
                status()
            }
            "status" -> result.success(status())
            "memory" -> result.success(memory())
            "free_bytes" -> result.success(freeBytes(File(call.argument<String>("path") ?: context.filesDir.path)))
            else -> ModelDownload.handle(context, call, result)
        }
    }

    // Runs [block] on the model thread and answers on the main thread.
    private fun work(result: MethodChannel.Result, block: () -> Any?) {
        worker.execute {
            try {
                val v = block()
                main.post { result.success(v) }
            } catch (e: Throwable) {
                Log.w(TAG, "llm: ${e.javaClass.simpleName}: ${e.message}")
                main.post { result.error("llm", "${e.javaClass.simpleName}: ${e.message}", null) }
            }
        }
    }

    @OptIn(ExperimentalApi::class)
    private fun load(path: String, device: String, threads: Int): Map<String, Any?> {
        if (engine != null && enginePath == path && (engineDevice == device || device == "gpu")) {
            return mapOf("device" to engineDevice, "load_ms" to loadMs, "already" to true)
        }
        unloadNow("reload")
        if (!File(path).isFile) throw IllegalStateException("no model file")
        Engine.setNativeMinLogSeverity(LogSeverity.ERROR)
        ExperimentalFlags.enableBenchmark = true // the time to the first token and the token counts of each request
        val cache = File(context.noBackupFilesDir, "llm_cache").apply { mkdirs() }
        val t0 = SystemClock.elapsedRealtime()
        var used = device
        val e = try {
            make(path, if (device == "gpu") Backend.GPU() else Backend.CPU(threadCount = threads), cache)
        } catch (err: Throwable) {
            if (device != "gpu") throw err
            Log.w(TAG, "llm: GPU load failed (${err.message}); CPU with $threads threads")
            used = "cpu"
            make(path, Backend.CPU(threadCount = threads), cache)
        }
        engine = e
        enginePath = path
        engineDevice = used
        loadMs = SystemClock.elapsedRealtime() - t0
        loaded = true
        Log.i(TAG, "llm: loaded on $used in $loadMs ms")
        if (config != null) prepareNext()
        return mapOf("device" to used, "load_ms" to loadMs, "already" to false)
    }

    private fun make(path: String, backend: Backend, cache: File): Engine {
        val e = Engine(EngineConfig(modelPath = path, backend = backend, maxNumTokens = 4096, cacheDir = cache.absolutePath))
        try {
            e.initialize()
        } catch (t: Throwable) {
            try { e.close() } catch (_: Throwable) {}
            throw t
        }
        return e
    }

    private class NoTool(val d: String) : OpenApiTool {
        override fun getToolDescriptionJsonString() = d
        override fun execute(paramsJsonString: String) = "{}"
    }

    // The fixed part of each request. mode json: one JSON object {"calls": [...]} constrained by [schema]; mode tools:
    // the runtime's native tool calls ([toolsJson]: [{name, description, parameters}]).
    private fun prepare(system: String, mode: String, schema: String, toolsJson: String): Map<String, Any?> {
        this.mode = mode
        this.schema = schema
        val tools = JSONArray(toolsJson)
        config = ConversationConfig(
            systemInstruction = Contents.of(system),
            tools = if (mode == "tools") (0 until tools.length()).map { tool(NoTool(tools.getJSONObject(it).toString())) } else listOf(),
            samplerConfig = SamplerConfig(topK = 1, topP = 1.0, temperature = 0.0, seed = 1),
            automaticToolCalling = false,
            maxOutputToken = 160,
            thinkingConfig = ThinkingConfig(enableThinking = false, thinkingTokenBudget = 0),
            enableResponseFormat = mode == "json",
            prefillPrefaceOnInit = true,
        )
        closeNext()
        if (engine != null) prepareNext()
        return mapOf("prepare_ms" to lastPrepareMs, "loaded" to (engine != null))
    }

    // Makes the conversation for the next request (on the model thread, in idle time).
    private fun prepareNext() {
        val e = engine ?: return
        val c = config ?: return
        if (next != null) return
        val t0 = SystemClock.elapsedRealtime()
        try {
            next = e.createConversation(c)
            lastPrepareMs = SystemClock.elapsedRealtime() - t0
        } catch (t: Throwable) {
            Log.w(TAG, "llm: prepare failed: ${t.message}")
        }
    }

    private fun closeNext() {
        try { next?.close() } catch (_: Throwable) {}
        next = null
    }

    @OptIn(ExperimentalApi::class)
    private fun route(text: String, timeoutMs: Long): Map<String, Any?> {
        val e = engine ?: return mapOf("error" to "not_loaded")
        val c = config ?: return mapOf("error" to "not_prepared")
        val t0 = SystemClock.elapsedRealtime()
        val wasPrepared = next != null
        val conv = next ?: e.createConversation(c)
        next = null
        val out = HashMap<String, Any?>()
        out["prepared"] = wasPrepared
        out["prepare_ms"] = lastPrepareMs
        out["device"] = engineDevice
        out["load_ms"] = loadMs
        cancelled = false
        current = conv
        val timer = Runnable { cancel() }
        main.postDelayed(timer, maxOf(1L, timeoutMs - (SystemClock.elapsedRealtime() - t0)))
        try {
            val m = if (mode == "json") conv.sendMessage(text, responseFormat = ResponseFormat.json(schema)) else conv.sendMessage(text)
            out["raw"] = m.contents.toString()
            val calls = JSONArray()
            for (tc in m.toolCalls) calls.put(JSONObject().put("name", tc.name).put("arguments", JSONObject(tc.arguments)))
            out["calls"] = calls.toString()
            try {
                val b = conv.getBenchmarkInfo()
                out["ttft_ms"] = (b.timeToFirstTokenInSecond * 1000).toLong()
                out["prefill_tokens"] = b.lastPrefillTokenCount
                out["decode_tokens"] = b.lastDecodeTokenCount
                out["decode_tps"] = b.lastDecodeTokensPerSecond
            } catch (_: Throwable) {}
        } catch (t: Throwable) {
            // A tool call that the runtime cannot parse comes here (mode tools), with the model's text in the message.
            out["error"] = if (cancelled) "cancelled" else "exception"
            out["raw"] = (t.message ?: "").take(400)
        } finally {
            main.removeCallbacks(timer)
            current = null
            try { conv.close() } catch (_: Throwable) {}
        }
        out["cancelled"] = cancelled
        out["ms"] = SystemClock.elapsedRealtime() - t0
        // The next conversation, in idle time (queued after this answer).
        val gen = generation.get()
        worker.execute { if (generation.get() == gen) prepareNext() }
        return out
    }

    fun cancel() {
        val c = current ?: return
        cancelled = true
        try { c.cancelProcess() } catch (_: Throwable) {}
    }

    // Frees the model's memory. A running request is cancelled first.
    private fun unloadNow(why: String) {
        generation.incrementAndGet()
        closeNext()
        val e = engine ?: return
        engine = null
        loaded = false
        try { e.close() } catch (t: Throwable) { Log.w(TAG, "llm: close: ${t.message}") }
        Log.i(TAG, "llm: unloaded ($why)")
        emit(mapOf("type" to "unloaded", "why" to why))
    }

    // From any thread: cancel the request and unload on the model thread.
    fun unload(why: String) {
        if (!loaded) return
        cancel()
        worker.execute { unloadNow(why) }
    }

    fun status(): Map<String, Any?> = mapOf("loaded" to loaded, "device" to engineDevice, "path" to enginePath, "load_ms" to loadMs,
        "prepared" to (next != null), "prepare_ms" to lastPrepareMs, "mode" to mode)

    fun memory(): Map<String, Any?> {
        val am = context.getSystemService(ActivityManager::class.java)
        val mi = ActivityManager.MemoryInfo().also { am.getMemoryInfo(it) }
        val pm = context.getSystemService(android.os.PowerManager::class.java)
        return mapOf("thermal" to pm.currentThermalStatus, "pss_kb" to Debug.getPss(), "avail_bytes" to mi.availMem, "low" to mi.lowMemory, "threshold_bytes" to mi.threshold,
            "total_bytes" to mi.totalMem)
    }

    // ------------------------------------------------------------------------------------- memory and life cycle

    private var watch: Runnable? = null
    private var backgroundUnload: Runnable? = null

    // Android's memory signal (Activity.onTrimMemory). Levels: RUNNING_LOW 10, RUNNING_CRITICAL 15, UI_HIDDEN 20 and
    // up. The app in front: unload at RUNNING_LOW and above, but not at UI_HIDDEN (the speech dialog can hide the UI
    // for a moment: onStop decides that).
    fun onTrimMemory(level: Int) {
        if (level == 20) return
        if (level >= 10) unload("trim_memory_$level")
    }

    // The app went to the background: unload after [backgroundUnloadMs] unless it comes back.
    private var benchHoldUntil = 0L

    fun onStop() {
        if (System.currentTimeMillis() < benchHoldUntil) return
        val r = Runnable { unload("background") }
        backgroundUnload = r
        main.postDelayed(r, backgroundUnloadMs)
    }

    fun onStart() {
        backgroundUnload?.let { main.removeCallbacks(it) }
        backgroundUnload = null
    }

    // Every 5 s while the model is loaded: when the phone's free memory is below [minFreeBytes] (or Android says
    // memory is low), unload, so Android does not stop other apps.
    fun startWatch() {
        if (watch != null) return
        val r = object : Runnable {
            override fun run() {
                if (loaded) {
                    val m = memory()
                    val avail = m["avail_bytes"] as Long
                    if (avail < minFreeBytes || m["low"] == true) unload("low_memory_${avail / 1_000_000}MB")
                }
                main.postDelayed(this, 5000)
            }
        }
        watch = r
        main.postDelayed(r, 5000)
    }

    fun shutdown() {
        watch?.let { main.removeCallbacks(it) }
        unload("shutdown")
        worker.shutdown()
    }

    companion object {
        const val TAG = "PFLlm"
        @Volatile var instance: LocalLlm? = null
        var minFreeBytes = 300L * 1024 * 1024
        const val backgroundUnloadMs = 30_000L

        fun freeBytes(dir: File): Long {
            var d: File? = dir
            while (d != null && !d.exists()) d = d.parentFile
            return StatFs((d ?: File("/")).path).availableBytes
        }
    }
}
