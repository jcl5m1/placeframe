// The on-device back end of voice understanding (work item #573): a language model file (Gemma 4 E2B) on the
// phone, run by LiteRT-LM in the Kotlin plugin llm/LocalLlm.kt (method channel 'placeframe/llm'), and the model
// download from the Placeframe server (llm/ModelDownload.kt).
//
// The cloud model is the default back end. The model on the phone is optional: it answers offline and when the
// cloud does not answer in time. The user turns it on in Settings: the app checks the free space first, then asks
// for approval with the space it uses (the file plus working space), and the download runs only on Wi-Fi. Without
// the model, offline requests go to the string matcher.
//
// The prompt is the same as the harness's and the server's (research/voice_llm/harness.py system_text, mode json):
// the rules, the tool list and the examples of assets/voice/. The fixed part is in the model's cache before the
// user speaks (a prepared conversation); a request sends only the context lines and the user's text.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'sim.dart';
import 'voice_llm.dart';
import 'voice_tools.dart';

// ------------------------------------------------------------------------------------------------ the prompt

// The system text of mode json or tools, byte-equal to the harness's system_text (prompt v2).
String voiceSystemText(VoiceAssets a, String mode) {
  final examples = [for (final e in a.examples) (e['user'] as String, e['calls'] as List)];
  if (mode == 'json') {
    return '${a.rules}\nAnswer with JSON only: {"calls": [{"tool": name, ...arguments}]}, one or two calls.\nTools:\n'
        '${toolListText(a.tools)}\nExamples:\n'
        '${[for (final (u, c) in examples) 'User: $u\n${pyJson({'calls': c})}'].join('\n')}';
  }
  String show(Map c) => '${c['tool']}(${[for (final e in c.entries) if (e.key != 'tool') '${e.key}=${pyJson(e.value)}'].join(', ')})';
  return '${a.rules}\nAlways answer with a tool call, never with plain text.\nExamples:\n'
      '${[for (final (u, c) in examples) 'User: $u -> ${[for (final x in c) show(x as Map)].join(' then ')}'].join('\n')}';
}

String toolListText(ToolSet tools) => [
      for (final t in tools.tools)
        '- ${t.name}(${[
          for (final e in t.parameters.entries)
            e.key + (e.value['enum'] is List ? ': one of ${(e.value['enum'] as List).join('|')}' : '')
        ].join(', ')}): ${t.description}'
    ].join('\n');

// The JSON Schema of the answer in mode json: {"calls": [one or two tool objects]}.
Map<String, Object?> voiceJsonSchema(ToolSet tools, {int maxCalls = 2}) => {
      'type': 'object',
      'properties': {
        'calls': {
          'type': 'array',
          'items': {
            'anyOf': [
              for (final t in tools.tools)
                {
                  'type': 'object',
                  'properties': {
                    'tool': {'type': 'string', 'enum': [t.name]},
                    ...t.parameters,
                  },
                  'required': ['tool', ...t.required],
                  'additionalProperties': false,
                }
            ]
          },
          'minItems': 1,
          'maxItems': maxCalls,
        }
      },
      'required': ['calls'],
      'additionalProperties': false,
    };

// The tools of mode tools, as LiteRT-LM's OpenApiTool takes them: {name, description, parameters}.
List<Map<String, Object?>> voiceToolDefs(ToolSet tools) => [
      for (final t in tools.tools)
        {
          'name': t.name,
          'description': t.description,
          'parameters': {'type': 'object', 'properties': t.parameters, 'required': t.required},
        }
    ];

