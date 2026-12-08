// The capture screen's two bars (upload, processing) and its status poll every second while it is shown (#718).

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/capture_status.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:placeframe_mobile/localization.dart';
import 'package:placeframe_mobile/main.dart';
import 'package:placeframe_mobile/poi.dart';
import 'package:placeframe_mobile/voice.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Auth extends Auth {
  _Auth(super.config);
  @override
  Future<String> token() async => 'token';
}

class _Voice extends Voice {
  @override
  Future<bool> speak(String text, String id, {double rate = 1.0}) async => true;
}

Map<String, dynamic> _uploaded(Map<String, dynamic> rec) =>
    {'id': 'c1', 'capture_session_id': 's1', 'reconstruction_id': 'r1', 'rec': rec};

void main() {
  group('captureProgress', () {
    test('not uploaded: both bars empty', () {
      final p = captureProgress({'id': 'c1', 'status': 'recorded'}, null);
      expect(p.upload.value, 0);
      expect(p.upload.label, 'Not uploaded yet');
      expect(p.processing.value, 0);
      expect(p.processing.label, 'Processing starts after the upload');
    });

    test('uploading: bytes sent of the tar, as the web upload page', () {
      final t0 = DateTime(2026, 12, 8);
      final up = UploadProgress(100000000, startedAt: t0)..sent = 25000000;
      final p = captureProgress({'id': 'c1', 'status': 'uploading'}, up, now: t0.add(const Duration(seconds: 10)));
      expect(p.upload.value, 0.25);
      expect(p.upload.label, 'Uploading: 25.0 MB / 100.0 MB (25.0% · 2.5 MB/s · 30 s left)');
      up.sent = up.total;
      expect(captureProgress({'id': 'c1'}, up).upload.label, 'Uploading (waiting for the server)');
    });

    test('an upload that stopped (the app closed) or failed is red', () {
      expect(captureProgress({'id': 'c1', 'status': 'uploading'}, null).upload.failed, isTrue);
      final f = captureProgress({'id': 'c1', 'status': 'upload failed: no network'}, null).upload;
      expect(f.failed, isTrue);
      expect(f.label, 'Upload stopped: no network');
    });

    test('queued: the reason from the server (waiting_for), else the place in the queue', () {
      final p = captureProgress(
          _uploaded({'status': 'queued', 'waiting_for': 'waiting for the reconstruction worker; 2 jobs ahead'}), null);
      expect(p.upload.value, 1);
      expect(p.upload.label, 'Uploaded');
      expect(p.processing.value, 0);
      expect(p.processing.label, 'Waiting to start: waiting for the reconstruction worker; 2 jobs ahead');
      expect(captureProgress(_uploaded({'status': 'queued', 'queue_position': 3}), null).processing.label,
          'Waiting to start: number 3 in the queue');
      expect(captureProgress(_uploaded({'status': 'queued'}), null).processing.label, 'Waiting to start');
    });

    test('running: the server numbers as they are', () {
      final p = captureProgress(
          _uploaded({'status': 'reconstructing', 'progress_current': 722, 'progress_total': 16422}), null);
      expect(p.processing.value, closeTo(722 / 16422, 1e-9));
      expect(p.processing.label, 'Processing: reconstructing 722/16422 (4%)');
      expect(captureProgress(_uploaded({'status': 'extracting_features'}), null).processing.value, isNull);
    });

    test('the end: map ready, or failed in red', () {
      expect(captureProgress(_uploaded({'status': 'succeeded'}), null).processing.label,
          'Processing done: create the map (menu)');
      expect(captureProgress({..._uploaded({'status': 'succeeded'}), 'map_id': 'm1'}, null).processing.label, 'Map ready');
      final f = captureProgress(_uploaded({'status': 'failed', 'error': 'too few frames'}), null).processing;
      expect(f.failed, isTrue);
      expect(f.label, 'Processing failed: too few frames');
    });

    test('a merge job: the stages done of all its stages', () {
      final c = {
        'id': 'c1',
        'capture_session_id': 's1',
        'merge_job': 'j1',
        'target_map_name': 'Lakehouse',
        'job': {'state': 'running', 'current': 'register', 'stages': ['ingest', 'register', 'merge', 'tiles'], 'done': ['ingest']},
      };
      final p = captureProgress(c, null).processing;
      expect(p.value, 0.25);
      expect(p.label, 'Processing: register (2 of 4)');
      c['job'] = {'state': 'queued', 'waiting_for': 'next for the small-job worker'};
      expect(captureProgress(c, null).processing.label, 'Waiting to start: next for the small-job worker');
      c['job'] = {'state': 'succeeded'};
      expect(captureProgress(c, null).processing.label, 'Map ready: merged into Lakehouse');
    });

    test('needsPoll: only uploaded captures whose processing has not ended', () {
      expect(needsPoll({'id': 'c1'}), isFalse);
      expect(needsPoll(_uploaded({'status': 'queued'})), isTrue);
      expect(needsPoll(_uploaded({'status': 'reconstructing'})), isTrue);
      expect(needsPoll(_uploaded({'status': 'succeeded'})), isFalse);
      expect(needsPoll(_uploaded({'status': 'failed'})), isFalse);
      expect(needsPoll({'id': 'c1', 'reconstruction_id': 'r1', 'status': 'queued'}), isTrue); // saved before #718
      expect(needsPoll({'id': 'c1', 'reconstruction_id': 'r1', 'status': 'map created'}), isFalse);
      expect(needsPoll({'id': 'c1', 'merge_job': 'j1', 'job': {'state': 'running'}}), isTrue);
      expect(needsPoll({'id': 'c1', 'merge_job': 'j1', 'job': {'state': 'succeeded'}}), isFalse);
    });
  });

  testWidgets('CaptureProgressBars: two bars, upload and processing, with their labels', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: CaptureProgressBars(
                state: captureProgress(
                    _uploaded({'status': 'reconstructing', 'progress_current': 50, 'progress_total': 200}), null)))));
    expect(find.byKey(const Key('upload-bar')), findsOneWidget);
    expect(find.byKey(const Key('processing-bar')), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNWidgets(2));
    expect(tester.widget<LinearProgressIndicator>(find.byKey(const Key('upload-indicator'))).value, 1);
    expect(tester.widget<LinearProgressIndicator>(find.byKey(const Key('processing-indicator'))).value, 0.25);
    expect(find.text('Uploaded'), findsOneWidget);
    expect(find.text('Processing: reconstructing 50/200 (25%)'), findsOneWidget);
  });

  group('StatusPoller', () {
    late int ticks;
    Future<void> tick() async => ticks++;
    setUp(() => ticks = 0);

    StatusPollerState poller(WidgetTester tester) =>
        tester.state<StatusPollerState>(find.byType(StatusPoller, skipOffstage: false));

    testWidgets('a tick at once and then every 1 s while shown; stops on a hidden tab, starts again when shown',
        (tester) async {
      Widget app(int tab) => MaterialApp(
          home: IndexedStack(index: tab, children: [
            const Text('other tab'),
            StatusPoller(onTick: tick, child: const Text('captures')),
          ]));
      await tester.pumpWidget(app(1));
      expect(poller(tester).polling, isTrue);
      expect(ticks, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(ticks, 2);
      await tester.pump(const Duration(seconds: 3));
      expect(ticks, 5);

      await tester.pumpWidget(app(0)); // the other tab
      expect(poller(tester).polling, isFalse);
      await tester.pump(const Duration(seconds: 5));
      expect(ticks, 5);

      await tester.pumpWidget(app(1)); // back: a tick at once
      expect(poller(tester).polling, isTrue);
      expect(ticks, 6);
      await tester.pump(const Duration(seconds: 1));
      expect(ticks, 7);
    });

    testWidgets('stops when the app goes to the background and when a screen covers it', (tester) async {
      await tester.pumpWidget(MaterialApp(home: StatusPoller(onTick: tick, child: const Text('captures'))));
      expect(ticks, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      expect(poller(tester).polling, isFalse);
      await tester.pump(const Duration(seconds: 5));
      expect(ticks, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(poller(tester).polling, isTrue);
      expect(ticks, 2);

      // A route over the screen.
      final nav = tester.state<NavigatorState>(find.byType(Navigator));
      nav.push(MaterialPageRoute<void>(builder: (_) => const Text('settings')));
      await tester.pumpAndSettle();
      expect(find.byType(StatusPoller, skipOffstage: false), findsOneWidget);
      expect(tester.state<StatusPollerState>(find.byType(StatusPoller, skipOffstage: false)).polling, isFalse);
      final before = ticks;
      await tester.pump(const Duration(seconds: 5));
      expect(ticks, before);
      nav.pop();
      await tester.pumpAndSettle();
      expect(poller(tester).polling, isTrue);
      expect(ticks, before + 1);
    });

    testWidgets('a slow request: no second tick starts while one runs', (tester) async {
      var running = 0, most = 0;
      Future<void> slow() async {
        running++;
        most = running > most ? running : most;
        await Future<void>.delayed(const Duration(milliseconds: 2500));
        running--;
      }

      await tester.pumpWidget(MaterialApp(home: StatusPoller(onTick: slow, child: const Text('captures'))));
      await tester.pump(const Duration(seconds: 6));
      expect(most, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    });
  });

  group('CaptureScreen', () {
    late Directory docs;
    late LocalizationSession session;
    late PlaceframeApi api;
    late List<String> asked;
    late Map<String, dynamic> rec;

    setUp(() async {
      SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.example', 'mapperUrl': ''});
      final config = await Config.load();
      PoiStore.defaultStorage = MemoryPoiStorage();
      docs = Directory.systemTemp.createTempSync('pf_capture_status');
      Directory('${docs.path}/captures').createSync();
      File('${docs.path}/captures/c1.json').writeAsStringSync(jsonEncode({
        'id': 'c1',
        'name': 'phone capture 1',
        'recorded_at': '2026-12-08T02:14:04Z',
        'frames': 120,
        'tar': '${docs.path}/captures/c1.tar',
        'tar_bytes': 52000000,
        'has_location': true,
        'capture_session_id': 's1',
        'reconstruction_id': 'faf840e0',
        'status': 'queued',
      }));
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'), (call) async => docs.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('placeframe/ar'), (call) async => null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('placeframe/voice/events'), (call) async => null);
      asked = [];
      rec = {'id': 'faf840e0', 'status': 'queued', 'waiting_for': 'the reconstruction worker builds another map'};
      final client = MockClient((req) async {
        asked.add(req.url.path);
        if (req.url.path == '/reconstructions/faf840e0') return http.Response(jsonEncode(rec), 200);
        if (req.url.path == '/localization-maps') return http.Response('[]', 200);
        return http.Response('[]', 200);
      });
      api = PlaceframeApi(config, _Auth(config), client: client);
      session = LocalizationSession(config: config, api: api, voice: _Voice(), clock: () => 0);
    });

    tearDown(() {
      session.dispose();
      docs.deleteSync(recursive: true);
    });

    testWidgets('no refresh button; the bars change by themselves every second while the tab is shown',
        (tester) async {
      Widget app(int tab) => MaterialApp(
          home: Scaffold(
              body: IndexedStack(index: tab, children: [
            const Text('localize'),
            CaptureScreen(config: session.config, api: api, session: session),
          ])));
      await tester.pumpWidget(app(1));
      await tester.pump();
      expect(find.text('phone capture 1'), findsOneWidget);
      expect(find.byIcon(Icons.refresh), findsNothing);
      expect(find.byKey(const Key('upload-bar')), findsOneWidget);
      expect(find.byKey(const Key('processing-bar')), findsOneWidget);

      // The menu has no "Refresh status".
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      expect(find.text('Refresh status'), findsNothing);
      expect(find.text('Delete from device'), findsOneWidget);
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();

      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Uploaded'), findsOneWidget);
      expect(find.text('Waiting to start: the reconstruction worker builds another map'), findsOneWidget);

      rec = {'id': 'faf840e0', 'status': 'reconstructing', 'progress_current': 722, 'progress_total': 16422};
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Processing: reconstructing 722/16422 (4%)'), findsOneWidget);
      expect(tester.widget<LinearProgressIndicator>(find.byKey(const Key('processing-indicator'))).value,
          closeTo(722 / 16422, 1e-9));
      final saved = jsonDecode(File('${docs.path}/captures/c1.json').readAsStringSync()) as Map<String, dynamic>;
      expect((saved['rec'] as Map)['progress_current'], 722);

      // Another tab: no more requests.
      await tester.pumpWidget(app(0));
      final n = asked.where((p) => p.startsWith('/reconstructions/')).length;
      await tester.pump(const Duration(seconds: 5));
      expect(asked.where((p) => p.startsWith('/reconstructions/')).length, n);
      // Shown again: a request at once.
      await tester.pumpWidget(app(1));
      await tester.pump();
      expect(asked.where((p) => p.startsWith('/reconstructions/')).length, n + 1);
    });
  });
}
