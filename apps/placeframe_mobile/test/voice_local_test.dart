// #573: the on-device back end with a fake plugin: the prompt equals the harness's, load and prepare, the time
// limit, unload and reload, and the model download rules (feature off, space check, approval, a wrong file).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:placeframe_mobile/voice_llm.dart';
import 'package:placeframe_mobile/voice_local.dart';
import 'package:placeframe_mobile/voice_tools.dart';

import 'voice_rig.dart';

class FakePlatform implements LocalLlmPlatform {
  final calls = <String>[];
  final events_ = StreamController<Map<String, Object?>>.broadcast();
  String answer = '{"calls": [{"tool": "navigate_to", "place": "kitchen"}]}';
  Duration delay = Duration.zero;
  String loadDevice = 'gpu';
  Object? loadError;
  int free = 50000000000;
  Map<String, Object?> dlState = {'state': 'none', 'done_bytes': 0};
  final downloads = <Map<String, Object?>>[];
  String? system, schema;

  @override
  Stream<Map<String, Object?>> get events => events_.stream;
  @override
  Future<Map<String, Object?>> load(String path, {String device = 'gpu', int threads = 4}) async {
    calls.add('load $path $device');
    if (loadError != null) throw loadError!;
    return {'device': loadDevice, 'load_ms': 3200};
  }

  @override
  Future<Map<String, Object?>> prepare({required String system, required String mode, String schema = '', String tools = '[]'}) async {
    calls.add('prepare $mode');
    this.system = system;
    this.schema = schema;
    return {'prepare_ms': 2100};
  }

  @override
  Future<Map<String, Object?>> route(String text, {required int timeoutMs}) async {
    calls.add('route');
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    return {'raw': answer, 'ms': 1400, 'ttft_ms': 230, 'prepared': true, 'prepare_ms': 2100};
  }

  @override
  Future<void> cancel() async => calls.add('cancel');
  @override
  Future<void> idle() async {}
  @override
  Future<void> unload(String why) async => calls.add('unload $why');
  @override
  Future<Map<String, Object?>> memory() async => {'pss_kb': 1000, 'avail_bytes': 2000000000, 'thermal': 0};
  @override
  Future<int> freeBytes(String path) async => free;
  @override
  Future<String> modelDir() async => '/data/models';
  @override
  Future<void> download({required String url, required String file, required String sha256, required int bytes}) async =>
      downloads.add({'url': url, 'file': file, 'sha256': sha256, 'bytes': bytes});
  @override
  Future<void> cancelDownload() async => calls.add('download_cancel');
  @override
  Future<Map<String, Object?>> downloadState(String file) async => dlState;
  @override
  Future<void> deleteModel() async => calls.add('delete');
}

class MemStore implements VoiceModelStore {
  @override
  bool enabled = false;
  @override
  String modelJson = '';
}

final e2b = {
  'id': 'gemma-4-e2b',
  'file': 'gemma-4-E2B-it.litertlm',
  'bytes': 2588147712,
  'sha256': 'ab' * 32,
  'url': 'models/gemma-4-e2b/file',
  'mode': 'json',
  'prompt_version': 'v2',
};

VoiceModelManager manager(FakePlatform p, MemStore s) => VoiceModelManager(
    platform: p,
    store: s,
    mapperUrl: () => 'https://pf.invalid/mapper/api',
    headers: () async => {'Authorization': 'Bearer t'},
    client: MockClient((r) async => r.url.path.endsWith('/voice/models')
        ? http.Response(jsonEncode({'default': 'gemma-4-e2b', 'models': [e2b]}), 200)
        : http.Response('', 404)));