// Python's json.dumps with its default settings (", " and ": " between items, \uXXXX for each non-ASCII
// character), so the examples in the system text are the same bytes as in the harness.
String pyJson(Object? v) {
  if (v == null) return 'null';
  if (v is bool || v is num) return '$v';
  if (v is String) {
    final b = StringBuffer('"');
    for (final c in v.codeUnits) {
      b.write(switch (c) {
        0x22 => r'\"',
        0x5c => r'\\',
        0x0a => r'\n',
        0x0d => r'\r',
        0x09 => r'\t',
        0x08 => r'\b',
        0x0c => r'\f',
        _ when c < 0x20 || c > 0x7e => '\\u${c.toRadixString(16).padLeft(4, '0')}',
        _ => String.fromCharCode(c),
      });
    }
    b.write('"');
    return b.toString();
  }
  if (v is List) return '[${v.map(pyJson).join(', ')}]';
  if (v is Map) return '{${[for (final e in v.entries) '${pyJson('${e.key}')}: ${pyJson(e.value)}'].join(', ')}}';
  return pyJson('$v');
}

// The calls of an answer in mode json: the first {...} of the text, {"calls": [...]} or one call object.
List<ToolCall> parseJsonCalls(String text) {
  final a = text.indexOf('{'), b = text.lastIndexOf('}');
  if (a < 0 || b < a) return const [];
  Object? j;
  try {
    j = jsonDecode(text.substring(a, b + 1));
  } catch (_) {
    return const [];
  }
  if (j is! Map<String, dynamic>) return const [];
  final calls = j['calls'] is List ? j['calls'] as List : (j['tool'] is String ? [j] : const []);
  return [for (final c in calls) if (c is Map<String, dynamic> && c['tool'] is String) ToolCall.fromJson(c)];
}

// ------------------------------------------------------------------------------------------------ the plugin

// The Kotlin plugin, behind an interface so tests use a fake.
abstract class LocalLlmPlatform {
  Future<Map<String, Object?>> load(String path, {String device = 'gpu', int threads = 4});
  Future<Map<String, Object?>> prepare({required String system, required String mode, String schema = '', String tools = '[]'});
  Future<Map<String, Object?>> route(String text, {required int timeoutMs});
  Future<void> cancel();
  Future<void> idle(); // waits until the model thread is idle (the next conversation is prepared)
  Future<void> unload(String why);
  Future<Map<String, Object?>> memory();
  Future<int> freeBytes(String path);
  Future<String> modelDir();
  Future<void> download({required String url, required String file, required String sha256, required int bytes});
  Future<void> cancelDownload();
  Future<Map<String, Object?>> downloadState(String file);
  Future<void> deleteModel();
  Stream<Map<String, Object?>> get events; // {type: unloaded|download|download_done|download_failed|bench, ...}
}

class MethodChannelLlm implements LocalLlmPlatform {
  static const _ch = MethodChannel('placeframe/llm');
  static const _ev = EventChannel('placeframe/llm/events');
  Stream<Map<String, Object?>>? _events;

  Future<Map<String, Object?>> _map(String m, [Map<String, Object?>? a]) async =>
      ((await _ch.invokeMethod<Map>(m, a)) ?? const {}).cast<String, Object?>();

  @override
  Future<Map<String, Object?>> load(String path, {String device = 'gpu', int threads = 4}) =>
      _map('load', {'path': path, 'device': device, 'threads': threads});
  @override
  Future<Map<String, Object?>> prepare({required String system, required String mode, String schema = '', String tools = '[]'}) =>
      _map('prepare', {'system': system, 'mode': mode, 'schema': schema, 'tools': tools});
  @override
  Future<Map<String, Object?>> route(String text, {required int timeoutMs}) =>
      _map('route', {'text': text, 'timeout_ms': timeoutMs});
  @override
  Future<void> cancel() => _ch.invokeMethod('cancel');
  @override
  Future<void> idle() => _ch.invokeMethod('idle');
  @override
  Future<void> unload(String why) => _ch.invokeMethod('unload', {'why': why});
  @override
  Future<Map<String, Object?>> memory() => _map('memory');
  @override
  Future<int> freeBytes(String path) async => (await _ch.invokeMethod<int>('free_bytes', {'path': path})) ?? 0;
  @override
  Future<String> modelDir() async => (await _ch.invokeMethod<String>('model_dir')) ?? '';
  @override
  Future<void> download({required String url, required String file, required String sha256, required int bytes}) =>
      _ch.invokeMethod('download', {'url': url, 'file': file, 'sha256': sha256, 'bytes': bytes});
  @override
  Future<void> cancelDownload() => _ch.invokeMethod('download_cancel');
  @override
  Future<Map<String, Object?>> downloadState(String file) => _map('download_state', {'file': file});
  @override
  Future<void> deleteModel() => _ch.invokeMethod('delete_model');
  @override
  Stream<Map<String, Object?>> get events =>
      _events ??= _ev.receiveBroadcastStream().map((e) => (e as Map).cast<String, Object?>()).asBroadcastStream();
}

