// #288 change (user issue 20261129-210952-50d967): an action that needs the position, while it is not known, says
// so and guides at a calm rate; when the position is found, the guidance is cut and the action goes on.
import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:placeframe_mobile/geo.dart';
import 'package:placeframe_mobile/navigate.dart';
import 'package:placeframe_mobile/poi.dart';
import 'package:placeframe_mobile/voice.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'guidance_test.dart' show planJson;

class _Voice extends Voice {
  final spoken = <String>[];
  @override
  Future<bool> speak(String text, String id, {double rate = 1.0}) async {
    spoken.add(text);
    return true;
  }

  @override
  Future<void> stop() async {}
  @override
  Future<void> vibrate(List<int> pattern) async {}
  @override
  Future<Map<String, dynamic>> ttsInfo() async => const {};
  @override
  Future<void> keepScreenOn(bool on) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Where am I? before the position is known: guidance every 10 s, then the answer', () async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.example'});
    final config = await Config.load();
    PoiStore.defaultStorage = MemoryPoiStorage();
    final v = _Voice();
    final nav = NavigationController(api: PlaceframeApi(config, Auth(config)), config: config, voice: v);
    nav.setPlan('test', planJson());
    // The phone at (2, 0) in the hallway, facing +x; the odometry is the map frame.
    const pose = Pose([0, 0, 0, 1], [2, 0, 0]);
    var t = 0.0;
    void poses(double until) {
      for (; t < until; t += 0.2) {
        nav.onPose(t, pose, true);
        v.onDone?.call('cue${v.spoken.length - 1}'); // every text ends at once
      }
    }

    poses(1);
    nav.whereAmI();
    expect(v.spoken.last, NavigationController.findingText);
    poses(25);
    expect(v.spoken.where((s) => s == NavigationController.findingText).length, 3); // at 1, 11 and 21 s
    nav.onTracked(t, probability: 0.99, sigmaM: 0.1, frameAgreed: true, odomFromMap: Pose.identity);
    poses(27);
    expect(v.spoken.last, startsWith('You are in the hallway.'));
    expect(nav.waitingForPosition, isFalse);
  });

  Future<(NavigationController, _Voice, void Function(double))> setup() async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.invalid'});
    final config = await Config.load();
    PoiStore.defaultStorage = MemoryPoiStorage();
    final v = _Voice();
    final nav = NavigationController(api: PlaceframeApi(config, Auth(config)), config: config, voice: v);
    nav.setPlan('test-${DateTime.now().microsecondsSinceEpoch}', planJson());
    var t = 0.0;
    void poses(double until) {
      for (; t < until; t += 0.2) {
        nav.onPose(t, const Pose([0, 0, 0, 1], [2, 0, 0]), true);
        v.onDone?.call('cue${v.spoken.length - 1}');
      }
    }
    return (nav, v, poses);
  }

  test('a point of interest comes before rooms in the suggestions', () async {
    final (nav, _, poses) = await setup();
    poses(1);
    await PoiStore.forMap(nav.mapId!).add('sink', [1, 0, 1], level: 0);
    final s = nav.suggest(['kitchen sink']);
    expect(s, isNotEmpty);
    expect(s.first.label, 'sink');
    expect(s.first.kind, 'poi');
  });

  test('a destination asked for before the position is known: remembered, then started without asking again', () async {
    final (nav, v, poses) = await setup();
    poses(1);
    final kitchen = nav.destinations().firstWhere((d) => d.name == 'kitchen');
    await nav.go(kitchen);
    expect(v.spoken.last, '${NavigationController.findingText} Then I start directions to the kitchen.');
    expect(nav.waitingFor, 'directions');
    poses(12);
    expect(v.spoken.last, NavigationController.findingText); // the calm repeat
    nav.onTracked(12, probability: 0.99, sigmaM: 0.1, frameAgreed: true, odomFromMap: Pose.identity);
    poses(13);
    expect(v.spoken, contains('Found your position. Starting directions to the kitchen.'));
    expect(nav.destination?.label, 'kitchen');
  });

  test('a remembered destination is cancelled when the user asks for something else', () async {
    final (nav, v, poses) = await setup();
    poses(1);
    await nav.go(nav.destinations().firstWhere((d) => d.name == 'kitchen'));
    nav.whereAmI(); // something else: replaces it
    expect(nav.waitingFor, 'where am I');
    nav.onTracked(2, probability: 0.99, sigmaM: 0.1, frameAgreed: true, odomFromMap: Pose.identity);
    poses(3);
    expect(v.spoken.last, startsWith('You are in the hallway.'));
    expect(v.spoken.where((s) => s.contains('Starting directions')), isEmpty);
    expect(nav.destination, isNull);
  });

  test('no exact match: the closest names and room types are suggested, and picked by voice', () async {
    final (nav, _, poses) = await setup();
    poses(1);
    expect(nav.match(['kitchn']), isNull);
    final s = nav.suggest(['kitchn']);
    expect(s.first.label, 'kitchen');
    final bath = nav.suggest(['take me to the bath room']);
    expect(bath.map((d) => d.label), containsAll(['bathroom 1', 'bathroom 2']));
    expect(NavigationController.suggestionText('bath room', bath), 'I could not find bath room. Did you mean ${bath[0].spoken}, or ${bath[1].spoken}?');
    expect(NavigationController.suggestionText('kitchn', s.take(1).toList()), 'I could not find kitchn. Did you mean the kitchen?');
    expect(nav.suggest(['xylophone']), isEmpty);
    // Answers.
    expect(NavigationController.pickSuggestion(['the first one'], bath), same(bath[0]));
    expect(NavigationController.pickSuggestion(['second'], bath), same(bath[1]));
    expect(NavigationController.pickSuggestion([bath[1].label], bath), same(bath[1]));
    expect(NavigationController.pickSuggestion(['yes'], s.take(1).toList()), same(s.first));
    expect(NavigationController.pickSuggestion(['no'], bath), isNull);
    expect(NavigationController.pickSuggestion(['one'], bath), isNull); // ambiguous with two
  });

  test('tracking speech only in an activity that needs it (#288 work item): idle, guiding, Where am I?', () async {
    final (nav, v, poses) = await setup();
    // Idle: a fix, then no fix for 100 s, then a fix again: nothing is said.
    nav.onTracked(0, probability: 0.99, sigmaM: 0.1, frameAgreed: true, odomFromMap: Pose.identity);
    poses(100);
    expect(nav.engine!.certain, isFalse);
    nav.onTracked(100, probability: 0.99, sigmaM: 0.1, frameAgreed: true, odomFromMap: Pose.identity);
    poses(105);
    expect(nav.engine!.certain, isTrue);
    expect(v.spoken, isEmpty);
    // Where am I? while lost: the failure is said (it blocks the request), then the answer when found.
    poses(180);
    nav.whereAmI();
    expect(v.spoken.single, NavigationController.findingText);
    nav.onTracked(180, probability: 0.99, sigmaM: 0.1, frameAgreed: true, odomFromMap: Pose.identity);
    poses(183);
    expect(v.spoken.last, startsWith('You are in the hallway.'));
    expect(v.spoken.where((s) => s.contains('Tracking') || s.contains('Position found')), isEmpty);
  });
}
