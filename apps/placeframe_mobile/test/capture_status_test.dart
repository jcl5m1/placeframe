// The capture screen (#718, #719, #728): two bars (upload, processing) from the map-updater's upload status, the
// status poll every second while the screen is shown, the "safe to delete" mark only on the served state, the
// auto-delete setting, the notes, and the parts that are gone (refresh, map choice, priors switch, Create map,
// Import from camera).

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
import 'package:placeframe_mobile/capture_upload.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:placeframe_mobile/localization.dart';
import 'package:placeframe_mobile/main.dart';
import 'package:placeframe_mobile/phone_device.dart';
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

const newMapStages = ['check', 'capture', 'reconstruct', 'publish', 'serve'];

// A server status of an upload (GET /uploads?ids=), complete, with [more] fields.
Map<String, dynamic> status([Map<String, dynamic> more = const {}]) => {
      'id': 'u1',
      'offset': 52000000,
      'size': 52000000,
      'state': 'uploaded',
      'complete': true,
      'source': 'phone',
      'stages': newMapStages,
      'done': <String>[],
      ...more,
    };

Map<String, dynamic> served([Map<String, dynamic> more = const {}]) => status({
      'job_state': 'succeeded',
      'done': newMapStages,
      'map_id': 'm1',
      'map_name': 'Lakehouse',
      'new_map': true,
      'served': {'ok': true, 'map_id': 'm1', 'active': true, 'edge': true, 'localizer': true, 'at': 1765000000, 'reason': null},
      'safe_to_delete': true,
      ...more,
    });

Map<String, dynamic> capture([Map<String, dynamic> more = const {}]) =>
    {'id': 'c1', 'name': 'phone capture 1', 'upload_id': 'u1', ...more};