// ------------------------------------------------------------------------------------------------ the back end

enum LocalState { none, loading, ready, failed }

// The back end 'litert:<model id>'. ready() is false until the model is loaded and the conversation prepared; a
// ready() call starts the load in the background (the first GPU load of a model takes about 35 s, later 3 to 5 s),
// and the string matcher answers until then. Android's memory signal unloads the model (the plugin says
// 'unloaded'); the next ready() loads it again.
class LiteRtBackend implements LlmBackend {
  LiteRtBackend({required this.platform, required this.assets, required this.modelPath, this.modelId = 'gemma-4-e2b',
      String Function()? device, String Function()? mode})
      : device = device ?? (() => 'gpu'),
        mode = mode ?? (() => 'json') {
    _sub = platform.events.listen((e) {
      if (e['type'] == 'unloaded') {
        state = LocalState.none;
        Sim.event({'ev': 'llm_unloaded', 'backend': id, 'why': e['why']});
      }
    }, onError: (_) {});
  }

  final LocalLlmPlatform platform;
  final VoiceAssets assets;
  final String? Function() modelPath; // null: no model file on the phone (or the feature is off)
  final String modelId;
  final String Function() device; // gpu (default) or cpu
  final String Function() mode; // json (default) or tools (a test setting)
  StreamSubscription<Map<String, Object?>>? _sub;

  LocalState state = LocalState.none;
  Future<void>? _loading;
  String usedDevice = '', lastError = '';
  int loadMs = 0, prepareMs = 0;
  String _preparedMode = '';

  @override
  String get id => 'litert:$modelId';
  @override
  bool get offline => true;

  @override
  Future<bool> ready() async {
    if (state == LocalState.ready && _preparedMode == mode()) return true;
    unawaited(warmUp());
    return false;
  }

  // Loads the model and prepares the conversation, once; later calls wait for the same work.
  Future<void> warmUp() {
    if (state == LocalState.ready && _preparedMode == mode()) return Future.value();
    final path = modelPath();
    if (path == null) return Future.value();
    return _loading ??= _load(path).whenComplete(() => _loading = null);
  }

  Future<void> _load(String path) async {
    state = LocalState.loading;
    try {
      final l = await platform.load(path, device: device());
      usedDevice = '${l['device']}';
      loadMs = (l['load_ms'] as num?)?.toInt() ?? 0;
      final m = mode();
      final p = await platform.prepare(
          system: voiceSystemText(assets, m),
          mode: m,
          schema: m == 'json' ? jsonEncode(voiceJsonSchema(assets.tools)) : '',
          tools: m == 'tools' ? jsonEncode(voiceToolDefs(assets.tools)) : '[]');
      prepareMs = (p['prepare_ms'] as num?)?.toInt() ?? 0;
      _preparedMode = m;
      state = LocalState.ready;
      Sim.event({'ev': 'llm_loaded', 'backend': id, 'device': usedDevice, 'load_ms': loadMs, 'prepare_ms': prepareMs});
    } catch (e) {
      lastError = '$e';
      state = LocalState.failed;
      Sim.event({'ev': 'llm_load_failed', 'backend': id, 'error': lastError});
    }
  }

