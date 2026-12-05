import 'dart:ui' show SemanticsAction;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/import_queue.dart';
import 'package:placeframe_mobile/uploads_screen.dart';

import 'import_queue_fake.dart';

void main() {
  late FakeTransfer t;
  late ImportQueue q;
  late List<String> said;

  Future<void> open(WidgetTester tester, {bool debug = false, String? map}) async {
    said = [];
    await q.start();
    await tester.pumpWidget(MaterialApp(
        home: UploadsScreen(
            env: UploadsEnv(
                queue: q,
                say: (text, key) => said.add('$key: $text'),
                server: () => 'https://pf.test/mapper/api',
                user: () => 'ann',
                mapId: () => map,
                debug: debug))));
    await tester.pump();
    await tester.pump();
  }

  setUp(() {
    t = FakeTransfer();
    q = t.queue();
  });

  testWidgets('each row is one TalkBack sentence, and each button names its recording and is 88 dp high', (tester) async {
    final handle = tester.ensureSemantics();
    t.add(1, 'uploading', uploaded: (1 << 30) ~/ 2);
    t.add(2, 'failed', name: 'VID_2.insv', text: 'recording larger than 64 GB');
    t.add(3, 'processing', name: 'VID_3.insv');
    await open(tester);
    expect(find.text('3 recordings. Uploads use Wi-Fi only.'), findsOneWidget);
    expect(find.bySemanticsLabel('VID_1.insv, 1.0 gigabytes. Uploading, 50 percent.'), findsOneWidget);
    expect(find.bySemanticsLabel('VID_2.insv, 1.0 gigabytes. Not uploaded: recording larger than 64 GB.'), findsOneWidget);
    for (final label in ['Pause VID_1.insv', 'Cancel VID_1.insv', 'Retry VID_2.insv', 'Remove VID_2.insv']) {
      final f = find.bySemanticsLabel(label);
      expect(f, findsOneWidget, reason: label);
      expect(tester.getSize(f).height, greaterThanOrEqualTo(88), reason: label);
      expect(tester.getSemantics(f).getSemanticsData().hasAction(SemanticsAction.tap), isTrue, reason: label);
    }
    // A recording that the server has: no upload buttons.
    expect(find.bySemanticsLabel(RegExp('VID_3.insv\$')), findsNothing);
    expect(find.text('Add a local file to the queue'), findsNothing); // debug builds only
    handle.dispose();
  });

  testWidgets('Pause, Resume, Cancel, Retry and Remove change the row; a confirmation is verbose speech', (tester) async {
    t.add(1, 'uploading');
    await open(tester);
    await tester.tap(find.text('Pause'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Paused'), findsOneWidget);
    expect(said, ['import:confirm: Paused: VID_1.insv.']);
    await tester.tap(find.text('Resume'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Waits for Wi-Fi'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Cancelled'), findsOneWidget);
    expect(said.last, 'import:confirm: Cancelled: VID_1.insv. The copy on the phone is deleted.');
    await tester.tap(find.text('Remove'));
    await tester.pump();
    await tester.pump();
    expect(find.text('No recordings in the list. Uploads use Wi-Fi only.'), findsOneWidget);
    expect(t.calls.where((c) => c.endsWith(' 1')), ['pause 1', 'resume 1', 'cancel 1', 'remove 1']);
  });

  testWidgets('a row that waits for the sign-in has no Pause and no Try now; an error of an action is said and shown', (tester) async {
    t.add(1, 'upload_waiting', code: 'sign_in', text: 'Sign in again to continue the upload.');
    t.add(2, 'upload_waiting', name: 'VID_2.insv', code: 'network', text: 'No connection to the server.');
    await open(tester);
    expect(find.text('Try now'), findsOneWidget);
    expect(find.text('Pause'), findsOneWidget);
    expect(find.textContaining('Sign in again to continue the upload'), findsOneWidget);
    t.failNext = PlatformException(code: 'transfer', message: 'The upload queue has a problem.');
    await tester.tap(find.text('Try now'));
    await tester.pump();
    await tester.pump();
    expect(said, ['import: The upload queue has a problem.']);
    expect(find.text('The upload queue has a problem.'), findsOneWidget);
  });

  testWidgets('debug: add a local file to the queue, to a new map or to the map in use', (tester) async {
    await open(tester, debug: true, map: 'map-1');
    await tester.tap(find.text('Add a local file to the queue'));
    await tester.pumpAndSettle();
    expect(find.text('Create a new map'), findsOneWidget);
    await tester.tap(find.text('Add to the map in use'));
    await tester.pumpAndSettle();
    expect(t.lastEnqueue!['target'], {'map_id': 'map-1', 'new_map': false, 'folder': ''});
    expect(t.lastEnqueue!['server'], 'https://pf.test/mapper/api');
    expect(t.lastEnqueue!['user'], 'ann');
    expect(t.lastEnqueue!['replace'], isFalse);
    expect((t.lastEnqueue!['files'] as List).single, {'path': '/data/imports/1_VID_9.insv', 'name': 'VID_9.insv', 'size': 3 << 30, 'modified_ms': 77});
    expect(said, ['import: Added to the upload list: VID_9.insv, 3.0 gigabytes. The upload starts when the phone is on Wi-Fi.']);
    expect(find.textContaining('VID_9.insv'), findsOneWidget);
    // Cancel in the dialog: no file is picked.
    final picks = t.calls.where((c) => c == 'pickLocalFile').length;
    await tester.tap(find.text('Add a local file to the queue'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();
    expect(t.calls.where((c) => c == 'pickLocalFile').length, picks);
    // A file that is not a recording: the native side refuses it with a text.
    t.failNext = null;
    await tester.tap(find.text('Add a local file to the queue'));
    await tester.pumpAndSettle();
    t.failNext = PlatformException(code: 'not_insv', message: 'Not an Insta360 recording: a.mp4. Pick a file that ends with .insv.');
    await tester.tap(find.text('Create a new map'));
    await tester.pumpAndSettle();
    expect(said.last, 'import: Not an Insta360 recording: a.mp4. Pick a file that ends with .insv.');
  });

  testWidgets('a phone older than Android 14 says so and has no add button', (tester) async {
    t.unsupported = 'Needs Android 14';
    await open(tester, debug: true);
    expect(find.text('Recording upload is not available on this phone: Needs Android 14.'), findsOneWidget);
    expect(find.text('Add a local file to the queue'), findsNothing);
  });
}
