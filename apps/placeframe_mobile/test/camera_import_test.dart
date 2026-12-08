import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/camera_import.dart';
import 'package:placeframe_mobile/consent.dart';
import 'package:placeframe_mobile/import_queue.dart';
import 'package:placeframe_mobile/import_speech.dart';
import 'package:placeframe_mobile/speech_level.dart';
import 'package:placeframe_mobile/upload_info.dart';
import 'package:placeframe_mobile/voice_command.dart';

import 'import_queue_fake.dart';

// Import from camera: the list's rules, the spoken texts, and the screen against a fake native side.

final now = DateTime(2026, 12, 5, 16, 0);
int at(int day, int hour, int minute) => DateTime(2026, 12, day, hour, minute).millisecondsSinceEpoch;

CameraRecording rec({String name = 'VID_1.insv', int? ms, int size = 2 << 30, double? seconds = 720, bool supported = true,
        String? queue, String? server, String? job}) =>
    CameraRecording(path: '/c/$name', name: name, size: size, modifiedMs: ms ?? at(5, 14, 5), durationS: seconds,
        supported: supported, queueState: queue, serverStatus: server, serverJobState: job);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('the list', () {
    test('the state of a recording comes from the queue of the phone, then from the server', () {
      expect(rec().state, RecState.fresh);
      expect(rec(server: 'new').state, RecState.fresh);
      expect(rec(server: 'paused').state, RecState.fresh);
      expect(rec(queue: 'selected').state, RecState.copying);
      expect(rec(queue: 'copying').state, RecState.copying);
      expect(rec(queue: 'copy_waiting').state, RecState.waitsForCamera);
      expect(rec(queue: 'copied').state, RecState.onPhone);
      expect(rec(queue: 'upload_waiting').state, RecState.onPhone);
      expect(rec(queue: 'paused').state, RecState.onPhone);
      expect(rec(queue: 'uploading').state, RecState.uploading);
      expect(rec(queue: 'processing').state, RecState.uploaded);
      expect(rec(queue: 'done').state, RecState.mapReady);
      expect(rec(server: 'uploaded').state, RecState.uploaded);
      expect(rec(server: 'uploaded', job: 'running').state, RecState.uploaded);
      expect(rec(server: 'uploaded', job: 'succeeded').state, RecState.mapReady);
      // The phone's queue wins: the copy is on this phone.
      expect(rec(queue: 'copied', server: 'new').state, RecState.onPhone);
      expect(rec(supported: false).state, RecState.notSupported);
      expect(recStateText(RecState.fresh), 'New');
      expect(recStateText(RecState.onPhone), 'On this phone');
      expect(recStateText(RecState.uploaded), 'Uploaded');
    });

    test('new recordings of 30 seconds or longer are selected, others are not', () {
      expect(rec(seconds: 30).selectedByDefault, isTrue);
      expect(rec(seconds: 720).selectedByDefault, isTrue);
      expect(rec(seconds: 29.9).selectedByDefault, isFalse);
      expect(rec(seconds: 20).selectable, isTrue); // the user can select a short one
      expect(rec(queue: 'copied').selectedByDefault, isFalse);
      expect(rec(server: 'uploaded').selectedByDefault, isFalse);
      expect(rec(server: 'uploaded').selectable, isFalse);
      expect(rec(supported: false).selectedByDefault, isFalse);
      expect(rec(supported: false).selectable, isFalse);
      // No duration from the camera: an estimate from the size.
      expect(rec(seconds: null, size: 2 << 30).selectedByDefault, isTrue);
      expect(rec(seconds: null, size: 100 << 20).selectedByDefault, isFalse);
    });

    test('a recording is one sentence', () {
      expect(recordingSentence(rec(size: (6.2 * (1 << 30)).round()), selected: true, now: now),
          'Today 14:05, 12 minutes, 6.2 gigabytes, new, selected.');
      expect(recordingSentence(rec(ms: at(4, 9, 30), seconds: 20), selected: false, now: now),
          'Yesterday 09:30, 20 seconds, 2.0 gigabytes, new, not selected.');
      expect(recordingSentence(rec(ms: at(1, 8, 0), queue: 'copied'), selected: false, now: now),
          '1 December 08:00, 12 minutes, 2.0 gigabytes, on this phone.');
      expect(recordingSentence(rec(server: 'uploaded'), selected: false, now: now), 'Today 14:05, 12 minutes, 2.0 gigabytes, uploaded.');
      expect(recordingSentence(rec(seconds: null, size: 9 << 30), selected: true, now: now, serverKnown: false),
          'Today 14:05, about 13 minutes, 9.0 gigabytes, new, server state not known, selected.');
      expect(recordingSentence(rec(supported: false), selected: false, now: now),
          'Today 14:05, 12 minutes, 2.0 gigabytes, not supported yet.');
      expect(recordingTime(DateTime(2025, 3, 9, 7, 5).millisecondsSinceEpoch, now), '9 March 2025 07:05');
      expect(recordingLength(rec(seconds: 75)), '1 minute');
    });

    test('the line above the list and the order', () {
      expect(selectionSummary(3, (14.8 * (1 << 30)).round(), 61 << 30), '3 selected, 14.8 GB. Free on this phone: 61.0 GB.');
      expect(selectionSummary(0, 0, 61 << 30), 'Nothing selected. Free on this phone: 61.0 GB.');
      final sorted = sortRecordings([rec(name: 'a', ms: 1), rec(name: 'c', ms: 3), rec(name: 'b', ms: 2)]);
      expect([for (final r in sorted) r.name], ['c', 'b', 'a']);
    });
  });

  group('the spoken texts', () {
    test('each step has a text', () {
      expect(ImportText.searching, 'Turn the camera on and keep it near the phone. Searching for the camera.');
      expect(ImportText.found('X5'), 'Found: X5. Connecting.');
      expect(ImportText.connected('X5', 80, 5, 3, 3, (14.8 * (1 << 30)).round()),
          'Connected to the X5. Battery 80 percent. 5 recordings, 3 are new. 3 selected, 14.8 gigabytes.');
      expect(ImportText.connected('X5', null, 1, 1, 0, 0), 'Connected to the X5. 1 recording, 1 is new. Nothing is selected.');
      expect(ImportText.connected('X5', 50, 2, 0, 0, 0), 'Connected to the X5. Battery 50 percent. 2 recordings, none is new. Nothing is selected.');
      expect(ImportText.connected('X5', 50, 0, 0, 0, 0), 'Connected to the X5. Battery 50 percent. No recordings on the camera.');
      expect(ImportText.lowBattery(12), 'Camera battery 12 percent. Connect the camera to power.');
      // 13.5 GB at 25 MB/s is 9 minutes.
      expect(ImportText.started(3, 13500000000), 'Copying 3 recordings from the camera. About 9 minutes. Keep the camera on and near the phone.');
      expect(ImportText.started(1, 1000), 'Copying 1 recording from the camera. About 1 minute. Keep the camera on and near the phone.');
    });

    test('before each Android dialog: what comes and which button to choose', () {
      expect(ImportText.dialog('wifi_join'), 'Android now asks to connect to the camera. Choose Connect.');
      expect(ImportText.dialog('notifications'), 'Android now asks to send notifications. Choose Allow.');
      for (final kind in ['notifications', 'bluetooth_permission', 'wifi_join', 'folder_picker', 'other']) {
        expect(ImportText.dialog(kind), contains(RegExp(r'[Cc]hoose (Allow|Connect|Use this folder)')), reason: kind);
      }
    });

    test('the end of the copy', () {
      expect(ImportText.copyEnd(reason: 'done', copied: 3, total: 3),
          'All 3 recordings are on the phone. You can turn the camera off. The upload starts when the phone is on Wi-Fi.');
      expect(ImportText.copyEnd(reason: 'done', copied: 1, total: 1),
          'The recording is on the phone. You can turn the camera off. The upload starts when the phone is on Wi-Fi.');
      expect(ImportText.copyEnd(reason: 'done', copied: 2, total: 3, failed: 1),
          '2 of 3 recordings are on the phone. 1 recording could not be copied. Open Import status for the reason. '
          'You can turn the camera off. The upload starts when the phone is on Wi-Fi.');
      expect(ImportText.copyEnd(reason: 'camera_gone', copied: 1, total: 3),
          'The camera is not connected. 1 of 3 recordings is on the phone. Turn the camera on and open Import to continue.');
      expect(ImportText.copyEnd(reason: 'camera_gone', copied: 0, total: 2, cable: true),
          'The camera is not connected. 0 of 2 recordings are on the phone. Connect the cable again and open Import to continue.');
      expect(ImportText.copyEnd(reason: 'storage_full', copied: 1, total: 2),
          "The phone's storage is full. 1 of 2 recordings is on the phone. Make space on the phone and open Import to continue.");
    });

    test('the cue keys: steps are always said, progress only with verbose speech', () {
      expect(speechLevelOf('import'), SpeechLevel.needed);
      expect(speechLevelOf('import:progress'), SpeechLevel.verbose);
      expect(speechLevelOf('import:confirm'), SpeechLevel.verbose);
    });

    test('a row of the copy: progress marks only, and nothing for a wait', () {
      QueueRow r(String state, int copied, {String? code}) =>
          QueueRow(id: 1, name: 'VID_1.insv', size: 1000, state: state, copiedBytes: copied, errorCode: code, fromCamera: true);
      expect(spokenChange(r('copying', 200), r('copying', 300)), (text: 'Copying VID_1.insv. 25 percent.', key: 'import:progress'));
      expect(spokenChange(r('copying', 300), r('copying', 400)), isNull);
      expect(spokenChange(r('selected', 0), r('copying', 0)), isNull);
      // The end of the copy is said one time for all rows (the phase event), not for each row.
      expect(spokenChange(r('copying', 900), r('copied', 1000)), isNull);
      expect(spokenChange(r('copying', 500), r('copy_waiting', 500, code: 'camera_gone')), isNull);
      expect(spokenChange(r('copied', 1000), r('upload_waiting', 1000)), isNull);
      expect(spokenChange(r('copying', 900), r('failed', 0, code: 'bad_copy'))!.key, 'import');
      expect(rowStatus(r('copying', 640)), 'Copying from the camera, 64 percent');
      expect(rowStatus(r('copy_waiting', 500)), 'Waits for the camera, 50 percent copied');
      expect(rowStatus(r('paused', 500)), 'Paused, 50 percent copied from the camera');
    });

    test('the voice commands', () {
      for (final s in ['import from camera', 'Import from the camera.', 'import recordings', 'import from my insta360',
        'copy the recordings from the camera', 'start import', 'import']) {
        expect(VoiceCommand.parse(s).kind, VoiceCommandKind.importFromCamera, reason: s);
      }
      for (final s in ['import status', 'upload status', 'how is the import going', 'show the uploads', 'show me the import status']) {
        expect(VoiceCommand.parse(s).kind, VoiceCommandKind.importStatus, reason: s);
      }
      expect(VoiceCommand.parse('take me to the kitchen').kind, VoiceCommandKind.goTo);
      expect(VoiceCommand.parse('where am i').kind, VoiceCommandKind.whereAmI);
      expect(VoiceCommand.helpText, contains('Import from camera'));
      expect(VoiceCommand.helpText, contains('Import status'));
    });
  });

  group('the screen', () {
    late FakeTransfer fake;
    late ImportQueue queue;
    late List<String> said; // "key|text"
    late List<String> order; // spoken lines and Android dialogs, in order
    late List<String> announced; // TalkBack announcements
    var notificationsNeeded = false;
    var statusOpened = 0;

    // The queue listens inside the test body, so its events come in the test's own time.
    Future<void> startQueue() async {
      queue = fake.queue();
      await queue.start();
      addTearDown(queue.dispose);
    }

    setUp(() {
      fake = FakeTransfer();
      said = [];
      order = [];
      announced = [];
      notificationsNeeded = false;
      statusOpened = 0;
      fake.rec('VID_20261205_140500_00_003.insv', at(5, 14, 5), size: 6 << 30);
      fake.rec('VID_20261205_100000_00_002.insv', at(5, 10, 0), size: 4 << 30);
      fake.rec('VID_20261204_090000_00_001.insv', at(4, 9, 0), size: 1 << 30, seconds: 20);
      fake.rec('VID_20261203_090000_00_000.insv', at(3, 9, 0));
      fake.rec('VID_20261202_090000_00_009.insv', at(2, 9, 0), supported: false);
      fake.serverCheckBody = jsonEncode([
        {'name': 'VID_20261203_090000_00_000.insv', 'size': 2 << 30, 'status': 'uploaded', 'job_state': 'succeeded', 'map_name': 'Lakehouse'},
        {'name': 'VID_20261205_140500_00_003.insv', 'size': 6 << 30, 'status': 'new'},
      ]);
    });

    ImportEnv env() => ImportEnv(
        camera: CameraImport(queue),
        say: (text, key) {
          said.add('$key|$text');
          order.add('say: $text');
        },
        sayAndWait: (text, key) async {
          said.add('$key|$text');
          order.add('say: $text');
        },
        server: () => 'https://pf.test/mapper/api',
        user: () => 'ann',
        notificationsNeeded: () async => notificationsNeeded,
        askNotifications: () async => order.add('dialog: notifications'),
        openStatus: (_) => statusOpened++,
        testCamera: true,
        announce: announced.add,
        now: () => now);

    Future<void> open(WidgetTester tester) async {
      await startQueue();
      tester.view.physicalSize = const Size(1080, 12000);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: ImportScreen(env: env())));
      await tester.pumpAndSettle();
    }

    List<String> needed() => [for (final s in said) if (s.startsWith('import|')) s.substring(7)];

    testWidgets('connect, the list, the selection and Start', (tester) async {
      final handle = tester.ensureSemantics();
      await open(tester);
      expect(needed(), [
        ImportText.searching,
        'Found: X5. Connecting.',
        'Connected to the X5. Battery 80 percent. 5 recordings, 3 are new. 2 selected, 10.0 gigabytes.',
      ]);
      expect(find.text('2 selected, 10.0 GB. Free on this phone: 61.0 GB.'), findsOneWidget);
      // Each recording is one sentence, newest first.
      expect(find.bySemanticsLabel('Today 14:05, 12 minutes, 6.0 gigabytes, new, selected.'), findsOneWidget);
      expect(find.bySemanticsLabel('Today 10:00, 12 minutes, 4.0 gigabytes, new, selected.'), findsOneWidget);
      expect(find.bySemanticsLabel('Yesterday 09:00, 20 seconds, 1.0 gigabytes, new, not selected.'), findsOneWidget);
      expect(find.bySemanticsLabel('3 December 09:00, 12 minutes, 2.0 gigabytes, map ready.'), findsOneWidget);
      expect(find.bySemanticsLabel('2 December 09:00, 12 minutes, 2.0 gigabytes, not supported yet.'), findsOneWidget);
      // Each control is at least 88 dp high.
      for (final label in ['Today 14:05, 12 minutes, 6.0 gigabytes, new, selected.',
        'Start import, 2 recordings, 10.0 gigabytes', 'Import status']) {
        expect(tester.getSize(find.bySemanticsLabel(label)).height, greaterThanOrEqualTo(88), reason: label);
      }
      for (final text in ['Keep the copies on this phone after the upload']) {
        expect(tester.getSize(find.ancestor(of: find.text(text), matching: find.byType(SwitchListTile))).height, greaterThanOrEqualTo(88));
      }
      // #545: no map question before the start; one line says that the server picks the map by GPS.
      for (final gone in ['Where the recordings go', 'Choose a map myself', 'Create a new map', 'Pick the map by GPS',
        'Name for the new map (optional)', 'Make the updated map the active one']) {
        expect(find.text(gone), findsNothing, reason: gone);
      }
      expect(find.bySemanticsLabel(mapByGpsLine), findsOneWidget);
      // Uploads use Wi-Fi only: no choice for mobile data.
      for (final gone in ['Upload on', 'Wi-Fi only', 'Wi-Fi and mobile data']) {
        expect(find.bySemanticsLabel(gone), findsNothing, reason: gone);
      }
      expect(find.text(uploadsOnWifiLine), findsOneWidget);

      // The user adds the short recording.
      await tester.tap(find.bySemanticsLabel('Yesterday 09:00, 20 seconds, 1.0 gigabytes, new, not selected.'));
      await tester.pump();
      expect(find.bySemanticsLabel('Yesterday 09:00, 20 seconds, 1.0 gigabytes, new, selected.'), findsOneWidget);
      expect(said.last, 'import:confirm|Selected. 3 selected, 11.0 gigabytes.');
      // A recording that is on the server cannot be selected.
      await tester.tap(find.bySemanticsLabel('3 December 09:00, 12 minutes, 2.0 gigabytes, map ready.'));
      await tester.pump();
      expect(find.text('3 selected, 11.0 GB. Free on this phone: 61.0 GB.'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Start import, 3 recordings, 11.0 gigabytes'));
      await tester.pumpAndSettle();
      final a = fake.lastEnqueueCamera!;
      expect((a['paths'] as List).length, 3);
      expect(a['target'], {'map_id': 'gps', 'new_map': false, 'folder': ''});
      expect(a['new_name'], '');
      expect(a['replace'], isFalse);
      expect(a['keep_copy'], isFalse);
      expect(a['server'], 'https://pf.test/mapper/api');
      expect(a['user'], 'ann');
      expect(needed().last, 'Copying 3 recordings from the camera. About 8 minutes. Keep the camera on and near the phone.');
      expect(find.textContaining('You can leave this screen'), findsOneWidget);

      // The copy runs: the screen shows the progress.
      fake.change(1, {'state': 'copied', 'copied_bytes': 6 << 30});
      fake.change(2, {'state': 'copying', 'copied_bytes': (4 << 30) * 64 ~/ 100});
      await tester.pump();
      await tester.pump();
      expect(find.text('Copying 2 of 3, 63 percent.'), findsOneWidget);

      // The end: the screen shows the text.
      fake.events.add({'type': 'phase', 'phase': 'copy_done', 'reason': 'done', 'copied': 3, 'waiting': 0, 'failed': 0, 'total': 3, 'cable': false});
      await tester.pump();
      await tester.pump();
      expect(find.text('All 3 recordings are on the phone. You can turn the camera off. The upload starts when the phone is on Wi-Fi.'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Import status'));
      expect(statusOpened, 1);
      handle.dispose();
    });

    testWidgets('the options go to the queue, and the map is always picked by GPS', (tester) async {
      await open(tester);
      await tester.tap(find.text('Keep the copies on this phone after the upload'));
      await tester.pump();
      await tester.tap(find.text('Start import'));
      await tester.pumpAndSettle();
      final a = fake.lastEnqueueCamera!;
      expect(a['target'], {'map_id': 'gps', 'new_map': false, 'folder': ''});
      expect(a['replace'], isFalse);
      expect(a['keep_copy'], isTrue);
      expect(a.keys, isNot(contains('allow_metered')));
      expect(fake.calls, isNot(contains('settings')));
    });

    testWidgets('a recording of the import without GPS: the window opens on the Import screen, said and announced', (tester) async {
      await open(tester);
      await tester.tap(find.text('Start import'));
      await tester.pumpAndSettle();
      said.clear();
      fake.change(1, {'state': 'processing', 'job_state': 'running', 'match_gps': 'none'});
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.text('Where was this recording made?'), findsOneWidget);
      expect(needed(), [NoGpsText.spoken(1)]);
      expect(announced, [NoGpsText.limit]);
      // The time limit closes it; the screen shows how to add a note later.
      await tester.pump(const Duration(seconds: 31));
      await tester.pumpAndSettle();
      expect(find.text('Where was this recording made?'), findsNothing);
      expect(find.text(NoGpsText.closed), findsOneWidget);
      // One time for each row.
      fake.change(1, {'job_text': 'stitch'});
      await tester.pumpAndSettle();
      expect(find.text('Where was this recording made?'), findsNothing);
    });

    testWidgets('Start import is on the screen with no scroll (a phone screen, the list is longer)', (tester) async {
      await startQueue();
      tester.view.physicalSize = const Size(720, 1600);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: ImportScreen(env: env())));
      await tester.pumpAndSettle();
      final start = find.text('Start import');
      expect(start.hitTestable(), findsOneWidget);
      expect(tester.getRect(start).bottom, lessThanOrEqualTo(800));
      // The list scrolls above the button: the last control of the list is not on the screen at first.
      expect(find.text('Import status').hitTestable(), findsNothing);
      await tester.tap(start);
      await tester.pumpAndSettle();
      expect(fake.lastEnqueueCamera, isNotNull);
    });

    testWidgets('with the notification permission no dialog line is said, and no dialog is asked', (tester) async {
      notificationsNeeded = false;
      await open(tester);
      expect(order.where((o) => o.contains('notifications')), isEmpty);
      expect(order.first, 'say: ${ImportText.searching}');
    });

    testWidgets('before an Android dialog the app says which button to choose', (tester) async {
      notificationsNeeded = true;
      fake.connectDialog = 'wifi_join';
      await open(tester);
      final n = order.indexOf('say: Android now asks to send notifications. Choose Allow.');
      expect(n, 0);
      expect(order[1], 'dialog: notifications');
      expect(order, contains('say: Android now asks to connect to the camera. Choose Connect.'));
      // The native side opens its dialog only after this answer.
      expect(fake.calls, contains('dialogSaid'));
      expect(fake.calls.indexOf('dialogSaid'), greaterThan(fake.calls.indexOf('connect')));
    });

    testWidgets('a normal wait is not said', (tester) async {
      fake.connectGate = Completer<void>();
      await startQueue();
      tester.view.physicalSize = const Size(1080, 12000);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: ImportScreen(env: env())));
      // The search for the camera takes a long time: one line at the start, then silence.
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 90));
      expect(needed(), [ImportText.searching, 'Found: X5. Connecting.']);
      fake.connectGate!.complete();
      await tester.pumpAndSettle();
      final count = said.length;
      // The list stays open: the state from the server is asked again every 30 s, with no speech.
      await tester.pump(const Duration(seconds: 65));
      expect(said.length, count);
      expect(fake.calls.where((c) => c == 'serverCheck').length, greaterThanOrEqualTo(3));
    });

    testWidgets('no camera: the text says what to do, and Search again tries again', (tester) async {
      final all = fake.sources;
      fake.sources = [];
      await open(tester);
      expect(needed().single, contains('No camera source is in this build'));

      said.clear();
      fake.sources = all;
      fake.connectEvents = ['searching'];
      fake.connectError = PlatformException(code: 'camera_not_found', message: 'No camera answered.');
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(MaterialApp(home: ImportScreen(key: UniqueKey(), env: env())));
      await tester.pumpAndSettle();
      expect(needed().last, ImportText.notFound);
      expect(find.text(ImportText.notFound), findsOneWidget);
      // The cable source is shown, and says that it is not in this build.
      await tester.tap(find.bySemanticsLabel('Use a cable or a card'));
      expect(needed().last, 'Use a cable or a card is not in this build.');
      fake.connectEvents = ['searching', 'found', 'connecting'];
      fake.connectError = null;
      await tester.tap(find.bySemanticsLabel('Search again'));
      await tester.pumpAndSettle();
      expect(needed().last, startsWith('Connected to the X5.'));
    });

    testWidgets('the server does not answer: the rows say it, and the app says it one time', (tester) async {
      fake.serverCheckBody = null;
      fake.cameraInfo['battery_percent'] = 12;
      await open(tester);
      expect(needed().last, 'Connected to the X5. Battery 12 percent. 5 recordings, 4 are new. 3 selected, 12.0 gigabytes. '
          '${ImportText.serverUnknown} Camera battery 12 percent. Connect the camera to power.');
      expect(find.bySemanticsLabel('Today 14:05, 12 minutes, 6.0 gigabytes, new, server state not known, selected.'), findsOneWidget);
      expect(find.text('Server state not known.'), findsOneWidget);
    });

    testWidgets('not enough space: the app says how much is missing', (tester) async {
      fake.skipLast = 1;
      await open(tester);
      await tester.tap(find.text('Start import'));
      await tester.pumpAndSettle();
      expect(needed().last, 'Not enough space on the phone for all recordings: 3.0 gigabytes are missing. Only the oldest recording is copied. '
          'Copying 1 recording from the camera. About 3 minutes. Keep the camera on and near the phone.');

      // Nothing fits: the native side refuses, the list stays.
      said.clear();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(MaterialApp(home: ImportScreen(key: UniqueKey(), env: env())));
      await tester.pumpAndSettle();
      fake.failNext = PlatformException(code: 'no_space', message: 'Not enough space on the phone: 3000 megabytes are missing.');
      await tester.tap(find.text('Start import'));
      await tester.pumpAndSettle();
      expect(needed().last, 'Not enough space on the phone: 3000 megabytes are missing.');
      expect(find.text('Start import'), findsOneWidget);
    });

    testWidgets('nothing selected, and a copy that continues', (tester) async {
      fake.recordings.removeWhere((r) => (r['duration_s'] as double?) != 20);
      await open(tester);
      await tester.tap(find.text('Start import'));
      await tester.pump();
      expect(needed().last, ImportText.nothingSelected);
      expect(fake.lastEnqueueCamera, isNull);

      // The camera comes back with rows that wait for it: the copy continues by itself.
      said.clear();
      fake.add(7, 'copy_waiting');
      await queue.reload();
      fake.cameraInfo['waiting'] = 1;
      fake.calls.clear();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(MaterialApp(home: ImportScreen(key: UniqueKey(), env: env())));
      await tester.pumpAndSettle();
      expect(needed(), contains('The copy of 1 recording continues. Keep the camera on and near the phone.'));
      expect(fake.calls, isNot(contains('list')));
    });
  });

  group('the cable source', () {
    late FakeTransfer fake;
    late ImportQueue queue;
    late List<String> said;
    Future<bool> Function(BuildContext context)? confirmSdk;

    setUp(() {
      fake = FakeTransfer();
      said = [];
      confirmSdk = null;
      fake.sources = [
        {'id': 'insta360', 'label': 'Insta360 camera over Wi-Fi', 'available': false, 'note': 'Not in this build.'},
        {'id': 'saf', 'label': 'Use a cable or a card', 'available': true, 'note': null},
      ];
      fake.cameraInfo = {'source': 'saf', 'model': 'X5', 'serial': 'card-3A1F-0B2C', 'battery_percent': null, 'waiting': 0, 'copying': false};
      fake.rec('VID_20261205_140500_00_003.insv', at(5, 14, 5), size: 6 << 30);
      fake.rec('VID_20261204_090000_00_001.insv', at(4, 9, 0), size: 1 << 30, seconds: 20);
      fake.serverCheckBody = '[]';
    });

    Future<void> open(WidgetTester tester) async {
      queue = fake.queue();
      await queue.start();
      addTearDown(queue.dispose);
      tester.view.physicalSize = const Size(1080, 12000);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
          home: ImportScreen(
              key: UniqueKey(),
              env: ImportEnv(
                  camera: CameraImport(queue),
                  say: (text, key) => said.add(text),
                  sayAndWait: (text, key) async => said.add(text),
                  server: () => 'https://pf.test/mapper/api',
                  user: () => 'ann',
                  confirmSdk: confirmSdk,
                  now: () => now))));
      await tester.pumpAndSettle();
    }

    testWidgets('Insta360 SDK consent: asked before the first Wi-Fi connect; Not now keeps the SDK off and the cable '
        'works; Agree is kept and the SDK connects', (tester) async {
      fake.sources = [
        {'id': 'insta360', 'label': 'Insta360 camera over Wi-Fi', 'available': true, 'note': null, 'needs_consent': true},
        {'id': 'saf', 'label': 'Use a cable or a card', 'available': true, 'note': null, 'ready': false},
      ];
      fake.cameraInfo = {...fake.cameraInfo, 'source': 'insta360'};
      var asked = 0;
      var answer = false;
      confirmSdk = (_) async {
        asked++;
        return answer;
      };
      await open(tester);
      expect(asked, 1);
      expect(fake.calls, isNot(contains('connect')));
      expect(fake.calls, isNot(contains('insta360Consent')));
      expect(said.last, ImportText.sdkNotNow);
      // The cable still works without the SDK.
      await tester.tap(find.text('Use a cable or a card'));
      await tester.pumpAndSettle();
      expect(fake.lastConnect!['source'], 'saf');
      expect(fake.sdkConsent, isFalse);

      // Search again asks again; Agree: the consent is kept, then the SDK connects.
      fake.lastConnect = null;
      answer = true;
      await open(tester);
      expect(asked, 2);
      expect(fake.calls.indexOf('insta360Consent'), lessThan(fake.calls.lastIndexOf('connect')));
      expect(fake.lastConnect!['source'], 'insta360');
      expect(fake.sdkConsent, isTrue);

      // The next time: no dialog.
      await open(tester);
      expect(asked, 2);
      expect(fake.lastConnect!['source'], 'insta360');
      confirmSdk = null;
    });

    testWidgets('Insta360 SDK consent: the default dialog of the screen, Agree', (tester) async {
      fake.sources = [
        {'id': 'insta360', 'label': 'Insta360 camera over Wi-Fi', 'available': true, 'note': null, 'needs_consent': true},
        {'id': 'saf', 'label': 'Use a cable or a card', 'available': true, 'note': null, 'ready': false},
      ];
      queue = fake.queue();
      await queue.start();
      addTearDown(queue.dispose);
      tester.view.physicalSize = const Size(1080, 12000);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
          home: ImportScreen(
              env: ImportEnv(
                  camera: CameraImport(queue),
                  say: (text, key) => said.add(text),
                  sayAndWait: (text, key) async => said.add(text),
                  server: () => 'https://pf.test/mapper/api',
                  user: () => 'ann',
                  maps: () async => [],
                  now: () => now))));
      // The screen's progress circle turns behind the dialog: pump, not pumpAndSettle.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text(Insta360SdkConsent.title), findsOneWidget);
      expect(fake.calls, isNot(contains('connect')));
      await tester.tap(find.text(Insta360SdkConsent.agree));
      await tester.pumpAndSettle();
      expect(fake.sdkConsent, isTrue);
      expect(fake.lastConnect!['source'], 'insta360');
    });

    testWidgets('a native refusal for no consent says the Not now text', (tester) async {
      fake.sources = [
        {'id': 'insta360', 'label': 'Insta360 camera over Wi-Fi', 'available': true, 'note': null},
        {'id': 'saf', 'label': 'Use a cable or a card', 'available': true, 'note': null, 'ready': false},
      ];
      fake.connectError = PlatformException(code: 'sdk_consent', message: 'off');
      await open(tester);
      expect(said, contains(ImportText.sdkNotNow));
      expect(find.text(ImportText.sdkNotNow), findsWidgets);
    });

    test('the texts say which buttons to choose in the folder picker', () {
      expect(ImportText.dialog('folder_picker'), "Android now shows a folder list. Choose the camera's drive, then choose Use this "
          "folder, then choose Allow. If the list shows the camera's drive already, choose Use this folder at once.");
      expect(ImportText.dialog('folder_picker_no_drive'), startsWith('The phone does not see the camera as a drive. Android now shows a folder list.'));
      expect(ImportText.dialog('folder_picker_no_drive'), endsWith('Then choose Use this folder, then choose Allow. To stop, choose Back.'));
      expect(ImportText.cableNoDrive, contains('choose File Transfer'));
      expect(ImportText.started(2, 3 << 30, cable: true), 'Copying 2 recordings from the camera. About 3 minutes. Keep the camera on and the cable connected.');
    });

    testWidgets('with the Wi-Fi source in the build, the screen starts with the Wi-Fi search, but with the cable when '
        'the phone sees a drive', (tester) async {
      fake.sources = [
        {'id': 'insta360', 'label': 'Insta360 camera over Wi-Fi', 'available': true, 'note': null},
        {'id': 'saf', 'label': 'Use a cable or a card', 'available': true, 'note': null, 'ready': false},
      ];
      await open(tester);
      expect(fake.lastConnect!['source'], 'insta360');
      expect(said.first, ImportText.searching);

      fake.sources = [
        {'id': 'insta360', 'label': 'Insta360 camera over Wi-Fi', 'available': true, 'note': null},
        {'id': 'saf', 'label': 'Use a cable or a card', 'available': true, 'note': null, 'ready': true},
      ];
      said.clear();
      await open(tester);
      expect(fake.lastConnect!['source'], 'saf');
      expect(said.first, ImportText.cableSearching);
    });

    testWidgets('the screen says the cable step, then the picker line, then the picker opens, then the list', (tester) async {
      fake.connectEvents = ['searching', 'found'];
      fake.connectDialog = 'folder_picker';
      await open(tester);
      // The fake native side does not wait for the app's line; the real one opens the picker after dialogSaid.
      expect(said.take(2), [ImportText.cableSearching, 'Found: X5. Connecting.']);
      expect(said, contains(ImportText.dialog('folder_picker')));
      expect(said, contains('Connected to the X5. 2 recordings, 2 are new. 1 selected, 6.0 gigabytes.'));
      expect(said.length, 4);
      // The screen opened by itself: the native side opens no picker when the phone sees no drive.
      expect((fake.lastConnect!['options'] as Map)['auto'], isTrue);
      // The picker opens only after the app said its line.
      expect(fake.calls.indexOf('dialogSaid'), greaterThan(fake.calls.indexOf('connect')));
      await tester.tap(find.text('Start import'));
      await tester.pumpAndSettle();
      expect(said.last, 'Copying 1 recording from the camera. About 5 minutes. Keep the camera on and the cable connected.');

      // The drive goes away in the middle of the copy and comes back.
      fake.cameraEvent('drive_gone');
      await tester.pump();
      await tester.pump();
      expect(said.last, ImportText.driveGone);
      expect(find.text(ImportText.driveGone), findsOneWidget);
      fake.cameraEvent('drive_back');
      await tester.pump();
      expect(said.last, ImportText.driveBack);
      fake.events.add({'type': 'phase', 'phase': 'copy_done', 'reason': 'camera_gone', 'copied': 0, 'waiting': 1, 'failed': 0, 'total': 1, 'cable': true});
      await tester.pump();
      await tester.pump();
      expect(find.text('The camera is not connected. 0 of 1 recording are on the phone. Connect the cable again and open Import to continue.'), findsOneWidget);
    });

    testWidgets('each problem has a text that says what to do', (tester) async {
      fake.connectEvents = ['searching'];
      final cases = {
        PlatformException(code: 'camera_not_found', message: 'The phone does not see the camera as a drive.'): ImportText.cableNoDrive,
        PlatformException(code: 'camera_permission', message: 'No folder was chosen.'): ImportText.cableNoFolder,
        PlatformException(code: 'camera_permission', message: 'Android does not allow the folder any more.'): ImportText.cablePermission,
        PlatformException(code: 'camera_refused', message: 'This folder has no Insta360 recordings.'): ImportText.cableNoRecordings,
        PlatformException(code: 'camera_gone', message: "The camera's drive is not connected."): ImportText.cableGone,
      };
      for (final c in cases.entries) {
        fake.connectError = c.key;
        await open(tester);
        expect(said.last, c.value);
        expect(find.text(c.value), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      }
      // The button is the user's own choice: the native side waits for a drive and opens the picker.
      fake.connectError = null;
      await open(tester);
      fake.connectError = PlatformException(code: 'camera_gone', message: 'gone');
      await tester.pumpWidget(const SizedBox());
      await open(tester);
      fake.connectError = null;
      await tester.tap(find.bySemanticsLabel('Use a cable or a card'));
      await tester.pumpAndSettle();
      expect((fake.lastConnect!['options'] as Map)['auto'], isFalse);
      expect(said.last, startsWith('Connected to the X5.'));
      expect(tester.getSize(find.bySemanticsLabel('Start import, 1 recording, 6.0 gigabytes')).height, greaterThanOrEqualTo(88));
    });
  });

  group('the end of the copy is said one time', () {
    testWidgets('at once in front, and after the app is opened again', (tester) async {
      final fake = FakeTransfer();
      final queue = fake.queue();
      await queue.start();
      final said = <String>[];
      final speech = ImportSpeech(queue, (text, key) => said.add('$key|$text'))..start();
      await tester.pump();
      expect(said, isEmpty);
      final end = {'type': 'phase', 'phase': 'copy_done', 'reason': 'camera_gone', 'copied': 1, 'waiting': 2, 'failed': 0, 'total': 3, 'cable': false};
      fake.copyNotice = end;
      fake.events.add(end);
      await tester.pump();
      await tester.pump();
      expect(said, ['import|The camera is not connected. 1 of 3 recordings is on the phone. Turn the camera on and open Import to continue.']);

      // In the background the app does not speak (a notification tells it). It speaks when the user comes back.
      said.clear();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      final done = {...end, 'reason': 'done', 'copied': 3, 'waiting': 0};
      fake.copyNotice = done;
      fake.events.add(done);
      await tester.pump();
      await tester.pump();
      expect(said, isEmpty);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump();
      expect(said, ['import|All 3 recordings are on the phone. You can turn the camera off. The upload starts when the phone is on Wi-Fi.']);
      // Not a second time.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(said.length, 1);
      speech.dispose();
      queue.dispose();
    });
  });
}