  Future<void> unload(String why) async {
    state = LocalState.none;
    try {
      await platform.unload(why);
    } catch (_) {}
  }

  @override
  Future<LlmReply> route(LlmRequest request, {required Duration timeout}) async {
    final sw = Stopwatch()..start();
    if (state != LocalState.ready) return LlmReply(const [], backendId: id, error: 'not_ready');
    final r = await routeText('${request.context}\nUser: ${request.userText}', timeout: timeout);
    final info = {
      'device': usedDevice,
      'model': modelId,
      'load_ms': loadMs,
      'prepare_ms': r['prepare_ms'] ?? prepareMs,
      'request_ms': r['ms'],
      'ttft_ms': r['ttft_ms'],
      'prepared': r['prepared'],
    };
    final err = r['error'] as String?;
    if (err != null) {
      return LlmReply(const [], backendId: id, millis: sw.elapsedMilliseconds, raw: '${r['raw'] ?? ''}',
          error: err == 'cancelled' ? 'timeout' : err, info: info);
    }
    final raw = '${r['raw'] ?? ''}';
    final calls = mode() == 'json' ? parseJsonCalls(raw) : _toolCalls('${r['calls'] ?? '[]'}');
    return LlmReply(calls, backendId: id, millis: sw.elapsedMilliseconds, raw: raw, info: info);
  }

  // One request of the given text (context lines and "User: ..."); the plugin's answer map. At the time limit the
  // request is cancelled (the plugin cancels it too) and the answer has error 'cancelled'.
  Future<Map<String, Object?>> routeText(String text, {required Duration timeout}) async {
    try {
      return await platform
          .route(text, timeoutMs: timeout.inMilliseconds)
          .timeout(timeout + const Duration(milliseconds: 300), onTimeout: () {
        unawaited(platform.cancel());
        return {'error': 'cancelled'};
      });
    } on PlatformException catch (e) {
      return {'error': 'exception', 'raw': e.message ?? ''};
    }
  }

  static List<ToolCall> _toolCalls(String json) {
    try {
      return [for (final c in jsonDecode(json) as List) ToolCall.fromJson(c as Map<String, dynamic>)];
    } catch (_) {
      return const [];
    }
  }

  void dispose() => _sub?.cancel();
}

// ------------------------------------------------------------------------------------------------ the download

class VoiceModelInfo {
  const VoiceModelInfo({required this.id, required this.file, required this.bytes, required this.sha256, required this.url,
      this.mode = 'json', this.promptVersion = ''});

  factory VoiceModelInfo.fromJson(Map<String, dynamic> j) => VoiceModelInfo(
      id: j['id'] as String,
      file: j['file'] as String,
      bytes: (j['bytes'] as num).toInt(),
      sha256: j['sha256'] as String,
      url: j['url'] as String,
      mode: (j['mode'] as String?) ?? 'json',
      promptVersion: (j['prompt_version'] as String?) ?? '');

  final String id, file, sha256, url, mode, promptVersion;
  final int bytes;

  Map<String, Object?> toJson() =>
      {'id': id, 'file': file, 'bytes': bytes, 'sha256': sha256, 'url': url, 'mode': mode, 'prompt_version': promptVersion};
}

// The space check before the download: the model file plus [ModelSpace.working] bytes of working space.
class ModelSpace {
  const ModelSpace(this.need, this.free);
  static const working = 1000000000; // the runtime's GPU cache and working files
  final int need, free;
  bool get ok => free >= need;
}

String gb(int bytes) => (bytes / 1e9).toStringAsFixed(1);

enum ModelDownloadState { none, waiting, running, done, failed }