void main() {
  final assets = loadAssets();

  group('#573 the prompt of the phone equals the harness prompt', () {
    test('system text, mode json and mode tools: byte-equal to harness.py system_text', () {
      expect(voiceSystemText(assets, 'json'), File('test/fixtures/voice/system_json_v2.txt').readAsStringSync());
      expect(voiceSystemText(assets, 'tools'), File('test/fixtures/voice/system_tools_v2.txt').readAsStringSync());
    });

    test('JSON schema: equal to harness.py to_json_schema', () {
      expect(jsonDecode(jsonEncode(voiceJsonSchema(assets.tools))),
          jsonDecode(File('test/fixtures/voice/schema_v2.json').readAsStringSync()));
    });

    test('pyJson writes as Python json.dumps', () {
      expect(pyJson({'calls': [{'tool': 'a', 'x': ['b', 'ü'], 'n': 2}]}),
          r'{"calls": [{"tool": "a", "x": ["b", "\u00fc"], "n": 2}]}');
    });

    test('parseJsonCalls: one or two calls, broken text gives none', () {
      expect(parseJsonCalls('{"calls": [{"tool": "stop_navigation"}, {"tool": "where_am_i"}]}').map((c) => c.name),
          ['stop_navigation', 'where_am_i']);
      expect(parseJsonCalls('{"tool": "help"}').single.name, 'help');
      expect(parseJsonCalls('{"calls": [{"tool": '), isEmpty);
      expect(parseJsonCalls('no json'), isEmpty);
    });
  });

  group('#573 LiteRtBackend', () {
    test('not ready until loaded and prepared; ready() starts the load once', () async {
      final p = FakePlatform();
      final b = LiteRtBackend(platform: p, assets: assets, modelPath: () => '/m/e2b.litertlm');
      expect(await b.ready(), isFalse);
      expect(await b.ready(), isFalse);
      await b.warmUp();
      expect(await b.ready(), isTrue);
      expect(p.calls.where((c) => c.startsWith('load')), ['load /m/e2b.litertlm gpu']);
      expect(p.calls, contains('prepare json'));
      expect(p.system, File('test/fixtures/voice/system_json_v2.txt').readAsStringSync());
      final r = await b.route(
          LlmRequest(promptVersion: 'v2', toolsVersion: assets.tools.version, context: 'Places: rooms: kitchen.', userText: 'kitchen please'),
          timeout: const Duration(seconds: 4));
      expect(r.error, isNull);
      expect(r.calls.single.toJson(), {'tool': 'navigate_to', 'place': 'kitchen'});
      expect(r.backendId, 'litert:gemma-4-e2b');
      expect(r.info['device'], 'gpu');
      expect(r.info['load_ms'], 3200);
      expect(r.info['prepare_ms'], 2100);
      expect(r.info['request_ms'], 1400);
    });

    test('no model file (feature off or not downloaded): never loads', () async {
      final p = FakePlatform();
      final b = LiteRtBackend(platform: p, assets: assets, modelPath: () => null);
      expect(await b.ready(), isFalse);
      await b.warmUp();
      expect(p.calls, isEmpty);
    });

    test('the plugin loaded on the CPU after a GPU failure: the device in the log is cpu', () async {
      final p = FakePlatform()..loadDevice = 'cpu';
      final b = LiteRtBackend(platform: p, assets: assets, modelPath: () => '/m');
      await b.warmUp();
      expect(b.usedDevice, 'cpu');
      expect(b.state, LocalState.ready);
    });

    test('a load failure on both: not ready, no exception', () async {
      final p = FakePlatform()..loadError = Exception('no GPU, no CPU');
      final b = LiteRtBackend(platform: p, assets: assets, modelPath: () => '/m');
      await b.warmUp();
      expect(b.state, LocalState.failed);
      expect(await b.ready(), isFalse);
    });

    test('Android unloaded the model (onTrimMemory): not ready, the next ready() loads it again', () async {
      final p = FakePlatform();
      final b = LiteRtBackend(platform: p, assets: assets, modelPath: () => '/m');
      await b.warmUp();
      p.events_.add({'type': 'unloaded', 'why': 'trim_memory_15'});
      await Future<void>.delayed(Duration.zero);
      expect(await b.ready(), isFalse);
      await b.warmUp();
      expect(await b.ready(), isTrue);
      expect(p.calls.where((c) => c.startsWith('load')).length, 2);
    });
  });

  group('#573 in the router', () {
    testWidgets('policy device: the model on the phone answers', (tester) async {
      final r = await makeRig(tester);
      final p = FakePlatform();
      final b = LiteRtBackend(platform: p, assets: assets, modelPath: () => '/m');
      await tester.runAsync(() async {
        await b.warmUp();
        await r.commands(fallback: b, policy: VoicePolicy.device).run(r.context, ['I am hungry']);
      });
      expect(r.voice.spoken.last, contains('kitchen')); // the code rules confirm an inferred place first
      final e = r.ev('llm_route').single;
      expect((e['backend'], e['fallback']), ('litert:gemma-4-e2b', false));
      expect((e['info'] as Map)['device'], 'gpu');
    });

    testWidgets('cloud offline: the model on the phone answers', (tester) async {
      final r = await makeRig(tester);
      final p = FakePlatform();
      final b = LiteRtBackend(platform: p, assets: assets, modelPath: () => '/m');
      final cloud = FakeLlmBackend((_) => const [ToolCall('help')], id: 'cloud', offline: false)..error = const SocketException('offline');
      await tester.runAsync(() async {
        await b.warmUp();
        await r.commands(backend: cloud, fallback: b).run(r.context, ['I am hungry']);
      });
      expect(r.ev('llm_route').single['backend'], 'litert:gemma-4-e2b');
      expect(r.ev('llm_route').single['fallback'], isFalse);
    });

    testWidgets('a request cut at the time limit: the string matcher answers and the request is cancelled', (tester) async {
      final r = await makeRig(tester);
      final p = FakePlatform()..delay = const Duration(milliseconds: 800);
      final b = LiteRtBackend(platform: p, assets: assets, modelPath: () => '/m');
      await tester.runAsync(() async {
        await b.warmUp();
        await r.commands(fallback: b, policy: VoicePolicy.device, timeout: const Duration(milliseconds: 200))
            .run(r.context, ['take me to the kitchen']);
        await Future<void>.delayed(const Duration(milliseconds: 700));
      });
      expect(r.voice.spoken, contains('Starting directions to the kitchen.'));
      final e = r.ev('llm_route').single;
      expect((e['error'], e['fallback']), ('timeout', true));
      expect(p.calls, contains('cancel'));
    });

    testWidgets('the model not loaded yet (or unloaded): the string matcher answers and the load starts', (tester) async {
      final r = await makeRig(tester);
      final p = FakePlatform();
      final b = LiteRtBackend(platform: p, assets: assets, modelPath: () => '/m');
      await tester.runAsync(() => r.commands(fallback: b, policy: VoicePolicy.device).run(r.context, ['take me to the kitchen']));
      expect(r.voice.spoken, contains('Starting directions to the kitchen.'));
      expect(r.ev('llm_route').single['error'], 'not_ready');
      expect(p.calls.first, startsWith('load'));
      expect(p.calls, isNot(contains('route')));
    });
  });

  group('#573 the model download', () {
    test('the feature off: no download at the app start', () async {
      final p = FakePlatform();
      final s = MemStore()..modelJson = jsonEncode(e2b);
      await manager(p, s).resume();
      expect(p.downloads, isEmpty);
    });

    test('the user does not approve: no download, the feature stays off', () async {
      final p = FakePlatform();
      final s = MemStore();
      final m = manager(p, s);
      await m.startDownload(await m.fetchManifest(), approved: false);
      expect(p.downloads, isEmpty);
      expect(s.enabled, isFalse);
    });

    test('not enough space: a clear message, no download', () async {
      final p = FakePlatform()..free = 3000000000;
      final s = MemStore();
      final m = manager(p, s);
      final info = await m.fetchManifest();
      final space = await m.checkSpace(info);
      expect(space.ok, isFalse);
      expect(space.need, 2588147712 + ModelSpace.working);
      await expectLater(m.startDownload(info, approved: true), throwsA(isA<VoiceModelProblem>().having((e) => e.message,
          'message', 'Not enough free space on this phone. The voice model needs 3.6 GB: the file is 2.6 GB, and it needs '
              '1.0 GB of working space. Free now: 3.0 GB.')));
      expect(p.downloads, isEmpty);
      expect(s.enabled, isFalse);
    });

    test('approved with space: the feature is on, the download of the manifest file starts (Wi-Fi rule in Kotlin)', () async {
      final p = FakePlatform();
      final s = MemStore();
      final m = manager(p, s);
      final info = await m.fetchManifest();
      expect(VoiceModelManager.approvalText(info, await m.checkSpace(info)), contains('uses 3.6 GB on this phone'));
      await m.startDownload(info, approved: true);
      expect(s.enabled, isTrue);
      expect(p.downloads.single, {
        'url': 'https://pf.invalid/mapper/api/voice/models/gemma-4-e2b/file',
        'file': 'gemma-4-E2B-it.litertlm',
        'sha256': 'ab' * 32,
        'bytes': 2588147712,
      });
      expect(m.state, ModelDownloadState.waiting);
      expect(m.modelPath, isNull); // not complete yet
    });

    test('a cut download goes on at the app start; a wrong SHA-256 does not start again by itself', () async {
      final p = FakePlatform()..dlState = {'state': 'failed', 'done_bytes': 0, 'error': 'too_many_tries'};
      final s = MemStore()
        ..enabled = true
        ..modelJson = jsonEncode(e2b);
      await manager(p, s).resume();
      expect(p.downloads.length, 1);
      p.dlState = {'state': 'failed', 'done_bytes': 0, 'error': 'sha256_mismatch'};
      final m = manager(p, s);
      await m.resume();
      expect(p.downloads.length, 1);
      expect(m.stateText, contains('sha256_mismatch'));
    });

    test('the file is complete: the model path; delete: off, file deleted, no path', () async {
      final p = FakePlatform()..dlState = {'state': 'done', 'done_bytes': 2588147712};
      final s = MemStore()
        ..enabled = true
        ..modelJson = jsonEncode(e2b);
      final m = manager(p, s);
      await m.refresh();
      expect(m.modelPath, '/data/models/gemma-4-E2B-it.litertlm');
      await m.delete();
      expect(p.calls, contains('delete'));
      expect(s.enabled, isFalse);
      expect(m.modelPath, isNull);
    });
  });
}
