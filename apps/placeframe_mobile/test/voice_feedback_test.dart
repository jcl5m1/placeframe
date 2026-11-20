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

    test('nothing after the keyword: the whole phrase', () {
      expect(VoiceFeedback.extract('give feedback'), 'give feedback');
      expect(VoiceFeedback.extract('I want to report an issue'), 'I want to report an issue');
      expect(VoiceFeedback.extract('report issue'), 'report issue');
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
    });
  });

  group('report', () {
    late List<http.Request> sent;
    late int status;
    late List<String> said;

    IssueReporter reporter() => IssueReporter(
        baseUrl: () => 'https://host/mapper/api',
        token: () async => 'tok',
        client: MockClient((r) async {
          if (status != 200) return http.Response(jsonEncode({'detail': 'down'}), status);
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
    });

    test('sent with source voice and the screen, then thanks', () async {
      final r = reporter();
      await VoiceFeedback(say: said.add, reporter: () => r).handle('the turn cue came too late');
      final body = jsonDecode(sent.single.body) as Map;
      expect(body['text'], 'the turn cue came too late');
      expect(body['source'], 'voice');
      expect(body['page'], 'Localizing');
      expect(body['map_id'], 'map-1');
      expect(said, [VoiceFeedback.thanks]);
      expect(VoiceFeedback.thanks, 'Thank you for giving feedback to help us improve.');
    });

    test('a report that cannot be sent is kept, said so, and sent with the next', () async {
      final r = reporter();
      final fb = VoiceFeedback(say: said.add, reporter: () => r);
      status = 503;
      await fb.handle('first');
      expect(said, [VoiceFeedback.notSent]);
      expect((await fb.pending.all()).map((p) => p.text), ['first']);
      status = 200;
      await fb.handle('second');
      expect(sent.map((q) => (jsonDecode(q.body) as Map)['text']), ['first', 'second']);
      expect(await fb.pending.all(), isEmpty);
      expect(said.last, VoiceFeedback.thanks);
    });

    test('no server set: kept on the phone', () async {
      final said = <String>[];
      final fb = VoiceFeedback(say: said.add, reporter: () => null);
      await fb.handle('no server');
      expect(said, [VoiceFeedback.notSent]);
      expect((await fb.pending.all()).single.text, 'no server');
    });
  });
}
