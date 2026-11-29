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
}
