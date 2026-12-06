import 'dart:ui' show AppLifecycleState;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/import_queue.dart';
import 'package:placeframe_mobile/import_speech.dart';
import 'package:placeframe_mobile/speech_level.dart';

import 'import_queue_fake.dart';

QueueRow row(String state, {int uploaded = 0, String? code, String? text, String? jobState, String? jobText, int id = 1}) => QueueRow(
    id: id, name: 'VID_1.insv', size: 1000, state: state, uploadedBytes: uploaded, errorCode: code, errorText: text,
    jobState: jobState, jobText: jobText);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('sizes for the screen and for the voice', () {
    expect(shownSize(6657199308), '6.2 GB');
    expect(spokenSize(6657199308), '6.2 gigabytes');
    expect(shownSize(340 << 20), '340 MB');
    expect(spokenSize(340 << 20), '340 megabytes');
    expect(spokenSize(2000), '2 kilobytes');
  });

  test('the state text of each row state; a wait is not worded as an error', () {
    String s(QueueRow r, {bool metered = false}) => rowStatus(r, allowMetered: metered);
    expect(s(row('copied')), 'Waits for Wi-Fi');
    expect(s(row('copied'), metered: true), 'Waits for the network');
    expect(s(row('uploading', uploaded: 640)), 'Uploading, 64 percent');
    expect(s(row('upload_waiting', uploaded: 500, code: 'network', text: 'No connection to the server.')),
        'Waits for the connection, 50 percent uploaded');
    expect(s(row('upload_waiting', uploaded: 500, code: 'no_network')), 'Waits for Wi-Fi, 50 percent uploaded');
    expect(s(row('upload_waiting', uploaded: 500, code: 'no_network'), metered: true),
        'Waits for the network, 50 percent uploaded');
    expect(s(row('upload_waiting', code: 'server_busy', text: 'the server is short of disk space')),
        'Waits for the server: the server is short of disk space');
    expect(s(row('upload_waiting', code: 'sign_in')), 'Sign in again to continue the upload');
    expect(s(row('paused', uploaded: 100)), 'Paused, 10 percent uploaded');
    expect(s(row('processing', jobState: 'queued')), 'Uploaded. Waits for the map build');
    expect(s(row('processing', jobState: 'running', jobText: 'stitch')), 'Placeframe builds the map, step stitch');
    expect(s(row('done', jobText: 'Lakehouse')), 'Map ready: Lakehouse');
    expect(s(row('job_failed', text: 'no GPS')), 'The map build failed: no GPS');
    expect(s(row('failed', text: 'recording larger than 64 GB')), 'Not uploaded: recording larger than 64 GB');
    expect(s(row('cancelled')), 'Cancelled');
    for (final st in ['selected', 'copying', 'copy_waiting', 'uploaded']) {
      expect(s(row(st)), isNot(st));
    }
    for (final st in ['copied', 'upload_waiting', 'paused']) {
      expect(s(row(st, code: 'network')).toLowerCase(), isNot(contains('error')));
      expect(s(row(st, code: 'network')).toLowerCase(), isNot(contains('fail')));
    }
  });

  test('a row is one sentence for TalkBack', () {
    expect(rowLabel(const QueueRow(id: 1, name: 'VID_1.insv', size: 6657199308, state: 'uploading', uploadedBytes: 4294967296), allowMetered: false),
        'VID_1.insv, 6.2 gigabytes. Uploading, 64 percent.');
  });

  test('what the voice says: results always, progress only with verbose speech, a normal wait never', () {
    expect(spokenChange(null, row('copied')), isNull);
    expect(spokenChange(row('copied'), row('uploading')), isNull);
    // A wait for the network, the server or a retry: no speech.
    expect(spokenChange(row('uploading'), row('upload_waiting', code: 'network', text: 'No connection to the server.')), isNull);
    expect(spokenChange(row('uploading'), row('upload_waiting', code: 'server_busy')), isNull);
    expect(spokenChange(row('upload_waiting', code: 'network'), row('uploading')), isNull);
    expect(spokenChange(row('uploading'), row('paused')), isNull);
    // The sign-in line has its own path (one time for all rows).
    expect(spokenChange(row('uploading'), row('upload_waiting', code: 'sign_in')), isNull);
    final p = spokenChange(row('uploading', uploaded: 490), row('uploading', uploaded: 510))!;
    expect(p.text, 'Uploading VID_1.insv. 50 percent.');
    expect(spoken(p.key, verbose: false), isFalse);
    expect(spoken(p.key, verbose: true), isTrue);
    expect(spokenChange(row('uploading', uploaded: 510), row('uploading', uploaded: 600)), isNull);
    // The end of an upload and a ready map are said for all rows together (UploadSpeech).
    expect(spokenChange(row('uploading', uploaded: 990), row('uploaded', uploaded: 1000)), isNull);
    expect(spokenChange(row('processing'), row('done', jobText: 'Lakehouse')), isNull);
    expect(spokenChange(row('processing'), row('job_failed', text: 'no GPS'))!.text,
        'Problem with the recording VID_1.insv: no GPS.');
    final f = spokenChange(row('uploading'), row('failed', text: 'recording larger than 64 GB'))!;
    expect(f.text, 'The recording VID_1.insv was not uploaded: recording larger than 64 GB.');
    expect(spoken(f.key, verbose: false), isTrue);
    expect(spoken('import:confirm', verbose: false), isFalse);
  });

  test('the queue follows the native events', () async {
    final t = FakeTransfer();
    t.add(1, 'copied');
    t.add(2, 'uploading', name: 'VID_2.insv');
    final q = t.queue();
    await q.start();
    expect(q.rows.map((r) => r.state), ['copied', 'uploading']);
    final said = <String>[];
    q.spoken.listen((s) => said.add(s.text));
    t.change(2, {'uploaded_bytes': 1 << 30, 'state': 'uploaded'});
    await pumpEventQueue();
    expect(q.rows[1].state, 'uploaded');
    expect(said, ['Uploaded 1 of 2.']); // row 1 waits for Wi-Fi: it is in the same round
    await q.remove(2);
    await pumpEventQueue();
    expect(q.rows.map((r) => r.id), [1]);
    await q.setAllowMetered(true);
    expect(t.allowMetered, isTrue);
    expect(q.allowMetered, isTrue);
    t.failNext = PlatformException(code: 'needs_android_14', message: 'Needs Android 14');
    expect(() => q.pause(1), throwsA(isA<QueueException>().having((e) => e.message, 'message', 'Needs Android 14')));
  });

  testWidgets('the sign-in line is said one time: at once in front, else when the app opens again', (tester) async {
    final t = FakeTransfer();
    final q = t.queue();
    await q.start();
    final said = <String>[];
    final speech = ImportSpeech(q, (text, key) => said.add('$key: $text'))..start();
    await tester.pump();
    expect(said, isEmpty);
    // The session ends while the app is in front.
    t.signInNotice = true;
    t.events.add({'type': 'sign_in_needed'});
    await tester.pump();
    await tester.pump();
    expect(said, ['import: $signInLine']);
    // The session ends while the app is in the background: nothing is said there.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    t.signInNotice = true;
    t.events.add({'type': 'sign_in_needed'});
    t.add(1, 'uploading');
    t.change(1, {'state': 'failed', 'error_text': 'x'});
    await tester.pump();
    await tester.pump();
    expect(said.length, 1);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    expect(said.length, 2);
    // Open again with no new event: not said again.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    expect(said.length, 2);
    speech.dispose();
  });

  // #529: "Uploaded: <file name>" took about 13 s for each recording, and "Map ready" was said for each recording.
  group('short upload lines, one line for uploads that end together, map ready one time for each map', () {
    test('the line counts the uploads of the round', () {
      expect(uploadedLine(2, 5), 'Uploaded 2 of 5.');
      expect(uploadedLine(5, 5), 'Uploaded 5 of 5. Placeframe now builds the map.');
      expect(uploadedLine(1, 1), 'Uploaded. Placeframe now builds the map.');
    });

    testWidgets('uploads that end within the window give one line; the last line of the round names the map build',
        (tester) async {
      final t = FakeTransfer();
      for (var id = 1; id <= 5; id++) {
        t.add(id, id <= 3 ? 'uploading' : 'copied', name: 'VID_20261205_14050${id}_00_00$id.insv');
      }
      final q = t.queue(uploadWindow: const Duration(seconds: 3));
      await q.start();
      final said = <String>[];
      q.spoken.listen((s) => said.add(s.text));
      t.change(1, {'state': 'uploaded'});
      await tester.pump(const Duration(seconds: 1));
      t.change(2, {'state': 'processing'}); // the server had this one: also uploaded
      await tester.pump(const Duration(seconds: 1));
      t.change(3, {'state': 'uploaded'});
      await tester.pump(const Duration(milliseconds: 500));
      expect(said, isEmpty); // within the window
      await tester.pump(const Duration(seconds: 1));
      expect(said, ['Uploaded 3 of 5.']);
      t.change(1, {'state': 'processing'}); // the copy was cleaned up: said already
      t.change(4, {'state': 'uploading'});
      t.change(4, {'state': 'uploaded'});
      await tester.pump(const Duration(seconds: 4));
      expect(said, ['Uploaded 3 of 5.', 'Uploaded 4 of 5.']);
      t.change(5, {'state': 'uploading'});
      t.change(5, {'state': 'uploaded'});
      await tester.pump(const Duration(seconds: 4));
      expect(said.last, 'Uploaded 5 of 5. Placeframe now builds the map.');
      // A new round: one recording.
      t.add(6, 'copied', name: 'VID_6.insv');
      t.change(6, {'state': 'uploading'});
      t.change(6, {'state': 'uploaded'});
      await tester.pump(const Duration(seconds: 4));
      expect(said.last, 'Uploaded. Placeframe now builds the map.');
      expect(said.length, 4);
      q.dispose();
    });

    test('a paused or cancelled recording leaves the round', () async {
      final said = <String>[];
      final u = UploadSpeech((l) => said.add(l.text), window: Duration.zero);
      final rows = {for (var id = 1; id <= 3; id++) id: row('uploading', id: id)};
      u.track(rows.values);
      void to(int id, String state) {
        final before = rows[id];
        rows[id] = row(state, id: id);
        u.change(before, rows[id]!, rows.values);
      }

      to(3, 'paused');
      to(1, 'uploaded');
      await Future<void>.delayed(Duration.zero);
      expect(said, ['Uploaded 1 of 2.']);
      to(2, 'cancelled'); // the round has no upload left: it ends with no line
      to(3, 'uploading'); // resumed: a new round
      to(3, 'uploaded');
      await Future<void>.delayed(Duration.zero);
      expect(said, ['Uploaded 1 of 2.', 'Uploaded. Placeframe now builds the map.']);
      u.dispose();
    });

    test('"Map ready" is said one time for each map, again for a later import of the same map', () async {
      final said = <String>[];
      final u = UploadSpeech((l) => said.add(l.text), window: Duration.zero);
      final rows = <int, QueueRow>{};
      void to(int id, String state, {String? jobText}) {
        final before = rows[id];
        rows[id] = row(state, id: id, jobText: jobText);
        u.change(before, rows[id]!, rows.values);
      }

      for (var id = 1; id <= 4; id++) {
        to(id, 'processing');
      }
      to(1, 'done', jobText: 'Lakehouse import');
      to(2, 'done', jobText: 'Lakehouse import');
      to(3, 'done', jobText: 'Garage');
      to(4, 'done', jobText: 'Lakehouse import');
      expect(said, ['Map ready: Lakehouse import.', 'Map ready: Garage.']);
      // The same rows again (a refresh): no change, nothing said.
      to(1, 'done', jobText: 'Lakehouse import');
      expect(said.length, 2);
      // A later import to the same map.
      to(5, 'processing');
      to(5, 'done', jobText: 'Lakehouse import');
      expect(said.last, 'Map ready: Lakehouse import.');
      expect(said.length, 3);
      u.dispose();
    });
  });
}
