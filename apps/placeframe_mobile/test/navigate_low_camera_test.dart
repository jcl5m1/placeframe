// Task #345 (user issue 20261129-222642-8c62c3): the camera pointed at the floor and no frame matched. While an action
// needs the position, the phone says to raise it; otherwise it says nothing (the #288 rule).
import 'dart:math' as math;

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

// The phone at (2, 0) in the hallway, the camera [down] degrees below the horizon (OpenCV camera axes: looking along
// +z; a turn about the camera x axis by +a looks down by a, world y up).
Pose _pose(double down) {
  final h = down * math.pi / 360;
  return Pose([math.sin(h), 0, 0, math.cos(h)], const [2, 0, 0]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the angle below the horizon from the AR pose', () {
    expect(LowCamera.degreesDown(_pose(0)), closeTo(0, 1e-9));
    expect(LowCamera.degreesDown(_pose(60)), closeTo(60, 1e-9));
    expect(LowCamera.degreesDown(_pose(-10)), closeTo(-10, 1e-9));
  });

  test('low after 3 s at more than 45 degrees down, raised again below 35 degrees', () {
    final c = LowCamera();
    expect(c.update(0, 60), isFalse);
    expect(c.update(2.9, 60), isFalse);
    expect(c.update(3.0, 60), isTrue);
    expect(c.update(4, 40), isTrue); // between the two limits: no change
    expect(c.update(5, 30), isFalse);
    expect(c.update(6, 40), isFalse);
    expect(c.update(6.5, 50), isFalse);
    expect(c.update(7, 40), isFalse); // the count starts again
    expect(c.update(9.9, 50), isFalse);
  });

  Future<(NavigationController, _Voice, void Function(double, double))> setup() async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.invalid'});
    final config = await Config.load();
    PoiStore.defaultStorage = MemoryPoiStorage();
    final v = _Voice();
    final nav = NavigationController(api: PlaceframeApi(config, Auth(config)), config: config, voice: v);
    nav.setPlan('test-${DateTime.now().microsecondsSinceEpoch}', planJson());
    var t = 0.0;
    void poses(double until, double down) {
      for (; t < until; t += 0.2) {
        nav.onPose(t, _pose(down), true);
        v.onDone?.call('cue${v.spoken.length - 1}'); // every text ends at once
      }
    }

    return (nav, v, poses);
  }

  test('nothing is said about a low camera when no action needs the position', () async {
    final (nav, v, poses) = await setup();
    poses(30, 62);
    expect(nav.lowCamera.low, isTrue);
    expect(v.spoken, isNot(contains(NavigationController.raiseText)));
  });

  test('Where am I? with the camera at the floor: raise the phone, every 10 s, then the answer', () async {
    final (nav, v, poses) = await setup();
    poses(1, 62);
    nav.whereAmI();
    expect(v.spoken.last, NavigationController.findingText); // the camera is not low yet (1 s)
    poses(25, 62);
    final raise = v.spoken.where((s) => s == NavigationController.raiseText).length;
    expect(raise, 3); // at 3, 13 and 23 s
    expect(v.spoken.where((s) => s == NavigationController.findingText).length, 1); // not as well
    poses(40, 20); // raised: the usual guidance again, no more raise texts
    expect(v.spoken.where((s) => s == NavigationController.raiseText).length, raise);
    expect(v.spoken.last, NavigationController.findingText);
    nav.onTracked(t(nav), probability: 0.99, sigmaM: 0.1, frameAgreed: true, odomFromMap: Pose.identity);
    poses(42, 20);
    expect(v.spoken.last, startsWith('You are in the hallway.'));
  });

  test('a request made with the camera already low says to raise the phone first', () async {
    final (nav, v, poses) = await setup();
    poses(5, 62);
    nav.whereAmI();
    expect(v.spoken.last, NavigationController.raiseText);
    poses(10, 62);
    expect(v.spoken.where((s) => s == NavigationController.raiseText).length, 1);
  });
}

double t(NavigationController nav) => nav.speaker.now;