void main() {
  // The User-Agent's device info is read one time and kept: each test reads it again in its own (fake) time.
  setUp(PhoneDevice.debugReset);

  group('captureProgress', () {
    test('not uploaded: both bars empty', () {
      final p = captureProgress({'id': 'c1', 'status': 'recorded'}, null);
      expect(p.upload.value, 0);
      expect(p.upload.label, 'Not uploaded yet');
      expect(p.processing.value, 0);
      expect(p.processing.label, 'Processing starts after the upload');
    });

    test('uploading: bytes the server has of the tar, as the web upload page', () {
      final t0 = DateTime(2026, 12, 8);
      final up = UploadProgress(100000000, startedAt: t0)..sent = 25000000;
      final p = captureProgress({'id': 'c1', 'status': 'uploading'}, up, now: t0.add(const Duration(seconds: 10)));
      expect(p.upload.value, 0.25);
      expect(p.upload.label, 'Uploading: 25.0 MB / 100.0 MB (25.0% · 2.5 MB/s · 30 s left)');
      up.sent = up.total;
      expect(captureProgress({'id': 'c1'}, up).upload.label, 'Uploading (waiting for the server)');
    });

    test('an interrupted upload: paused with the server offset; a failed one is red', () {
      final paused = captureProgress(
          capture({'up': status({'offset': 13000000, 'complete': false, 'state': 'uploading'})}), null).upload;
      expect(paused.value, 0.25);
      expect(paused.label, 'Upload paused: 13.0 MB / 52.0 MB (menu: continue)');
      final f = captureProgress(capture({'status': 'upload failed: no network'}), null).upload;
      expect(f.failed, isTrue);
      expect(f.label, 'Upload stopped: no network (menu: continue)');
      expect(captureProgress(capture({'up': status({'state': 'corrupt'})}), null).upload.failed, isTrue);
    });

    test('verifying, then uploaded', () {
      expect(captureProgress(capture({'up': status({'state': 'verifying'})}), null).upload.label, 'Checking the file');
      final p = captureProgress(capture({'up': status()}), null);
      expect(p.upload.label, 'Uploaded');
      expect(p.upload.done, isTrue);
    });

    test('queued (#719): the reason from the server, else the queue position', () {
      String label(Map<String, dynamic> more, {Object? held}) {
        final c = capture();
        applyUploadStatus(c, status(more), held: held);
        return captureProgress(c, null).processing.label;
      }

      expect(label({'job_state': 'queued', 'waiting_for': 'build: waiting for a free build worker; 2 jobs ahead'}),
          'Waiting to start: build: waiting for a free build worker; 2 jobs ahead');
      expect(label({'job_state': 'queued', 'queue_position': 0}), 'Waiting to start: next in the queue');
      expect(label({'job_state': 'queued', 'queue_position': 3}), 'Waiting to start: 3 jobs ahead');
      expect(label({'job_state': null}), 'Waiting to start');
      expect(label({'job_state': 'queued'}, held: 'maintenance'), 'Waiting to start: the processing is paused for now');
    });

    test('running: the stages done and the build counter as the server sends them', () {
      final c = capture({
        'up': status({
          'job_state': 'running',
          'done': ['check', 'capture'],
          'current': 'reconstruct',
          'progress': 'reconstructing 73/286',
          'build_progress': {'status': 'reconstructing', 'current': 143, 'total': 286},
        })
      });
      final p = captureProgress(c, null).processing;
      expect(p.value, closeTo((2 + 0.5) / 5, 1e-9));
      expect(p.label, 'Processing: reconstruct (step 3 of 5) · reconstructing 73/286');
    });

    test('built but not yet served: not done', () {
      final c = capture({
        'up': status({
          'job_state': 'succeeded',
          'done': ['check', 'capture', 'reconstruct', 'publish'],
          'current': 'serve',
          'served': {'active': true, 'edge': false}
        })
      });
      final p = captureProgress(c, null).processing;
      expect(p.done, isFalse);
      expect(p.label, startsWith('Map built; waiting to be served for localization'));
    });

    test('a merge that failed its serve-check: published inactive, served.reason shown, not safe to delete', () {
      final c = capture();
      applyUploadStatus(
          c,
          status({
            'job_state': 'succeeded',
            'done': ['check', 'capture', 'register', 'merge', 'reconstruct', 'publish'],
            'stages': ['check', 'capture', 'register', 'merge', 'reconstruct', 'publish', 'serve'],
            'served': {'ok': false, 'active': false, 'edge': false, 'reason': 'the serve-check localized 0 of 12 frames'},
            'safe_to_delete': false,
          }));
      final p = captureProgress(c, null).processing;
      expect(p.failed, isTrue);
      expect(p.label, 'Map built, not served: the serve-check localized 0 of 12 frames');
      expect(c['safe_to_delete'], isNull);
    });

    test('right after the last piece the status can say paused at 0: the bar keeps "Checking the file"', () {
      final c = capture({'sent_complete': true});
      applyUploadStatus(c, status({'state': 'paused', 'offset': 0, 'complete': false}));
      final p = captureProgress(c, null);
      expect(p.upload.label, 'Checking the file');
      expect(p.upload.value, 1);
      expect(LocalCapture(c).uploaded, isTrue); // no second upload starts
      expect(p.processing.label, 'Waiting to start');
      applyUploadStatus(c, status());
      expect(captureProgress(c, null).upload.label, 'Uploaded');
    });

    test('served: map ready, with its name', () {
      final p = captureProgress(capture({'up': served()}), null).processing;
      expect(p.value, 1);
      expect(p.done, isTrue);
      expect(p.label, 'Map ready: “Lakehouse”');
      expect(captureProgress(capture({'up': served({'new_map': false})}), null).processing.label,
          'Map ready: merged into “Lakehouse”');
    });

    test('failed: red, with the error', () {
      final p = captureProgress(capture({'up': status({'job_state': 'failed', 'error': 'too few frames'})}), null);
      expect(p.processing.failed, isTrue);
      expect(p.processing.label, 'Processing failed: too few frames');
    });

    test('a capture of the old upload path: its last text, not asked for again', () {
      final c = {'id': 'c1', 'reconstruction_id': 'r1', 'status': 'queued'};
      expect(captureProgress(c, null).processing.label, 'queued (not updated: older upload)');
      expect(needsPoll(c), isFalse);
    });
  });

  group('safe to delete', () {
    test('set only on job_state succeeded and served.edge true, and saved in the capture JSON', () {
      for (final s in [
        status(), // uploaded only
        status({'job_state': 'running', 'current': 'reconstruct'}),
        status({'job_state': 'failed', 'error': 'x'}),
        status({'job_state': 'succeeded', 'served': {'ok': false, 'active': true, 'edge': false}}), // built, not served
        status({'job_state': 'succeeded', 'served': {'ok': false, 'active': true, 'edge': null}}),
        // in the edge KV but the serve-check did not localize yet: not enough (contract v2)
        status({'job_state': 'succeeded', 'served': {'ok': false, 'active': true, 'edge': true}, 'safe_to_delete': false}),
        status({'job_state': 'succeeded'}), // partial: no served state
        status({'job_state': 'succeeded', 'served': null, 'safe_to_delete': false}),
        status({'job_state': 'failed', 'served': {'ok': true}, 'safe_to_delete': true}), // failed: never
      ]) {
        final c = capture();
        applyUploadStatus(c, s);
        expect(c['safe_to_delete'], isNull, reason: '$s');
        expect(needsPoll(c), s['job_state'] != 'failed', reason: '$s');
      }
      final c = capture();
      expect(applyUploadStatus(c, served()), isTrue);
      expect(c['safe_to_delete'], isTrue);
      expect(c['map_id'], 'm1');
      expect(needsPoll(c), isFalse); // done: no more requests
    });
  });

  testWidgets('CaptureProgressBars: two bars, upload and processing, with their labels', (tester) async {
    final c = capture({
      'up': status({'job_state': 'running', 'done': ['check'], 'current': 'capture'})
    });
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CaptureProgressBars(state: captureProgress(c, null)))));
    expect(find.byKey(const Key('upload-bar')), findsOneWidget);
    expect(find.byKey(const Key('processing-bar')), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNWidgets(2));
    expect(tester.widget<LinearProgressIndicator>(find.byKey(const Key('upload-indicator'))).value, 1);
    expect(tester.widget<LinearProgressIndicator>(find.byKey(const Key('processing-indicator'))).value, 0.2);
    expect(find.text('Uploaded'), findsOneWidget);
    expect(find.text('Processing: capture (step 2 of 5)'), findsOneWidget);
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
      expect(poller(tester).polling, isFalse);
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
    late Config config;
    late List<http.Request> asked;
    late Map<String, dynamic> answer;

    void writeCapture(String id, Map<String, dynamic> more) =>
        File('${docs.path}/captures/$id.json').writeAsStringSync(jsonEncode({
          'id': id,
          'name': 'phone capture $id',
          'recorded_at': '2026-12-08T02:14:04Z',
          'frames': 120,
          'tar': '${docs.path}/captures/$id.tar',
          'tar_bytes': 52000000,
          'has_location': true,
          'status': 'uploaded',
          ...more,
        }));

    setUp(() async {
      SharedPreferences.setMockInitialValues(
          {'serverUrl': 'https://pf.example', 'mapperUrl': 'https://pf.example/mapper/api'});
      config = await Config.load();
      PoiStore.defaultStorage = MemoryPoiStorage();
      docs = Directory.systemTemp.createTempSync('pf_capture_status');
      Directory('${docs.path}/captures').createSync();
      writeCapture('c1', {'upload_id': 'u1', 'upload_wanted': true, 'up': status(), 'notes': 'ground floor'});
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'), (call) async => docs.path);
      messenger.setMockMethodCallHandler(const MethodChannel('placeframe/ar'), (call) async => null);
      messenger.setMockMethodCallHandler(const MethodChannel('placeframe/voice/events'), (call) async => null);
      asked = [];
      answer = {
        'uploads': [
          status({'job_state': 'queued', 'waiting_for': 'build: waiting for a free build worker; 2 jobs ahead'})
        ],
        'held': null
      };
      final client = MockClient((req) async {
        asked.add(req);
        if (req.url.path == '/mapper/api/uploads' && req.method == 'GET') return http.Response(jsonEncode(answer), 200);
        if (req.url.path.endsWith('/info')) return http.Response('{"applied": ["location_note"]}', 200);
        return http.Response('[]', 200);
      });
      api = PlaceframeApi(config, _Auth(config), client: client);
      session = LocalizationSession(config: config, api: api, voice: _Voice(), clock: () => 0);
    });

    tearDown(() {
      session.dispose();
      docs.deleteSync(recursive: true);
    });

    Iterable<http.Request> statusRequests() =>
        asked.where((r) => r.method == 'GET' && r.url.path == '/mapper/api/uploads');

    Widget app(int tab, {void Function(String)? open}) => MaterialApp(
        home: Scaffold(
            body: IndexedStack(index: tab, children: [
          const Text('localize'),
          CaptureScreen(config: config, api: api, session: session, onOpenMap: open, unmetered: () async => true),
        ])));

    testWidgets('no refresh button, no map choice, no priors switch, no Create map, no Import from camera',
        (tester) async {
      await tester.pumpWidget(app(1));
      await tester.pump();
      expect(find.text('phone capture c1'), findsOneWidget);
      expect(find.byIcon(Icons.refresh), findsNothing);
      expect(find.text('Add to existing map'), findsNothing);
      expect(find.text('New map'), findsNothing);
      expect(find.text('Use AR poses as position priors'), findsNothing);
      expect(find.text('Import from camera'), findsNothing);
      expect(find.byKey(const Key('capture-notes')), findsOneWidget);
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      expect(find.text('Refresh status'), findsNothing);
      expect(find.text('Create map'), findsNothing);
      expect(find.text('Notes…'), findsOneWidget);
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the bars change by themselves every second while the tab is shown, and stop on another tab',
        (tester) async {
      await tester.pumpWidget(app(1));
      await tester.pump(const Duration(seconds: 1));
      expect(statusRequests().last.url.queryParameters['ids'], 'u1');
      expect(find.text('Uploaded'), findsOneWidget);
      expect(find.text('Waiting to start: build: waiting for a free build worker; 2 jobs ahead'), findsOneWidget);

      answer = {
        'uploads': [
          status({
            'job_state': 'running',
            'done': ['check', 'capture'],
            'current': 'reconstruct',
            'build_progress': {'status': 'reconstructing', 'current': 722, 'total': 16422}
          })
        ]
      };
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Processing: reconstruct (step 3 of 5)'), findsOneWidget);
      expect(tester.widget<LinearProgressIndicator>(find.byKey(const Key('processing-indicator'))).value,
          closeTo((2 + 722 / 16422) / 5, 1e-9));
      final saved = jsonDecode(File('${docs.path}/captures/c1.json').readAsStringSync()) as Map<String, dynamic>;
      expect((saved['up'] as Map)['current'], 'reconstruct');

      await tester.pumpWidget(app(0)); // another tab: no more requests
      final n = statusRequests().length;
      await tester.pump(const Duration(seconds: 5));
      expect(statusRequests().length, n);
      await tester.pumpWidget(app(1)); // shown again: a request at once
      await tester.pump();
      expect(statusRequests().length, n + 1);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('served: Safe to delete, Map ready and Open map; auto-delete is off by default: the files stay',
        (tester) async {
      String? opened;
      answer = {'uploads': [served()]};
      expect(config.autoDeleteServedCaptures, isFalse);
      await tester.pumpWidget(app(1, open: (id) => opened = id));
      await tester.pump(const Duration(seconds: 1));
      expect(tester.widget<CheckboxListTile>(find.byKey(const Key('auto-delete'))).value, isFalse);
      expect(find.byKey(const Key('safe-to-delete')), findsOneWidget);
      expect(find.text('Map ready: “Lakehouse”'), findsOneWidget);
      final saved = jsonDecode(File('${docs.path}/captures/c1.json').readAsStringSync()) as Map<String, dynamic>;
      expect(saved['safe_to_delete'], isTrue);
      await tester.ensureVisible(find.byKey(const Key('open-map')));
      await tester.tap(find.byKey(const Key('open-map')));
      expect(opened, 'm1');
      await tester.pump(const Duration(seconds: 3));
      expect(File('${docs.path}/captures/c1.json').existsSync(), isTrue);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('auto-delete on: the capture is deleted when its map is served, with a notice; the setting is saved',
        (tester) async {
      await tester.pumpWidget(app(1));
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.byKey(const Key('auto-delete')));
      await tester.pump();
      expect(config.autoDeleteServedCaptures, isTrue);
      expect((await SharedPreferences.getInstance()).getBool('autoDeleteServedCaptures'), isTrue);
      await tester.pump(const Duration(seconds: 2)); // queued: not deleted
      expect(File('${docs.path}/captures/c1.json').existsSync(), isTrue);
      answer = {'uploads': [served()]};
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(File('${docs.path}/captures/c1.json').existsSync(), isFalse);
      expect(find.text('phone capture c1'), findsNothing);
      expect(find.text('Deleted from the phone (map served): phone capture c1'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('notes: edited after the upload, sent to the upload record', (tester) async {
      await tester.pumpWidget(app(1));
      await tester.pump();
      expect(find.textContaining('Notes: ground floor'), findsOneWidget);
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Notes…'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('notes-field')), 'second floor,\nnear the stairs');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      final info = asked.where((r) => r.url.path == '/mapper/api/uploads/u1/info').single;
      expect(jsonDecode(info.body), {'location_note': 'second floor, near the stairs'});
      final saved = jsonDecode(File('${docs.path}/captures/c1.json').readAsStringSync()) as Map<String, dynamic>;
      expect(saved['notes'], 'second floor,\nnear the stairs');
      expect(saved.containsKey('notes_dirty'), isFalse);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('CaptureSync', () {
    late Directory docs;
    late PlaceframeApi api;
    late Map<String, dynamic> answer;
    late List<String> deleted;
    late CaptureSync sync;

    setUp(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues(
          {'serverUrl': 'https://pf.example', 'mapperUrl': 'https://pf.example/mapper/api'});
      final config = await Config.load();
      docs = Directory.systemTemp.createTempSync('pf_capture_sync');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'), (call) async => docs.path);
      api = PlaceframeApi(config, _Auth(config), client: MockClient((req) async => http.Response(jsonEncode(answer), 200)));
      deleted = [];
      sync = CaptureSync(api, delete: (id) async => deleted.add(id));
    });

    tearDown(() => docs.deleteSync(recursive: true));

    test('no delete when the setting is off, also when served', () async {
      final c = LocalCapture(capture());
      answer = {'uploads': [served()]};
      expect(await sync.poll([c], autoDelete: false), isEmpty);
      expect(deleted, isEmpty);
      expect(c.safeToDelete, isTrue);
    });

    test('on: delete only on the served state', () async {
      final c = LocalCapture(capture());
      for (final s in [
        status(),
        status({'job_state': 'running', 'current': 'reconstruct'}),
        status({'job_state': 'succeeded', 'served': {'active': true, 'edge': false}}),
      ]) {
        answer = {'uploads': [s]};
        expect(await sync.poll([c], autoDelete: true), isEmpty);
      }
      expect(deleted, isEmpty);
      answer = {'uploads': [served()]};
      expect(await sync.poll([c], autoDelete: true), ['phone capture 1']);
      expect(deleted, ['c1']);
    });

    test('on: no delete on a failed build', () async {
      final c = LocalCapture(capture());
      answer = {'uploads': [status({'job_state': 'failed', 'error': 'too few frames'})]};
      expect(await sync.poll([c], autoDelete: true), isEmpty);
      expect(await sync.poll([c], autoDelete: true), isEmpty);
      expect(deleted, isEmpty);
      expect(c.safeToDelete, isFalse);
    });

    test('auto-delete is off by default (app settings)', () async {
      SharedPreferences.setMockInitialValues({});
      expect((await Config.load()).autoDeleteServedCaptures, isFalse);
    });
  });
}
