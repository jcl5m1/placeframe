import 'dart:ui' show SemanticsAction;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/import_queue.dart';
import 'package:placeframe_mobile/upload_info.dart';
import 'package:placeframe_mobile/uploads_screen.dart';

import 'import_queue_fake.dart';

// #545: Import status after the start of an upload: the server's map choice with Change…, the window for
// recordings without GPS, and another user's map near a recording.

void main() {
  group('the texts', () {
    QueueRow row(Map<String, dynamic> m) => QueueRow.fromMap({'id': 1, 'name': 'VID_1.insv', 'size': 1, 'state': 'processing', ...m});

    test('the map line: the server sentence first, then its map, then what the app sent', () {
      expect(mapText(row({'map_id': 'gps', 'match_text': 'Grouped with “Lakehouse” by time.', 'server_map_name': 'Lakehouse'})),
          'Map: Grouped with “Lakehouse” by time.');
      expect(mapText(row({'map_id': 'gps', 'server_map_name': 'Lakehouse'})), 'Map: “Lakehouse”.');
      expect(mapText(row({'map_id': 'gps'})), 'Map: the server picks it by GPS after the upload.');
      expect(mapText(row({'map_id': null, 'new_map': true})), 'Map: a new map.');
      expect(mapText(row({'map_id': null, 'new_name': 'Garden'})), 'Map: a new map, “Garden”.');
      expect(mapText(row({'map_id': 'm1'}), nameOf: (id) => id == 'm1' ? 'Lakehouse' : null), 'Map: “Lakehouse”.');
      expect(mapText(row({'map_id': 'm2'})), 'Map: “the map that you chose”.');
    });

    test('the window for recordings without GPS uses the words of the web page', () {
      expect(NoGpsText.why(1),
          'This recording has no GPS. If you know the place, describe it: an address, a building, a floor, a room. '
          'A description of the place raises the chance that you get credit for this upload. '
          'You can leave it empty: the upload goes on in each case.');
      expect(NoGpsText.why(3), contains('credit for these uploads. You can leave a field empty: the uploads go on in each case.'));
      expect(NoGpsText.title(1), 'Where was this recording made?');
      expect(NoGpsText.title(3), 'Where were these 3 recordings made?');
      expect(NoGpsText.spoken(1),
          'This recording has no GPS. Type where you made it, or choose Skip. This window closes after 30 seconds if you enter nothing.');
      expect(NoGpsText.limit, startsWith('This window closes by itself after 30 seconds if you enter nothing.'));
    });

    test('another user\'s map, and the question before it is used', () {
      const c = SharedCandidate(mapId: 'm9', name: 'Library', owner: 'bob', distanceM: 120);
      expect(sharedText(c), 'A map of another user is near: “Library” by bob, 120 m away.');
      expect(SharedText.question(c), 'Add the recording to “Library” too?');
      expect(SharedText.body(c), contains('bob gets its pictures. Do this only if the place is not private.'));
      final r = QueueRow.fromMap({
        'id': 1, 'name': 'V', 'size': 1, 'state': 'done',
        'shared_candidate': {'map_id': 'm9', 'name': 'Library', 'owner': 'bob', 'distance_m': 120}
      });
      expect(r.shared!.mapId, 'm9');
      expect(r.shared!.distanceM, 120);
    });

    test('Change… is there until the server job starts', () {
      expect(row({'job_state': 'queued'}).canChangeMap, isTrue);
      expect(row({'state': 'copying'}).canChangeMap, isTrue);
      expect(row({'job_state': 'running'}).canChangeMap, isFalse);
      expect(row({'state': 'done'}).canChangeMap, isFalse);
      expect(row({'state': 'cancelled'}).canChangeMap, isFalse);
    });
  });

  group('Import status', () {
    late FakeTransfer t;
    late ImportQueue q;
    late List<String> said;
    late List<String> announced;

    Future<void> open(WidgetTester tester) async {
      said = [];
      announced = [];
      await q.start();
      tester.view.physicalSize = const Size(1080, 6000);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
          home: UploadsScreen(
              env: UploadsEnv(
                  queue: q,
                  say: (text, key) => said.add('$key: $text'),
                  server: () => 'https://pf.test/mapper/api',
                  user: () => 'ann',
                  maps: () async => [MapInfo({'id': 'map-1', 'name': 'Lakehouse', 'created_at': '2026-12-01T10:00:00Z'})],
                  announce: announced.add))));
      await tester.pump();
      await tester.pump();
    }

    setUp(() {
      t = FakeTransfer();
      q = t.queue();
    });

    testWidgets('the map line and Change…: a new map with a name and a folder goes to the info call', (tester) async {
      final handle = tester.ensureSemantics();
      t.add(1, 'processing')
        ..['upload_id'] = 'u1'
        ..['job_state'] = 'queued';
      await open(tester);
      expect(find.text('Map: the server picks it by GPS after the upload.'), findsOneWidget);
      final change = find.bySemanticsLabel('Change the map of VID_1.insv');
      expect(tester.getSize(change).height, greaterThanOrEqualTo(88));
      expect(tester.getSemantics(change).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      await tester.tap(find.text('Change…'));
      await tester.pumpAndSettle();
      expect(find.text('Map of VID_1.insv'), findsOneWidget);
      for (final label in ['Pick the map by GPS', 'Choose a map', 'Create a new map']) {
        expect(tester.getSize(find.bySemanticsLabel(label)).height, greaterThanOrEqualTo(88), reason: label);
      }
      expect(tester.getSemantics(find.bySemanticsLabel('Pick the map by GPS')),
          matchesSemantics(label: 'Pick the map by GPS', hint: 'The server picks your map that is nearest to the recording',
              hasCheckedState: true, isChecked: true, isInMutuallyExclusiveGroup: true, isButton: true, hasTapAction: true));
      await tester.tap(find.bySemanticsLabel('Create a new map'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Name for the new map (optional)'), ' Garden ');
      await tester.enterText(find.widgetWithText(TextField, 'Folder for the new map (optional)'), 'home');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(t.infos.single, {
        'id': 1,
        'fields': {'new_map': true, 'new_name': 'Garden', 'folder': 'home', 'replace': false}
      });
      expect(said.last, 'import:confirm: Map changed for VID_1.insv.');
      expect(find.text('Map: a new map, “Garden”.'), findsOneWidget);
      handle.dispose();
    });

    testWidgets('Change… to a chosen map with make-active; too late: the server reason is said', (tester) async {
      t.add(1, 'uploading');
      await open(tester);
      await tester.tap(find.text('Change…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Choose a map'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Choose a map first.'), findsOneWidget);
      await tester.tap(find.text('Choose maps…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lakehouse').last);
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(5, 300)); // closes the map list
      await tester.pumpAndSettle();
      t.notApplied = {'map': 'the job of this upload has started: its map and name cannot change now'};
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(t.infos.single['fields'], {'map_id': 'map-1', 'new_name': '', 'folder': '', 'replace': true});
      expect(said.last, 'import: Not changed: the job of this upload has started: its map and name cannot change now.');
      expect(find.text('Map: the server picks it by GPS after the upload.'), findsOneWidget);
    });

    testWidgets('no Change… after the server job started', (tester) async {
      t.add(1, 'processing')['job_state'] = 'running';
      t.add(2, 'done', name: 'VID_2.insv');
      await open(tester);
      expect(find.text('Change…'), findsNothing);
    });

    testWidgets('recordings without GPS: one window, said and announced; typing stops the timer; Save sends the notes', (tester) async {
      t.add(1, 'processing', name: 'VID_1.insv')
        ..['upload_id'] = 'u1'
        ..['match_gps'] = 'none';
      t.add(2, 'processing', name: 'VID_2.insv')
        ..['upload_id'] = 'u2'
        ..['match_gps'] = 'none';
      t.add(3, 'processing', name: 'VID_3.insv')['match_gps'] = 'good';
      await open(tester);
      await tester.pump();
      expect(find.text('Where were these 2 recordings made?'), findsOneWidget);
      expect(find.text(NoGpsText.why(2)), findsOneWidget);
      expect(said, ['import: ${NoGpsText.spoken(2)}']);
      expect(announced, [NoGpsText.limit]);
      expect(find.text('Closes in 30 s'), findsOneWidget);
      for (final label in ['Save', 'Skip', 'Keep this open', 'Use the first text for all']) {
        expect(tester.getSize(find.ancestor(of: find.text(label), matching: find.byWidgetPredicate((w) => w is ButtonStyleButton))).height,
            greaterThanOrEqualTo(88), reason: label);
      }
      await tester.pump(const Duration(seconds: 20));
      expect(find.text('Closes in 10 s'), findsOneWidget);
      expect(announced.last, NoGpsText.tenLeft);
      // The first character stops the timer for good.
      await tester.enterText(find.byKey(const ValueKey('note-1')), 'Lake house, ground floor');
      await tester.pump();
      expect(announced.last, NoGpsText.stopped);
      await tester.pump(const Duration(seconds: 40));
      expect(find.text('Where were these 2 recordings made?'), findsOneWidget);
      await tester.tap(find.text('Use the first text for all'));
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(t.infos, [
        {'id': 1, 'fields': {'location_note': 'Lake house, ground floor'}},
        {'id': 2, 'fields': {'location_note': 'Lake house, ground floor'}},
      ]);
      expect(said.last, 'import:confirm: 2 location notes saved.');
      expect(find.text('Location note: “Lake house, ground floor”'), findsNWidgets(2));
      expect(find.text('Change the location note…'), findsNWidgets(2));
    });

    testWidgets('the window closes by itself after 30 s, one time; Add a location note… opens it with no timer', (tester) async {
      t.add(1, 'processing')['match_gps'] = 'none';
      await open(tester);
      await tester.pump();
      expect(find.text('Where was this recording made?'), findsOneWidget);
      await tester.pump(const Duration(seconds: 30));
      await tester.pumpAndSettle();
      expect(find.text('Where was this recording made?'), findsNothing);
      expect(said.last, 'import: ${NoGpsText.closed}');
      expect(find.text(NoGpsText.closed), findsOneWidget);
      expect(t.infos, isEmpty);
      // Not again for the same row.
      t.change(1, {'job_text': 'stitch'});
      await tester.pumpAndSettle();
      expect(find.text('Where was this recording made?'), findsNothing);
      final add = find.bySemanticsLabel('Add a location note to VID_1.insv');
      expect(tester.getSize(add).height, greaterThanOrEqualTo(88));
      await tester.tap(find.text('Add a location note…'));
      await tester.pumpAndSettle();
      expect(find.text('Keep this open'), findsNothing);
      expect(find.textContaining('Closes in'), findsNothing);
      await tester.pump(const Duration(seconds: 60));
      expect(find.text('Where was this recording made?'), findsOneWidget);
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();
      expect(t.infos, isEmpty);
    });

    testWidgets('Keep this open stops the timer', (tester) async {
      t.add(1, 'processing')['match_gps'] = 'none';
      await open(tester);
      await tester.pump();
      await tester.tap(find.text('Keep this open'));
      await tester.pump(const Duration(seconds: 45));
      expect(find.text('Where was this recording made?'), findsOneWidget);
      expect(find.text(NoGpsText.stopped), findsOneWidget);
      // Closed, so that the next test can open the window again.
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();
    });

    testWidgets('the focus stops the timer before the first character (TalkBack\'s double tap has no onTap)', (tester) async {
      t.add(1, 'processing')['match_gps'] = 'none';
      await open(tester);
      await tester.pump();
      expect(find.text('Closes in 30 s'), findsOneWidget);
      final field = find.descendant(of: find.byKey(const ValueKey('note-1')), matching: find.byType(EditableText));
      tester.state<EditableTextState>(field).widget.focusNode.requestFocus();
      await tester.pump();
      expect(find.textContaining('Closes in'), findsNothing);
      expect(announced.last, NoGpsText.stopped);
      await tester.pump(const Duration(seconds: 45));
      expect(find.text('Where was this recording made?'), findsOneWidget);
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();
    });

    testWidgets('the first character stops the timer and the field keeps the focus for the next characters', (tester) async {
      t.add(1, 'processing')['match_gps'] = 'none';
      await open(tester);
      await tester.pump();
      final field = find.descendant(of: find.byKey(const ValueKey('note-1')), matching: find.byType(EditableText));
      await tester.showKeyboard(field);
      final before = tester.state<EditableTextState>(field);
      tester.testTextInput.enterText('L');
      await tester.pump();
      expect(find.textContaining('Closes in'), findsNothing);
      final after = tester.state<EditableTextState>(field);
      expect(identical(before, after), isTrue);
      expect(after.widget.focusNode.hasFocus, isTrue);
      expect(tester.testTextInput.hasAnyClients, isTrue);
      tester.testTextInput.enterText('Lake house');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(t.infos, [
        {'id': 1, 'fields': {'location_note': 'Lake house'}},
      ]);
    });

    testWidgets('another user\'s map: information, a question, and allow_shared only after Add', (tester) async {
      final handle = tester.ensureSemantics();
      t.add(1, 'done')
        ..['upload_id'] = 'u1'
        ..['shared_candidate'] = {'map_id': 'm9', 'name': 'Library', 'owner': 'bob', 'distance_m': 120};
      await open(tester);
      expect(find.text('A map of another user is near: “Library” by bob, 120 m away.'), findsOneWidget);
      final add = find.bySemanticsLabel('Add VID_1.insv to the map Library of bob too');
      expect(tester.getSize(add).height, greaterThanOrEqualTo(88));
      await tester.tap(find.text('Add to that map too…'));
      await tester.pumpAndSettle();
      expect(find.text('Add the recording to “Library” too?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(t.shared, isEmpty);
      await tester.tap(find.text('Add to that map too…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      expect(t.shared, [{'id': 1, 'map_id': 'm9'}]);
      expect(said.last, 'import: The recording goes to “Library” too. It is uploaded again.');
      // The recording goes there now: the offer is gone.
      expect(find.text('Add to that map too…'), findsNothing);
      handle.dispose();
    });
  });
}
