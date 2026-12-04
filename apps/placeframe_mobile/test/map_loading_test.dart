// Task #464: while the server loads a map it answers a frame with 503, extra.code "map_loading" and Retry-After.
// The app shows "Loading the map…" (never "Error"), says "Loading the map." one time when an action needs the
// position, and sends the next frame after Retry-After seconds. Other 503 answers back off: 1 s, 2, 4 ... 60 s.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/ar_frames.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:placeframe_mobile/geo.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/localization.dart';
import 'package:placeframe_mobile/navigate.dart';
import 'package:placeframe_mobile/poi.dart';
import 'package:placeframe_mobile/server_wait.dart';
import 'package:placeframe_mobile/speech_level.dart';
import 'package:placeframe_mobile/voice.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'guidance_test.dart' show lRoute, planJson;

// The API's error body (packages/python/common litestar.py): on a 5xx the detail is always this text, the code is
// in extra.code, and there is no status_code field.
const loadingBody = '{"detail": "Internal Server Error", "extra": {"code": "map_loading"}}';
const unavailableBody = '{"detail": "Internal Server Error", "extra": {"code": "localizer_unavailable"}}';
const notLocalized =
    '{"probability": 0.0, "fixes": 0, "hypotheses": 0, "unknown": 1.0, "frame_candidates": 0, "frame_agreed": false}';

ApiException loading([String? retryAfter]) =>
    ApiException(503, loadingBody, headers: {'retry-after': ?retryAfter});

class _Auth extends Auth {
  _Auth(super.config);
  @override
  Future<String> token() async => 'token';
}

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