// The state of the model on the phone and the download. The settings it keeps (VoiceModelStore): the feature on or
// off, and the chosen model of the server's manifest.
abstract class VoiceModelStore {
  bool get enabled;
  set enabled(bool v);
  String get modelJson; // VoiceModelInfo as JSON; empty: none chosen
  set modelJson(String v);
}

class VoiceModelManager extends ChangeNotifier {
  VoiceModelManager({required this.platform, required this.store, required this.mapperUrl, required this.headers,
      http.Client? client})
      : _client = client ?? http.Client() {
    _sub = platform.events.listen(_event, onError: (_) {});
  }

  final LocalLlmPlatform platform;
  final VoiceModelStore store;
  final String Function() mapperUrl; // {map updater}/api ('' : no server)
  final Future<Map<String, String>> Function() headers; // the sign-in token
  final http.Client _client;
  StreamSubscription<Map<String, Object?>>? _sub;

  ModelDownloadState state = ModelDownloadState.none;
  int doneBytes = 0;
  String? error;
  String _dir = '';

  VoiceModelInfo? get model {
    final j = store.modelJson;
    if (j.isEmpty) return null;
    try {
      return VoiceModelInfo.fromJson(jsonDecode(j) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  // The model file when the feature is on and the file is complete; else null.
  String? get modelPath {
    final m = model;
    if (!store.enabled || m == null || state != ModelDownloadState.done || _dir.isEmpty) return null;
    return '$_dir/${m.file}';
  }

  // Reads the state from the plugin (at the start and when Settings opens).
  Future<void> refresh() async {
    try {
      _dir = await platform.modelDir();
      final m = model;
      if (m == null) {
        state = ModelDownloadState.none;
      } else {
        final s = await platform.downloadState(m.file);
        state = ModelDownloadState.values.firstWhere((v) => v.name == s['state'], orElse: () => ModelDownloadState.none);
        doneBytes = (s['done_bytes'] as num?)?.toInt() ?? 0;
        error = s['error'] as String?;
      }
    } catch (_) {}
    notifyListeners();
  }

  // The default model of the server's manifest (GET {map updater}/api/voice/models).
  Future<VoiceModelInfo> fetchManifest() async {
    final base = mapperUrl();
    if (base.isEmpty) throw const VoiceModelProblem('No Placeframe server is set.');
    final r = await _client.get(Uri.parse('$base/voice/models'), headers: await headers()).timeout(const Duration(seconds: 15));
    if (r.statusCode == 401) throw const VoiceModelProblem('Sign in first.');
    if (r.statusCode != 200) throw VoiceModelProblem('The server did not give the model list (HTTP ${r.statusCode}).');
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    final models = [for (final m in j['models'] as List) VoiceModelInfo.fromJson(m as Map<String, dynamic>)];
    final m = models.where((m) => m.id == j['default']).firstOrNull ?? models.firstOrNull;
    if (m == null) throw const VoiceModelProblem('The server has no voice model.');
    return m;
  }

  Future<ModelSpace> checkSpace(VoiceModelInfo m) async {
    final dir = _dir.isEmpty ? _dir = await platform.modelDir() : _dir;
    final free = await platform.freeBytes(dir);
    final have = m.id == model?.id ? doneBytes : 0;
    return ModelSpace(m.bytes - have + ModelSpace.working, free);
  }

  // The user approved: the feature is on, and the download waits for Wi-Fi. Not enough space: a VoiceModelProblem
  // with a message for the user, and no download.
  Future<void> startDownload(VoiceModelInfo m, {required bool approved}) async {
    if (!approved) return;
    final s = await checkSpace(m);
    if (!s.ok) throw VoiceModelProblem(spaceText(m, s));
    store.modelJson = jsonEncode(m.toJson());
    store.enabled = true;
    await platform.download(url: '${mapperUrl()}/voice/${m.url}', file: m.file, sha256: m.sha256, bytes: m.bytes);
    state = ModelDownloadState.waiting;
    error = null;
    notifyListeners();
  }

  // At the app start: a download that was approved and is not complete goes on (WorkManager keeps it, this only
  // asks again after a failed try). The feature off: nothing.
  Future<void> resume() async {
    await refresh();
    final m = model;
    if (!store.enabled || m == null || state == ModelDownloadState.done) return;
    if (state == ModelDownloadState.none || state == ModelDownloadState.failed && error != 'sha256_mismatch') {
      final s = await checkSpace(m);
      if (!s.ok) return;
      await platform.download(url: '${mapperUrl()}/voice/${m.url}', file: m.file, sha256: m.sha256, bytes: m.bytes);
      state = ModelDownloadState.waiting;
      notifyListeners();
    }
  }

  // Off: the download stops, the model unloads and the file is deleted.
  Future<void> delete() async {
    store.enabled = false;
    await platform.deleteModel();
    state = ModelDownloadState.none;
    doneBytes = 0;
    error = null;
    notifyListeners();
  }

  static String spaceText(VoiceModelInfo m, ModelSpace s) =>
      'Not enough free space on this phone. The voice model needs ${gb(s.need)} GB: the file is ${gb(m.bytes)} GB, '
      'and it needs ${gb(ModelSpace.working)} GB of working space. Free now: ${gb(s.free)} GB.';

  static String approvalText(VoiceModelInfo m, ModelSpace s) =>
      'The voice model lets the app understand free speech without a connection. It uses ${gb(s.need)} GB on this '
      'phone: the file is ${gb(m.bytes)} GB, and it needs ${gb(ModelSpace.working)} GB of working space. Free now: '
      '${gb(s.free)} GB. It downloads from the Placeframe server only on Wi-Fi. While it runs, it uses about 2.5 GB '
      'of memory.';

  String get stateText => switch (state) {
        ModelDownloadState.none => 'Not on this phone.',
        ModelDownloadState.waiting => 'Waits for Wi-Fi${doneBytes > 0 ? ' (${gb(doneBytes)} of ${gb(model?.bytes ?? 0)} GB)' : ''}.',
        ModelDownloadState.running => 'Downloading: ${gb(doneBytes)} of ${gb(model?.bytes ?? 0)} GB.',
        ModelDownloadState.done => store.enabled ? 'On this phone (${gb(model?.bytes ?? 0)} GB).' : 'On this phone, not used.',
        ModelDownloadState.failed => 'The download failed (${error ?? 'error'}). Try again or delete it.',
      };

  void _event(Map<String, Object?> e) {
    switch (e['type']) {
      case 'download':
        state = ModelDownloadState.running;
        doneBytes = (e['done_bytes'] as num?)?.toInt() ?? doneBytes;
      case 'download_done':
        state = ModelDownloadState.done;
        doneBytes = model?.bytes ?? doneBytes;
      case 'download_failed':
        state = ModelDownloadState.failed;
        error = e['error'] as String?;
      default:
        return;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }
}

class VoiceModelProblem implements Exception {
  const VoiceModelProblem(this.message);
  final String message;
  @override
  String toString() => message;
}

// ------------------------------------------------------------------------------------------------ the phone test

// The test run of a query set on the phone (adb: am start ... --es voice_bench <file> --es label <name>; the file is
// research/voice_llm/queries.json, pushed to the app's external files folder). Each case goes through
// LiteRtBackend.route() with the app's own context lines (VoiceContext). The result file
// (<external files>/<label>.json) has the format of research/voice_llm/phone_bench (tools/score.py reads it).
Future<File> runVoiceBench(LiteRtBackend b, File queries, Directory out, String label,
    {Duration timeout = const Duration(seconds: 30), int limit = 0}) async {
  final q = jsonDecode(await queries.readAsString()) as Map<String, dynamic>;
  final map = q['map'] as Map<String, dynamic>;
  final states = q['states'] as Map<String, dynamic>;
  var cases = (q['cases'] as List).cast<Map<String, dynamic>>();
  if (limit > 0) cases = cases.take(limit).toList();
  final mem0 = await b.platform.memory();
  debugPrint('PF: voice bench ${cases.length} cases; loading');
  final t0 = Stopwatch()..start();
  await b.warmUp();
  final load = t0.elapsedMilliseconds;
  debugPrint('PF: voice bench loaded in $load ms');
  final rows = <Map<String, Object?>>[];
  var peakPss = 0, leastAvail = 1 << 62, thermal = (mem0['thermal'] as num?)?.toInt() ?? 0;
  final run = Stopwatch()..start();
  for (final (i, c) in cases.indexed) {
    final st = states[c['state'] ?? 'idle'] as Map<String, dynamic>;
    final pending = '${st['pending_question'] ?? ''}';
    final ctx = VoiceContext(
        rooms: (map['rooms'] as List).cast<String>(),
        points: (map['points'] as List).cast<String>(),
        localized: st['localized'] == true,
        navigatingTo: st['navigating_to'] as String?,
        pendingQuestion: pending.isEmpty ? null : pending);
    // The next conversation is prepared in idle time after each request: wait for it, as a user does between two
    // requests, so each request starts with the prompt in the cache.
    await b.platform.idle();
    if (i % 10 == 0) debugPrint('PF: voice bench case $i');
    final r = await b.route(
        LlmRequest(promptVersion: b.assets.promptVersion, toolsVersion: b.assets.tools.version, context: ctx.text,
            userText: c['text'] as String),
        timeout: timeout);
    final row = <String, Object?>{
      'id': c['id'],
      'pass': 0,
      'at_s': run.elapsedMilliseconds / 1000,
      'ms': r.info['request_ms'] ?? r.millis,
      'send_ms': r.info['request_ms'] ?? r.millis,
      'app_ms': r.millis,
      'raw': r.raw,
      'tool_calls': [for (final x in r.calls) {'name': x.name, 'arguments': x.args}],
      'prepared': r.info['prepared'],
      'prepare_ms': r.info['prepare_ms'],
      if (r.info['ttft_ms'] != null) 'ttft_s': (r.info['ttft_ms'] as num) / 1000,
      if (r.error != null) 'error': r.error,
    };
    if (i % 5 == 0) {
      final m = await b.platform.memory();
      final pss = (m['pss_kb'] as num?)?.toInt() ?? 0, avail = (m['avail_bytes'] as num?)?.toInt() ?? 0;
      row['pss_kb'] = pss;
      row['avail_mb'] = avail ~/ 1000000;
      if (pss > peakPss) peakPss = pss;
      if (avail > 0 && avail < leastAvail) leastAvail = avail;
      thermal = (m['thermal'] as num?)?.toInt() ?? thermal;
    }
    row['thermal'] = thermal;
    rows.add(row);
  }
  final mem1 = await b.platform.memory();
  final res = {
    'label': label,
    'model': b.modelId,
    'device': b.usedDevice,
    'mode': b.mode(),
    'reuse': 'prepared',
    'path': 'app LiteRtBackend.route',
    'load_s': b.loadMs / 1000,
    'warm_up_s': load / 1000,
    'prepare_s': b.prepareMs / 1000,
    'thermal_start': mem0['thermal'] ?? 0,
    'thermal_end': mem1['thermal'] ?? 0,
    'pss_start_kb': mem0['pss_kb'],
    'pss_end_kb': mem1['pss_kb'],
    'peak_pss_kb': peakPss,
    'least_avail_mb': leastAvail == 1 << 62 ? null : leastAvail ~/ 1000000,
    'run_s': run.elapsedMilliseconds / 1000,
    'rows': rows,
  };
  final f = File('${out.path}/$label.json');
  await f.writeAsString(const JsonEncoder.withIndent(' ').convert(res));
  return f;
}
