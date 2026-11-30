import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:placeframe_mobile/issue_report.dart';
import 'package:placeframe_mobile/voice_feedback.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Voice feedback (#127): which phrases are feedback, what is reported, the spoken answer, and reports kept on the
// phone when they cannot be sent.
void main() {
  group('keyword', () {
    test('the text after the keyword is the report', () {
      expect(VoiceFeedback.extract('feedback the turn cue came too late'), 'the turn cue came too late');
      expect(VoiceFeedback.extract('Feedback: the voice is too fast'), 'the voice is too fast');
      expect(VoiceFeedback.extract('Feed back, the arrival message came too late'), 'the arrival message came too late');
      expect(VoiceFeedback.extract('I have feed-back: the arrival message came too late'),
          'the arrival message came too late');
      expect(VoiceFeedback.extract('I have feedback: the arrival message came too late'),
          'the arrival message came too late');
      expect(VoiceFeedback.extract('report issue the map is wrong'), 'the map is wrong');
      expect(VoiceFeedback.extract('report an issue about the stairs warning'), 'the stairs warning');
      expect(VoiceFeedback.extract('I want to report a problem that it said left'), 'it said left');
    });

    test('the keyword only: empty (the app asks for the text, #317)', () {
      for (final s in ['feedback', 'Feedback.', 'give feedback', 'I have feedback', 'I want to report an issue',
          'report issue', "I'd like to give some feedback"]) {
        expect(VoiceFeedback.extract(s), '', reason: s);
      }
    });

    test('the problem before the keyword: the whole phrase', () {
      expect(VoiceFeedback.extract('the arrival came too late feedback'), 'the arrival came too late feedback');
    });

    test('destinations and names are not feedback', () {
      for (final s in ['kitchen', 'the front door', 'rename desk to reception', 'issue desk', 'report room',
          'feedbacks', 'reporter office']) {
        expect(VoiceFeedback.extract(s), isNull, reason: s);
      }
    });

    test('any of the recognizer alternatives can be the feedback', () {
      expect(VoiceFeedback.fromAlternatives(['feed back the cue', 'feedback the cue']), 'the cue');
      expect(VoiceFeedback.fromAlternatives(['kitchen', 'kitten']), isNull);
      expect(VoiceFeedback.fromAlternatives(['feedback', 'feed back the cue']), 'the cue');
      expect(VoiceFeedback.fromAlternatives(['feedback', 'kitchen']), '');
    });
  });

  group('report', () {
    late List<http.Request> sent;
    late int status;
    late List<String> said;
    late ReportOutbox outbox;
    String? retryAfter;

    IssueReporter reporter() => IssueReporter(
        baseUrl: () => 'https://host/mapper/api',
        token: () async => 'tok',
        client: MockClient((r) async {
          if (status != 200) {
            return http.Response(jsonEncode({'detail': status == 429 ? 'Please wait 20 s, then send your report again.' : 'down'}),
                status, headers: {if (retryAfter != null) 'retry-after': retryAfter!});
          }
          sent.add(r);
          return http.Response(jsonEncode({'id': 'r${sent.length}'}), 200);
        }))
      ..screen = 'Localizing'
      ..mapId = 'map-1';

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      sent = [];
      status = 200;
      said = [];
      retryAfter = null;
      IssueReporter.notBefore = DateTime.fromMillisecondsSinceEpoch(0);
    });

    VoiceFeedback voiceFeedback(IssueReporter? r, {Future<List<String>> Function(String)? ask}) {
      outbox = ReportOutbox(reporter: () => r);
      addTearDown(outbox.cancel);
      return VoiceFeedback(say: said.add, reporter: () => r, ask: ask, outbox: outbox);
    }

    test('sent with source voice and the screen, then thanks', () async {
      final r = reporter();
      await voiceFeedback(r).handle('the turn cue came too late');
      final body = jsonDecode(sent.single.body) as Map;
      expect(body['text'], 'the turn cue came too late');
      expect(body['source'], 'voice');
      expect(body['page'], 'Localizing');
      expect(body['map_id'], 'map-1');
      expect(said, [VoiceFeedback.thanks]);
      expect(VoiceFeedback.thanks, 'Thank you for giving feedback to help us improve.');
    });

    test('a report that cannot be sent is kept, said so, and sent later by the outbox, one at a time', () async {
      final r = reporter();
      final fb = voiceFeedback(r);
      status = 503;
      await fb.handle('first');
      expect(said, [VoiceFeedback.notSent]);
      expect((await fb.pending.all()).map((p) => (p.text, p.source)), [('first', 'voice')]);
      expect(outbox.scheduled, isTrue);
      status = 200;
      await fb.handle('second'); // the new one goes first; the kept one waits for the server's 30 s
      expect(sent.map((q) => (jsonDecode(q.body) as Map)['text']), ['second']);
      expect(said.last, VoiceFeedback.thanks);
      expect(await outbox.flush(), isFalse); // too soon after 'second'
      IssueReporter.notBefore = DateTime.fromMillisecondsSinceEpoch(0);
      expect(await outbox.flush(), isTrue);
      expect(sent.map((q) => (jsonDecode(q.body) as Map)['text']), ['second', 'first']);
      expect(await fb.pending.all(), isEmpty);
    });

    test('429: kept, and sent again after Retry-After', () async {
      final r = reporter();
      final fb = voiceFeedback(r);
      status = 429;
      retryAfter = '20';
      await fb.handle('too soon');
      expect(said, [VoiceFeedback.notSent]);
      final wait = IssueReporter.notBefore.difference(DateTime.now()).inSeconds;
      expect(wait, inInclusiveRange(18, 20));
      expect(await outbox.flush(), isFalse); // not before Retry-After
      expect(sent, isEmpty);
    });

    test('no server set: kept on the phone', () async {
      final fb = voiceFeedback(null);
      await fb.handle('no server');
      expect(said, [VoiceFeedback.notSent]);
      expect((await fb.pending.all()).single.text, 'no server');
    });

    test("'feedback' alone asks 'What is the problem?' and sends the answer", () async {
      final asked = <String>[];
      final fb = voiceFeedback(reporter(), ask: (q) async {
        asked.add(q);
        return ['the voice is too quiet'];
      });
      await fb.handle(VoiceFeedback.fromAlternatives(['feedback'])!);
      expect(asked, ['What is the problem?']);
      expect((jsonDecode(sent.single.body) as Map)['text'], 'the voice is too quiet');
      expect(said, [VoiceFeedback.thanks]);
    });

    test('never an empty report: no answer, or the keyword again, sends nothing', () async {
      for (final answer in [<String>[], ['feedback'], ['  ']]) {
        said.clear();
        final fb = voiceFeedback(reporter(), ask: (q) async => answer);
        await fb.handle('');
        expect(sent, isEmpty, reason: '$answer');
        expect(await fb.pending.all(), isEmpty);
        expect(said, [VoiceFeedback.nothing]);
      }
      await PendingReports().add('  ', 'x'); // never kept either
      expect(await PendingReports().all(), isEmpty);
    });
  });
}
