// A test rig for the voice understanding tests (#561-#569): the navigation controller on a test map with ambiguous
// names (bedroom 1 and bedroom 2, bathroom 1 and bathroom 2, kitchen sink and bathroom sink, front door and back
// door), a voice that records what is said and answers questions from a script, and the Sim events.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:placeframe_mobile/geo.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/navigate.dart';
import 'package:placeframe_mobile/poi.dart';
import 'package:placeframe_mobile/poi_view.dart';
import 'package:placeframe_mobile/sim.dart';
import 'package:placeframe_mobile/voice.dart';
import 'package:placeframe_mobile/voice_command.dart';
import 'package:placeframe_mobile/voice_llm.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'guidance_test.dart' show planJson;

class RigVoice extends Voice {
  final spoken = <String>[];
  final answers = <List<String>>[]; // the next answers to listen(), in order; none left: nothing heard
  final prompts = <String>[];
  int haptics = 0;

  @override
  Future<bool> speak(String text, String id, {double rate = 1.0}) async {
    spoken.add(text);
    onDone?.call(id); // every text ends at once
    return true;
  }

  @override
  Future<List<String>> listen({String prompt = 'Where to?', bool feedback = true}) async {
    prompts.add(prompt);
    onListen?.call(); // the speech dialog cuts what is being said
    final said = answers.isEmpty ? const <String>[] : answers.removeAt(0);
    Sim.event({'ev': 'listen_result', 'phrases': said});
    return said;
  }

  @override
  Future<void> haptic(Haptic h) async => haptics++;
  @override
  Future<void> stop() async {}
  @override
  Future<void> vibrate(List<int> pattern) async {}
  @override
  Future<Map<String, dynamic>> ttsInfo() async => const {};
  @override
  Future<void> keepScreenOn(bool on) async {}
}

// planJson of guidance_test.dart with bedroom 1, bedroom 2 and the office on the main level.
Map<String, dynamic> voicePlanJson() {
  final j = planJson();
  final level = (j['levels'] as List)[0] as Map<String, dynamic>;
  level['rooms'] = <Object>[...level['rooms'] as List,
    {'id': 'L0_room_3', 'name': 'bedroom', 'label': 'bedroom 1', 'confidence': 0.9,
     'outer': [[0, 1], [4, 1], [4, 5], [0, 5]], 'center': [2, 3]},
    {'id': 'L0_room_4', 'name': 'bedroom', 'label': 'bedroom 2', 'confidence': 0.9,
     'outer': [[4, 1], [8, 1], [8, 5], [4, 5]], 'center': [6, 3]},
    {'id': 'L0_room_5', 'name': 'office', 'label': 'office', 'confidence': 0.9,
     'outer': [[-1, -5], [4, -5], [4, -1], [-1, -1]], 'center': [1.5, -3]},
  ];
  return j;
}

class VoiceRig {
  VoiceRig(this.nav, this.voice, this.pois);
  final NavigationController nav;
  final RigVoice voice;
  final PoiActions pois;
  final events = <Map<String, dynamic>>[];
  double t = 0;
  late BuildContext context;

  Iterable<Map<String, dynamic>> ev(String name) => events.where((e) => e['ev'] == name);

  // The phone at [at] (plan x, z) on the main level, certain.
  void localize({List<double> at = const [2, 0]}) {
    final pose = Pose(const [0, 0, 0, 1], [at[0], 0, at[1]]);
    for (var i = 0; i < 6; i++) {
      nav.onPose(t, pose, true);
      t += 0.2;
    }
    nav.onTracked(t, probability: 0.99, sigmaM: 0.1, frameAgreed: true, odomFromMap: Pose.identity);
    for (var i = 0; i < 6; i++) {
      nav.onPose(t, pose, true);
      t += 0.2;
    }
  }

  VoiceCommands commands({LlmBackend? backend, LlmBackend? fallback, VoicePolicy policy = VoicePolicy.cloud,
          Duration timeout = VoiceCommands.defaultTimeout, VoiceNotice? notice}) =>
      VoiceCommands(nav: nav, pois: pois, backend: backend, fallback: fallback, assets: assets,
          policy: () => policy, timeout: timeout, notice: notice, openSettings: (_) => opened.add('settings'),
          pairDevice: (_) => opened.add('pair_device'));
  final opened = <String>[];

  static late VoiceAssets assets;
}

VoiceAssets loadAssets() => VoiceAssets.fromText(
    toolsJson: File('assets/voice/tools.json').readAsStringSync(),
    promptJson: File('assets/voice/prompt.json').readAsStringSync());

// Makes the rig inside a widget test (a BuildContext for the commands). Points: fridge and coffee machine in the
// kitchen, kitchen sink, bathroom sink, front door and back door.
Future<VoiceRig> makeRig(WidgetTester tester, {bool localized = true, Map<String, Object> prefs = const {}}) async {
  final rig = (await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.invalid', ...prefs});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
        const EventChannel('placeframe/voice/events'), MockStreamHandler.inline(onListen: (_, _) {}));
    final config = await Config.load();
    PoiStore.resetAll();
    PoiStore.defaultClient = null;
    PoiStore.defaultStorage = MemoryPoiStorage();
    final v = RigVoice();
    final nav = NavigationController(api: PlaceframeApi(config, Auth(config)), config: config, voice: v);
    final id = 'map-${DateTime.now().microsecondsSinceEpoch}';
    nav.setPlan(id, voicePlanJson());
    final store = PoiStore.forMap(id);
    for (final (name, x, z) in [('fridge', 12.0, 5.0), ('coffee machine', 11.0, 6.5), ('kitchen sink', 13.0, 3.0),
      ('bathroom sink', -9.0, 0.0), ('front door', -0.5, 0.0), ('back door', 13.5, 6.5)]) {
      await store.add(name, [x, -1.3, z], level: 0);
    }
    late VoiceRig r;
    final pois = PoiActions(mapId: () => nav.mapId, where: () => null, listen: (p) => v.listen(prompt: p),
        say: (t) => nav.speaker.say(Cue(nav.speaker.now, CueKind.info, t, priority: 3)));
    r = VoiceRig(nav, v, pois);
    return r;
  }))!;
  VoiceRig.assets = loadAssets();
  final old = debugPrint;
  debugPrint = (String? m, {int? wrapWidth}) {
    if (m != null && m.startsWith('PF:EV ')) rig.events.add(jsonDecode(m.substring(6)) as Map<String, dynamic>);
  };
  addTearDown(() => debugPrint = old);
  await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
    rig.context = c;
    return const SizedBox();
  })));
  if (localized) rig.localize();
  return rig;
}
