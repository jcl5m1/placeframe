// #561, #562: the voice command router with the string matcher and with a fake language model back end: the fast
// path, the time limit and the fallback, the validator and the code rules in the app, the pending question.

import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/place_services.dart';
import 'package:placeframe_mobile/poi.dart';
import 'package:placeframe_mobile/voice_command.dart';
import 'package:placeframe_mobile/voice_llm.dart';
import 'package:placeframe_mobile/voice_tools.dart';

import 'voice_rig.dart';

// A model that answers as the string matcher would: the calls of callsFor.
List<ToolCall> matcherAsModel(LlmRequest r) => callsFor(VoiceCommand.parse(r.userText));

void main() {
  // The 13 commands of the string matcher and the first thing the app says (or does) for each.
  final golden = <(String, bool Function(VoiceRig r))>[
    ('help', (r) => r.voice.spoken.last == PlaceServices.helpText),
    ('where am I', (r) => r.voice.spoken.last.startsWith('You are in the hallway.')),
    ('get directions', (r) => r.voice.spoken.contains('Where would you like to go?')),
    ('take me to the kitchen', (r) => r.voice.spoken.contains('Starting directions to the kitchen.')),
    ('stop directions', (r) => r.voice.spoken.last == 'There are no directions to stop.'),
    ('repeat', (r) => r.voice.spoken.isNotEmpty),
    ('list points', (r) => r.voice.spoken.last.contains('fridge')),
    ('add a point called piano', (r) => r.voice.spoken.last == PoiSpeech.notLocalized),
    ('pair a device', (r) => r.opened.contains('pair_device')),
    ('import from camera', (r) => r.voice.spoken.last == 'Import from camera is not available on this device.'),
    ('import status', (r) => r.voice.spoken.last == 'Import is not available on this device.'),
    ('delete front door', (r) => r.voice.spoken.last.startsWith('Deleted')),
    ('rename back door to garden door', (r) => r.voice.spoken.last.startsWith('Renamed')),
  ];

  group('#561 the string matcher through the tool layer', () {
    for (final (phrase, ok) in golden) {
      testWidgets('policy off: "$phrase"', (tester) async {
        final r = await makeRig(tester);
        final cmds = r.commands(policy: VoicePolicy.off);
        await tester.runAsync(() => cmds.run(r.context, [phrase]));
        expect(ok(r), isTrue, reason: '${r.voice.spoken}');
        expect(r.ev('voice_command').single['phrases'], [phrase]);
        expect(r.ev('llm_route'), isEmpty);
      });
    }

    testWidgets('the same answers when a model gives the matcher\'s calls (delete and rename ask first)', (tester) async {
      for (final (phrase, ok) in golden) {
        final r = await makeRig(tester);
        final fake = FakeLlmBackend(matcherAsModel);
        r.voice.answers.add(['yes']);
        await tester.runAsync(() => r.commands(backend: fake).run(r.context, [phrase]));
        expect(ok(r), isTrue, reason: '$phrase: ${r.voice.spoken}');
        if (phrase.startsWith('delete')) expect(r.voice.spoken, contains('Delete the point front door?'));
        if (phrase.startsWith('rename')) expect(r.voice.spoken, contains('Rename the back door to garden door?'));
      }
    });
  });

  group('#561 code rules after a model', () {
    Future<VoiceRig> ask(WidgetTester tester, String text, List<ToolCall> calls, {List<List<String>> answers = const []}) async {
      final r = await makeRig(tester);
      r.voice.answers.addAll(answers);
      await tester.runAsync(() => r.commands(backend: FakeLlmBackend((_) => calls)).run(r.context, [text]));
      return r;
    }

    testWidgets('"take me to the bedroom" + navigate_to(bedroom 1): the app asks which', (tester) async {
      final r = await ask(tester, 'take me to the bedroom', [const ToolCall('navigate_to', {'place': 'bedroom 1'})]);
      expect(r.voice.spoken, contains('Bedroom 1, or bedroom 2? Or say the name.'));
      expect(r.nav.destination, isNull);
    });

    testWidgets('"I need a coffee" + navigate_to(coffee machine): "To the coffee machine?"; yes starts it', (tester) async {
      final r = await ask(tester, 'I need a coffee', [const ToolCall('navigate_to', {'place': 'coffee machine'})],
          answers: [['yes please']]);
      expect(r.voice.spoken, contains('To the coffee machine?'));
      expect(r.nav.destination?.label, 'coffee machine');
    });

    testWidgets('"take me to the kitchen, no wait, the office": a question, no route', (tester) async {
      final r = await ask(tester, 'take me to the kitchen, no wait, the office',
          [const ToolCall('navigate_to', {'place': 'office'})]);
      expect(r.voice.spoken, contains('To the office?'));
      expect(r.nav.destination, isNull);
    });

    testWidgets('"take me to room 2": a question', (tester) async {
      final r = await ask(tester, 'take me to room 2', [const ToolCall('navigate_to', {'place': 'bedroom 2'})]);
      expect(r.voice.spoken.any((s) => s.startsWith('Bedroom 2, or bathroom 2?') || s.startsWith('Bathroom 2, or bedroom 2?')),
          isTrue, reason: '${r.voice.spoken}');
      expect(r.nav.destination, isNull);
    });

    testWidgets('delete_point: a yes/no question; "no" keeps the point', (tester) async {
      final r = await ask(tester, 'delete the fridge', [const ToolCall('delete_point', {'place': 'fridge'})],
          answers: [['no']]);
      expect(r.voice.spoken, contains('Delete the point fridge?'));
      expect(r.pois.current!.pois.any((p) => p.name == 'fridge'), isTrue);
    });
  });

  group('#562 back end, policy, fallback', () {
    testWidgets('stop, repeat, where am I and help never call the back end', (tester) async {
      for (final p in VoicePolicy.values) {
        final r = await makeRig(tester);
        final fake = FakeLlmBackend((_) => const [ToolCall('help')]);
        final cmds = r.commands(backend: fake, fallback: fake, policy: p);
        for (final s in ['stop', 'repeat', 'where am I', 'help', 'stop directions', 'what can I say']) {
          await tester.runAsync(() => cmds.run(r.context, [s]));
        }
        expect(fake.calls, 0, reason: p.name);
      }
    });

    testWidgets('other text goes to the back end, with the places and the state, and a working signal', (tester) async {
      final r = await makeRig(tester);
      final fake = FakeLlmBackend((_) => const [ToolCall('navigate_to', {'place': 'kitchen'})]);
      await tester.runAsync(() => r.commands(backend: fake).run(r.context, ['I am hungry, kitchen please']));
      final req = fake.requests.single;
      expect(req.userText, 'I am hungry, kitchen please');
      expect(req.context, contains('Places: rooms: '));
      expect(req.context, contains('bedroom 2'));
      expect(req.context, contains('saved points: '));
      expect(req.context, contains('coffee machine'));
      expect(req.context, contains('State: position known; no directions running.'));
      expect(req.context, isNot(contains('map-'))); // no map id
      expect(req.context, isNot(matches(RegExp(r'\d+\.\d')))); // no coordinates
      expect((req.toolsVersion, req.promptVersion), ('9b067933', 'v2'));
      expect(r.voice.haptics, greaterThan(0));
      expect(r.nav.destination?.label, 'kitchen');
      final e = r.ev('llm_route').single;
      expect((e['backend'], e['validation'], e['fallback']), ('fake', 'ok', false));
    });

    testWidgets('a back end slower than the time limit: the string matcher answers, fallback in the log', (tester) async {
      final r = await makeRig(tester);
      final slow = FakeLlmBackend((_) => const [ToolCall('help')], delay: const Duration(milliseconds: 400));
      await tester.runAsync(() => r.commands(backend: slow, timeout: const Duration(milliseconds: 100))
          .run(r.context, ['take me to the kitchen']));
      expect(r.voice.spoken, contains('Starting directions to the kitchen.'));
      expect(r.voice.spoken, isNot(contains(PlaceServices.helpText)));
      final e = r.ev('llm_route').single;
      expect((e['error'], e['fallback']), ('timeout', true));
      expect(r.ev('voice_command').single['kind'], 'goTo');
    });

    testWidgets('no call, unknown tool, broken arguments, an error: the fallback, no model text', (tester) async {
      for (final (calls, error) in <(List<ToolCall>, Object?)>[
        (const [], null),
        (const [ToolCall('teleport', {'place': 'kitchen'})], null),
        (const [ToolCall('navigate_to', {'room': 'kitchen'})], null),
        (const [ToolCall('set_speech', {'change': 'louder'})], null),
        (const [ToolCall('help')], StateError('HTTP 503')),
      ]) {
        final r = await makeRig(tester);
        final fake = FakeLlmBackend((_) => calls)..error = error;
        await tester.runAsync(() => r.commands(backend: fake).run(r.context, ['go to the kitchen please']));
        expect(r.voice.spoken, contains('Starting directions to the kitchen.'), reason: '$calls $error');
        expect(r.voice.spoken.any((s) => s.contains('teleport') || s.contains('louder')), isFalse);
        expect(r.ev('llm_route').single['fallback'], isTrue);
      }
    });

    testWidgets('a back end that is not ready: the fallback back end, then the string matcher', (tester) async {
      final r = await makeRig(tester);
      final cloud = FakeLlmBackend((_) => const [ToolCall('help')], id: 'cloud', offline: false, isReady: false);
      final device = FakeLlmBackend((_) => const [ToolCall('map_info')], id: 'device');
      await tester.runAsync(() => r.commands(backend: cloud, fallback: device).run(r.context, ['which map is this']));
      expect(cloud.calls, 0);
      expect(device.calls, 1);
      expect(r.ev('llm_route').single['backend'], 'device');
      expect(r.voice.spoken.last, 'No map is in use. Start localizing first.');
      // A second back end added here needed no change in PlaceServices or in the tool code.
    });

    testWidgets('a question of the model: the answer is the next request, with the question; then it is cleared',
        (tester) async {
      final r = await makeRig(tester);
      final fake = FakeLlmBackend((req) => req.context.contains('Pending question')
          ? const [ToolCall('navigate_to', {'place': 'office'})]
          : const [ToolCall('ask_user', {'question': 'Where do you want to work?'})]);
      r.voice.answers.add(['my office']);
      final cmds = r.commands(backend: fake);
      await tester.runAsync(() => cmds.run(r.context, ['I want to work']));
      expect(r.voice.spoken, contains('Where do you want to work?'));
      expect(fake.requests[1].context, contains('Pending question to the user: "Where do you want to work?"'));
      expect(fake.requests[1].userText, 'my office');
      expect(r.nav.destination?.label, 'office');
      expect(cmds.pendingQuestion, isNull);
      // "stop" as the answer: the fast path; the question is cleared, the next request has none.
      r.voice.answers.add(['stop']);
      await tester.runAsync(() => cmds.run(r.context, ['I want to work']));
      expect(fake.calls, 3);
      expect(cmds.pendingQuestion, isNull);
      await tester.runAsync(() => cmds.run(r.context, ['something else']));
      expect(fake.requests.last.context, isNot(contains('Pending question')));
    });

    testWidgets('a model question with digits or too many words is not said; a fixed question is', (tester) async {
      final r = await makeRig(tester);
      final fake = FakeLlmBackend((_) => const [ToolCall('ask_user', {'question': 'Do you mean the room 3 metres north?'})]);
      await tester.runAsync(() => r.commands(backend: fake).run(r.context, ['hmm']));
      expect(r.voice.spoken, contains(VoiceCommands.unclearQuestion));
      expect(r.voice.spoken.any((s) => s.contains('metres north')), isFalse);
    });

    testWidgets('a guidance cue during a slow back end call is said at once', (tester) async {
      final r = await makeRig(tester);
      final slow = FakeLlmBackend((_) => const [ToolCall('help')], delay: const Duration(milliseconds: 300));
      await tester.runAsync(() async {
        final f = r.commands(backend: slow).run(r.context, ['tell me something']);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        r.nav.speaker.say(Cue(r.nav.speaker.now, CueKind.warning, 'Stairs ahead.', priority: 2));
        expect(r.voice.spoken.last, 'Stairs ahead.');
        await f;
      });
      expect(r.voice.spoken.last, PlaceServices.helpText);
    });

    testWidgets('the cloud notice is said once, before the first request that leaves the phone', (tester) async {
      final r = await makeRig(tester);
      var given = false;
      final notice = VoiceNotice(given: () => given, setGiven: () => given = true);
      final cloud = FakeLlmBackend((_) => const [ToolCall('help')], offline: false);
      final cmds = r.commands(backend: cloud, notice: notice);
      await tester.runAsync(() => cmds.run(r.context, ['what now then']));
      await tester.runAsync(() => cmds.run(r.context, ['what now then']));
      expect(r.voice.spoken.where((s) => s == VoiceNotice.text).length, 1);
      final off = VoiceNotice(given: () => false, setGiven: () {}, enabled: false);
      final r2 = await makeRig(tester);
      await tester.runAsync(() => r2.commands(backend: cloud, notice: off).run(r2.context, ['what now then']));
      expect(r2.voice.spoken, isNot(contains(VoiceNotice.text)));
    });

    testWidgets('decision N: the notice flag is kept in the settings (once for each install); the model on the phone '
        'and the string matcher never say it', (tester) async {
      final r = await makeRig(tester);
      final config = await tester.runAsync(Config.load);
      expect(config!.voiceNoticeGiven, isFalse);
      VoiceNotice notice() => VoiceNotice(given: () => config.voiceNoticeGiven, setGiven: () => config.voiceNoticeGiven = true);
      final device = FakeLlmBackend((_) => const [ToolCall('help')], id: 'device');
      await tester.runAsync(() => r.commands(fallback: device, policy: VoicePolicy.device, notice: notice())
          .run(r.context, ['what now then']));
      await tester.runAsync(() => r.commands(policy: VoicePolicy.off, notice: notice()).run(r.context, ['what now then']));
      expect(r.voice.spoken, isNot(contains(VoiceNotice.text)));
      expect(config.voiceNoticeGiven, isFalse);
      final cloud = FakeLlmBackend((_) => const [ToolCall('help')], offline: false);
      await tester.runAsync(() => r.commands(backend: cloud, notice: notice()).run(r.context, ['what now then']));
      expect(r.voice.spoken.where((s) => s == VoiceNotice.text).length, 1);
      // A new start of the app (new objects, the same settings): no second notice.
      final again = await tester.runAsync(Config.load);
      expect(again!.voiceNoticeGiven, isTrue);
      await tester.runAsync(() => r.commands(backend: cloud, notice: VoiceNotice(given: () => again.voiceNoticeGiven,
          setGiven: () => again.voiceNoticeGiven = true)).run(r.context, ['what now then']));
      expect(r.voice.spoken.where((s) => s == VoiceNotice.text).length, 1);
    });

    test('the context of a request: names, state, pending question; at most 80 names', () {
      final c = VoiceContext(rooms: [for (var i = 0; i < 70; i++) 'room $i'], points: [for (var i = 0; i < 30; i++) 'p$i'],
          localized: true, navigatingTo: 'kitchen', pendingQuestion: 'Which one?');
      expect(c.text.split('\n')[1], 'State: position known; directions to the kitchen are running.');
      expect(c.text, contains('Pending question to the user: "Which one?"'));
      expect(RegExp(r'\bp\d+').allMatches(c.text).length, 10);
    });

    test('the policy setting: cloud is the default', () {
      expect(VoicePolicy.parse(null), VoicePolicy.cloud);
      expect(VoicePolicy.parse('off'), VoicePolicy.off);
      expect(VoicePolicy.parse('bogus'), VoicePolicy.cloud);
    });
  });
}
