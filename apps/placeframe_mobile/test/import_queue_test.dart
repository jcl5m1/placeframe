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
    final up = spokenChange(row('uploading', uploaded: 990), row('uploaded', uploaded: 1000))!;
    expect(up.text, 'Uploaded: VID_1.insv. Placeframe now builds the map.');
    expect(spoken(up.key, verbose: false), isTrue);
    expect(spokenChange(row('uploaded'), row('processing')), isNull); // said already
    expect(spokenChange(row('processing'), row('done', jobText: 'Lakehouse'))!.text, 'Map ready: Lakehouse.');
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
    expect(said, ['Uploaded: VID_2.insv. Placeframe now builds the map.']);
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
}