ArFrame frame(double t) => ArFrame(Uint8List.fromList([1, 2, 3]), 640, 480, 500, 500, 320, 240, Pose.identity, t, 'normal');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('the error answer', () {
    test('the code and Retry-After are read from the real body and headers', () {
      final e = loading('5');
      expect(e.code, 'map_loading');
      expect(e.retryAfter, '5');
      expect(ApiException(503, unavailableBody).code, 'localizer_unavailable');
      expect(ApiException(503, '<html>busy</html>').code, isNull);
      expect(ApiException(503, '{"detail": "x"}').code, isNull);
      expect(ApiException(503, '{"detail": "x", "extra": "text"}').code, isNull);
      expect(ApiException(503, loadingBody).retryAfter, isNull);
      expect(ApiException(503, loadingBody, headers: {'Retry-After': '7'}).retryAfter, '7');
    });
  });

  group('ServerWait', () {
    test('Retry-After is kept between 1 and 30 s; 5 s with no header or a bad one', () {
      expect(ServerWait.retryAfterSeconds('5'), 5);
      expect(ServerWait.retryAfterSeconds(' 12 '), 12);
      expect(ServerWait.retryAfterSeconds('0'), 1);
      expect(ServerWait.retryAfterSeconds('0.2'), 1);
      expect(ServerWait.retryAfterSeconds('30'), 30);
      expect(ServerWait.retryAfterSeconds('3600'), 30);
      expect(ServerWait.retryAfterSeconds(null), 5);
      expect(ServerWait.retryAfterSeconds(''), 5);
      expect(ServerWait.retryAfterSeconds('soon'), 5);
      expect(ServerWait.retryAfterSeconds('-3'), 5);
      expect(ServerWait.retryAfterSeconds('NaN'), 5);
      expect(ServerWait.retryAfterSeconds('Fri, 04 Dec 2026 10:00:00 GMT'), 5);
    });

    test('map_loading: the next frame waits Retry-After seconds, and it is not an error', () {
      final w = ServerWait();
      expect(w.ready(0), isTrue);
      expect(w.failed(loading('5'), 10), ServerAnswer.mapLoading);
      expect(w.loading(10), isTrue);
      expect(w.ready(14.9), isFalse);
      expect(w.ready(15), isTrue);
      expect(w.failed(loading('120'), 15), ServerAnswer.mapLoading); // clamped
      expect(w.ready(44.9), isFalse);
      expect(w.ready(45), isTrue);
      expect(w.failed(loading(), 45), ServerAnswer.mapLoading); // no header
      expect(w.ready(49.9), isFalse);
      expect(w.ready(50), isTrue);
      expect(w.loads, 1);
      w.succeeded();
      expect(w.loading(50), isFalse);
      expect(w.ready(50), isTrue);
    });

    test('map_loading for 2 minutes: an error from then on, still at the Retry-After rate', () {
      final w = ServerWait();
      var t = 0.0;
      for (; t < ServerWait.loadingLimitSeconds; t += 5) {
        expect(w.failed(loading('5'), t), ServerAnswer.mapLoading, reason: 't=$t');
      }
      expect(w.loading(t - 0.1), isTrue);
      expect(w.loading(t), isFalse); // the limit ends the waiting state also between two answers
      expect(w.failed(loading('5'), t), ServerAnswer.loadingTooLong);
      expect(w.ready(t + 4.9), isFalse);
      expect(w.ready(t + 5), isTrue);
      // The map is loaded, and a later load is a new load with its own 2 minutes.
      w.succeeded();
      expect(w.failed(loading('5'), t + 10), ServerAnswer.mapLoading);
      expect(w.loads, 2);
    });

    test('other 503 answers, 502, 504 and network errors back off: 1, 2, 4 ... 60 s plus 0 to 20 %', () {
      final w = ServerWait(random: () => 0);
      final waits = <double>[];
      var t = 0.0;
      for (final e in <Object>[
        ApiException(503, unavailableBody),
        ApiException(503, '<html>busy</html>'),
        ApiException(502, unavailableBody),
        ApiException(504, ''),
        http.ClientException('Connection refused'),
        ApiException(503, unavailableBody, headers: {'retry-after': '3'}), // only map_loading and 429 use the header
        ApiException(503, unavailableBody),
        ApiException(503, unavailableBody),
      ]) {
        expect(w.failed(e, t), ServerAnswer.unavailable);
        expect(w.loading(t), isFalse);
        waits.add(w.lastWait);
        expect(w.ready(t + w.lastWait - 0.01), isFalse);
        t += w.lastWait;
        expect(w.ready(t), isTrue);
      }
      expect(waits, [1, 2, 4, 8, 16, 32, 60, 60]);
      w.succeeded();
      expect(w.failed(ApiException(503, unavailableBody), t), ServerAnswer.unavailable);
      expect(w.lastWait, 1); // a success resets the wait
      final jitter = ServerWait(random: () => 1);
      jitter.failed(ApiException(503, unavailableBody), 0);
      expect(jitter.lastWait, closeTo(1.2, 1e-9));
    });

    test('429 waits Retry-After; other errors do not delay the next frame', () {
      final w = ServerWait();
      expect(w.failed(ApiException(429, '{"detail": "busy"}', headers: {'retry-after': '2'}), 0), ServerAnswer.rateLimited);
      expect(w.ready(1.9), isFalse);
      expect(w.ready(2), isTrue);
      expect(w.failed(ApiException(400, '{"detail": "bad"}'), 2), ServerAnswer.other);
      expect(w.ready(2), isTrue);
    });

    test('a 503 that is not map_loading ends the load', () {
      final w = ServerWait(random: () => 0);
      w.failed(loading('5'), 0);
      expect(w.failed(ApiException(503, unavailableBody), 5), ServerAnswer.unavailable);
      expect(w.loading(5), isFalse);
    });
  });

  group('the localization session with a mock server', () {
    late List<http.BaseRequest> requests;
    late http.Response Function() answer;
    late double now;
    late LocalizationSession s;
    late _Voice voice;

    setUp(() async {
      SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.example', 'mapperUrl': ''});
      final config = await Config.load();
      PoiStore.defaultStorage = MemoryPoiStorage();
      requests = [];
      now = 0;
      final client = MockClient.streaming((req, body) async {
        await body.drain<void>();
        requests.add(req);
        final r = answer();
        return http.StreamedResponse(Stream.value(r.bodyBytes), r.statusCode, headers: r.headers);
      });
      voice = _Voice();
      s = LocalizationSession(
          config: config, api: PlaceframeApi(config, _Auth(config), client: client), voice: voice, clock: () => now);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('placeframe/ar'), (call) async => null);
      s.debugRun({'11111111-1111-1111-1111-111111111111'});
    });

    tearDown(() => s.dispose());

    http.Response mapLoading(String? retryAfter) =>
        http.Response(loadingBody, 503, headers: {'retry-after': ?retryAfter});

    test('503 map_loading: "Loading the map…", never "Error", and the next frame after Retry-After', () async {
      answer = () => mapLoading('5');
      await s.debugFrame(frame(0));
      expect(requests.length, 1);
      expect(requests.single.url.path, '/localize/track');
      expect(s.status, 'Loading the map…');
      expect(s.statusLine, 'Loading the map…');
      expect(s.mapLoading, isTrue);
      expect(s.lastReason, isNot(contains('Error')));
      expect(s.log.join('\n'), isNot(contains('Error')));
      expect(voice.spoken, isEmpty); // nothing needs the position: silent

      // Frames come every 0.5 s: none is sent before the 5 s are over.
      for (now = 0.5; now < 5; now += 0.5) {
        await s.debugFrame(frame(now));
      }
      expect(requests.length, 1);
      expect(s.status, 'Loading the map…');
      now = 5;
      await s.debugFrame(frame(now));
      expect(requests.length, 2);
      expect(s.status, 'Loading the map…');

      // The map is loaded: the normal status, and the next frame at the normal rate.
      answer = () => http.Response(notLocalized, 200);
      now = 10;
      await s.debugFrame(frame(now));
      expect(requests.length, 3);
      expect(s.status, 'Not localized');
      expect(s.mapLoading, isFalse);
      now = 10.5;
      await s.debugFrame(frame(now));
      expect(requests.length, 4);
    });

    test('the retry sends the same fields, with the GPS position hint', () async {
      s.fix = Position(
          latitude: 37.1, longitude: -122.2, timestamp: DateTime.now(), accuracy: 8, altitude: 30, altitudeAccuracy: 3,
          heading: 0, headingAccuracy: 0, speed: 0, speedAccuracy: 0);
      answer = () => mapLoading('1');
      await s.debugFrame(frame(0));
      now = 1;
      await s.debugFrame(frame(1));
      expect(requests.length, 2);
      for (final r in requests.cast<http.MultipartRequest>()) {
        expect(r.fields.keys, containsAll(['map_ids', 'camera_config', 'session_id', 'odometry_from_camera', 'position_hint']));
        expect(jsonDecode(r.fields['position_hint']!),
            {'latitude': 37.1, 'longitude': -122.2, 'altitude': 30.0, 'horizontal_accuracy': 8.0});
        expect(jsonDecode(r.fields['map_ids']!), ['11111111-1111-1111-1111-111111111111']);
      }
      final a = requests[0] as http.MultipartRequest, b = requests[1] as http.MultipartRequest;
      expect(b.fields['session_id'], a.fields['session_id']);
    });

    test('a Retry-After of 1 hour waits 30 s; none waits 5 s', () async {
      answer = () => mapLoading('3600');
      await s.debugFrame(frame(0));
      now = 29.5;
      await s.debugFrame(frame(now));
      expect(requests.length, 1);
      now = 30;
      answer = () => mapLoading(null);
      await s.debugFrame(frame(now));
      expect(requests.length, 2);
      now = 34.5;
      await s.debugFrame(frame(now));
      expect(requests.length, 2);
      now = 35;
      await s.debugFrame(frame(now));
      expect(requests.length, 3);
    });

    test('map_loading for more than 2 minutes: the error status', () async {
      answer = () => mapLoading('5');
      for (now = 0; now < 120; now += 5) {
        await s.debugFrame(frame(now));
        expect(s.status, 'Loading the map…', reason: 't=$now');
      }
      expect(requests.length, 24);
      expect(s.mapLoading, isFalse); // now = 120
      await s.debugFrame(frame(now));
      expect(requests.length, 25);
      expect(s.status, 'Error');
      expect(s.lastReason, contains('the map did not load in 120 s'));
      now = 124.5; // still at the server's rate
      await s.debugFrame(frame(now));
      expect(requests.length, 25);
    });

    test('a 503 that is not map_loading: the error status, and the frames back off', () async {
      answer = () => http.Response(unavailableBody, 503);
      final sentAt = <double>[];
      for (now = 0; now <= 40; now += 0.25) {
        final n = requests.length;
        await s.debugFrame(frame(now));
        if (requests.length > n) {
          sentAt.add(now);
          expect(s.status, 'Error');
          expect(s.mapLoading, isFalse);
        }
      }
      // Waits of 1, 2, 4, 8, 16 s, each plus 0 to 20 %, seen at steps of 0.25 s.
      expect(sentAt.length, 6);
      final gaps = [for (var i = 1; i < sentAt.length; i++) sentAt[i] - sentAt[i - 1]];
      for (var i = 0; i < gaps.length; i++) {
        final base = 1 << i;
        expect(gaps[i], inInclusiveRange(base, base * 1.2 + 0.25), reason: 'gap $i');
      }
    });
  });

  group('speech', () {
    Future<(NavigationController, _Voice, void Function(double), double Function())> setup() async {
      SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.invalid'});
      final config = await Config.load();
      PoiStore.defaultStorage = MemoryPoiStorage();
      final v = _Voice();
      final nav = NavigationController(api: PlaceframeApi(config, _Auth(config)), config: config, voice: v);
      nav.setPlan('test-${DateTime.now().microsecondsSinceEpoch}', planJson());
      var t = 0.0;
      void poses(double until) {
        for (; t < until; t += 0.2) {
          nav.onPose(t, const Pose([0, 0, 0, 1], [2, 0, 0]), true);
          v.onDone?.call('cue${v.spoken.length - 1}');
        }
      }
      return (nav, v, poses, () => t);
    }

    void fix(NavigationController nav, double t) =>
        nav.onTracked(t, probability: 0.99, sigmaM: 0.1, frameAgreed: true, odomFromMap: Pose.identity);

    test('"Loading the map." is a needed text, and it is not said as an error', () {
      expect(speechLevelOf('loading'), SpeechLevel.needed);
      expect(spoken('loading', verbose: false), isTrue);
      expect(ServerWait.loadingSpoken, 'Loading the map.');
      expect(ServerWait.loadingSpoken.toLowerCase(), isNot(contains('error')));
      expect(ServerWait.loadingStatus.toLowerCase(), isNot(contains('error')));
    });

    test('nothing needs the position: the load is silent', () async {
      final (nav, v, poses, _) = await setup();
      poses(1);
      nav.mapLoading = true;
      poses(100);
      nav.mapLoading = false;
      fix(nav, 100);
      poses(105);
      expect(v.spoken, isEmpty);
    });

    test('Where am I? during the load: "Loading the map." one time, no "Still finding", then the answer', () async {
      final (nav, v, poses, now) = await setup();
      poses(1);
      nav.mapLoading = true;
      nav.whereAmI();
      expect(v.spoken, ['Loading the map.']);
      poses(100); // longer than the give-up time of a waiting request (90 s): it waits for the load
      expect(v.spoken, ['Loading the map.']);
      expect(nav.waitingForPosition, isTrue);
      nav.mapLoading = false;
      fix(nav, now());
      poses(103);
      expect(v.spoken.length, 2); // no second message for the fix: only the answer
      expect(v.spoken.last, startsWith('You are in the hallway.'));
      expect(v.spoken.join(' '), isNot(contains('Error')));
    });

    test('a load that started before the request: the request says it one time', () async {
      final (nav, v, poses, _) = await setup();
      nav.mapLoading = true;
      poses(20);
      expect(v.spoken, isEmpty);
      await nav.go(nav.destinations().firstWhere((d) => d.name == 'kitchen'));
      expect(v.spoken, ['Loading the map. Then I start directions to the kitchen.']);
      poses(60);
      expect(v.spoken.length, 1);
    });

    test('the load ends without a fix: the waiting request goes on with its normal guidance', () async {
      final (nav, v, poses, _) = await setup();
      poses(1);
      nav.mapLoading = true;
      nav.whereAmI();
      poses(120);
      nav.mapLoading = false; // the 2 minute limit
      poses(131);
      expect(v.spoken, ['Loading the map.', NavigationController.findingText]); // 10 s after the load
      poses(215);
      expect(v.spoken.last, startsWith('Position not found.')); // 90 s after the load
    });

    test('a second load says it again, one time', () async {
      final (nav, v, poses, _) = await setup();
      poses(1);
      nav.mapLoading = true;
      nav.whereAmI();
      poses(10);
      nav.mapLoading = false;
      poses(11);
      nav.mapLoading = true;
      poses(30);
      expect(v.spoken.where((t) => t == 'Loading the map.').length, 2);
    });

    test('no floor plan yet and the map loads: Where am I? says so, not "No floor plan"', () async {
      SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.invalid'});
      final config = await Config.load();
      final v = _Voice();
      final nav = NavigationController(api: PlaceframeApi(config, _Auth(config)), config: config, voice: v);
      nav.mapLoading = true;
      nav.whereAmI();
      expect(v.spoken, ['Loading the map. Ask again in a moment.']);
    });
  });

  group('the directions', () {
    final plan = NavPlan.fromJson(planJson());
    const good = LocState(known: true, tracking: true, probability: 0.99, fixAge: 0);
    const lost = LocState(known: true, tracking: false);

    test('"Tracking lost" waits while the server loads the map, and its 30 s start after the load', () {
      final e = GuidanceEngine(plan);
      final out = <Cue>[];
      void run(double t0, double t1, bool ok) {
        for (var t = t0; t < t1; t += 0.2) {
          out.addAll(e.update(t, p3: [2, 0, 0], forward3: [1, 0, 0], level: 0, loc: ok ? good : lost));
        }
      }

      e.setRoute(NavRoute.fromJson(lRoute(), plan), 0);
      run(0, 2, true);
      out.clear();
      e.waitingForMap = true;
      run(2, 110, false); // 108 s with no position: waiting, not lost
      expect(out.where((c) => c.text == GuidanceEngine.lostText), isEmpty);
      e.waitingForMap = false; // the limit, or the map is loaded and no frame agrees
      run(110, 139, false);
      expect(out.where((c) => c.text == GuidanceEngine.lostText), isEmpty);
      run(139, 142, false);
      expect(out.where((c) => c.text == GuidanceEngine.lostText).length, 1);
    });

    test('guiding and the position becomes uncertain during a load: "Loading the map." one time, no "Tracking lost"',
        () async {
      SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.invalid'});
      final config = await Config.load();
      PoiStore.defaultStorage = MemoryPoiStorage();
      final v = _Voice();
      final nav = NavigationController(api: PlaceframeApi(config, _Auth(config)), config: config, voice: v);
      nav.setPlan('test-guiding', planJson());
      var t = 0.0;
      void poses(double until) {
        for (; t < until; t += 0.2) {
          nav.onPose(t, const Pose([0, 0, 0, 1], [2, 0, 0]), true);
          v.onDone?.call('cue${v.spoken.length - 1}');
        }
      }

      nav.onTracked(0, probability: 0.99, sigmaM: 0.1, frameAgreed: true, odomFromMap: Pose.identity);
      poses(1);
      nav.destination = nav.destinations().firstWhere((d) => d.name == 'kitchen');
      nav.engine!.setRoute(NavRoute.fromJson(lRoute(), nav.plan!), t);
      expect(nav.guiding, isTrue);
      poses(3);
      nav.mapLoading = true; // the position is still certain: nothing is said yet
      poses(4);
      expect(v.spoken.where((s) => s == 'Loading the map.'), isEmpty);
      poses(115); // no fix for a long time: uncertain
      expect(nav.engine!.certain, isFalse);
      expect(v.spoken.where((s) => s == 'Loading the map.').length, 1);
      expect(v.spoken.where((s) => s == GuidanceEngine.lostText), isEmpty);
      expect(v.spoken.join(' '), isNot(contains('Error')));
    });
  });
}
