// #566: the cloud back end (lib/voice_cloud.dart) against a fake Placeframe server: the request has only the
// fields of the design (section 5.4), errors are never spoken (the string matcher answers), and after a refusal
// the back end rests, so the next requests do not wait for it. No vendor key and no vendor host in the app.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:placeframe_mobile/voice_cloud.dart';
import 'package:placeframe_mobile/voice_llm.dart';

import 'voice_rig.dart';

void main() {
  final bodies = <Map<String, dynamic>>[];
  final heads = <Map<String, String>>[];
  CloudBackend cloud(Future<http.Response> Function(http.Request r) server, {DateTime Function()? clock}) =>
      CloudBackend(
          endpoint: () => Uri.parse('https://pf.example/mapper/api/voice/route'),
          headers: () async => {'Authorization': 'Bearer t0k'},
          clock: clock,
          client: MockClient((r) async {
            bodies.add(jsonDecode(r.body) as Map<String, dynamic>);
            heads.add(r.headers);
            return server(r);
          }));

  http.Response ok(List<Map<String, Object>> calls) =>
      http.Response(jsonEncode({'calls': calls, 'backend': 'anthropic:claude-haiku-5-5', 'ms': 900}), 200);

  setUp(() {
    bodies.clear();
    heads.clear();
  });

  testWidgets('a request: the fields of section 5.4 only; the answer drives the app', (tester) async {
    final r = await makeRig(tester);
    final c = cloud((_) async => ok([{'tool': 'navigate_to', 'place': 'kitchen'}]));
    await tester.runAsync(() => r.commands(backend: c).run(r.context, ['I am hungry, the kitchen please']));
    expect(r.nav.destination?.label, 'kitchen');
    final b = bodies.single;
    expect(b.keys.toSet(), {'prompt_version', 'tools_version', 'context', 'text'});
    expect(b['text'], 'I am hungry, the kitchen please');
    expect(b['context'], isNot(contains(r.nav.mapId!)));
    expect(b['context'], isNot(matches(RegExp(r'-?\d+\.\d+')))); // no coordinates
    expect(b['context'], contains('State: position known; no directions running.')); // not the user's room
    expect(heads.single['Authorization'], 'Bearer t0k');
    expect(r.ev('llm_route').single['backend'], 'cloud:proxy/anthropic:claude-haiku-5-5');
  });

  testWidgets('503 (cloud voice off), 429, a time-out, no network, a broken answer: the string matcher, no error said',
      (tester) async {
    for (final (name, server) in <(String, Future<http.Response> Function(http.Request))>[
      ('503', (_) async => http.Response('{"detail": "cloud voice is off"}', 503)),
      ('429', (_) async => http.Response('{"detail": "limit"}', 429)),
      ('timeout', (_) => Future.delayed(const Duration(milliseconds: 500), () => ok(const []))),
      ('network', (_) async => throw const SocketException('no route')),
      ('broken', (_) async => http.Response('<html>', 200)),
    ]) {
      final r = await makeRig(tester);
      await tester.runAsync(() => r.commands(backend: cloud(server), timeout: const Duration(milliseconds: 200))
          .run(r.context, ['take me to the kitchen']));
      expect(r.voice.spoken, contains('Starting directions to the kitchen.'), reason: name);
      expect(r.voice.spoken.any((s) => s.contains('503') || s.contains('429') || s.toLowerCase().contains('error')),
          isFalse, reason: name);
      expect(r.ev('llm_route').single['fallback'], isTrue, reason: name);
    }
  });

  test('after 503 the back end rests 10 minutes; after a connection error 30 s; then it is ready again', () async {
    var now = DateTime(2026, 12, 7, 12);
    final c = cloud((_) async => http.Response('', 503), clock: () => now);
    const req = LlmRequest(promptVersion: 'v2', toolsVersion: 'x', context: '', userText: 'hi');
    expect(await c.ready(), isTrue);
    expect((await c.route(req, timeout: const Duration(seconds: 1))).error, 'http_503');
    expect(await c.ready(), isFalse);
    now = now.add(const Duration(minutes: 11));
    expect(await c.ready(), isTrue);
    final n = cloud((_) async => throw const SocketException('offline'), clock: () => now);
    expect((await n.route(req, timeout: const Duration(seconds: 1))).error, 'network');
    expect(await n.ready(), isFalse);
    now = now.add(const Duration(seconds: 31));
    expect(await n.ready(), isTrue);
  });

  testWidgets('a back end that rests is not asked: no request, no wait', (tester) async {
    final r = await makeRig(tester);
    final c = cloud((_) async => http.Response('', 503));
    final cmds = r.commands(backend: c);
    await tester.runAsync(() => cmds.run(r.context, ['take me to the kitchen']));
    await tester.runAsync(() => cmds.run(r.context, ['take me to the office']));
    expect(bodies.length, 1);
    expect(r.ev('llm_route').last['error'], 'not_ready');
  });

  testWidgets('the policy "off": no request to the server', (tester) async {
    final r = await makeRig(tester);
    final c = cloud((_) async => ok([{'tool': 'help'}]));
    await tester.runAsync(() => r.commands(backend: c, policy: VoicePolicy.off).run(r.context, ['I am hungry']));
    expect(bodies, isEmpty);
  });

  test('no vendor key, vendor host or vendor name in the app code', () {
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      final s = f.readAsStringSync().toLowerCase();
      for (final bad in ['sk-ant', 'api.anthropic.com', 'anthropic_api_key', 'generativelanguage', 'api.openai.com']) {
        expect(s.contains(bad), isFalse, reason: '${f.path}: $bad');
      }
    }
  });
}
