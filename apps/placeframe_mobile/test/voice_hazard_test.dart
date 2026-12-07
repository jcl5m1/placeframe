// #569 (design rule "hazard cues first"): the voice assistant's answers and questions never delay a warning. The
// speech queue rule is #537's (test/speech_order_test.dart); these tests check it for the assistant's cues: the
// questions of lib/navigate.dart (key 'suggest': "Bathroom 1, or bathroom 2?", "Do you want directions?") and of
// lib/voice_command.dart (key 'ask'), and the answers (priority 3 info).
import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/voice.dart';

class _Voice extends Voice {
  final spoken = <(String, String, double)>[]; // (id, text, start time)
  double now = 0;
  List<String> get texts => [for (final s in spoken) s.$2];

  @override
  Future<bool> speak(String text, String id, {double rate = 1.0}) async {
    spoken.add((id, text, now));
    return true;
  }

  @override
  Future<void> stop() async {}
  @override
  Future<void> vibrate(List<int> pattern) async {}

  void end() => onDone!(spoken.last.$1);
}

Cue hazard(double t, String text, {String key = 'h'}) => Cue(t, CueKind.warning, text, priority: 2, key: key);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a hazard 0.5 s into an assistant answer starts at once (less than 0.3 s)', () {
    final v = _Voice(), s = Speaker(v);
    s.say(Cue(0, CueKind.info, 'You are in the hallway. Near you: the front door, 3 metres.', priority: 3));
    v.now = s.now = 0.5;
    s.say(hazard(0.5, 'Box on the right.'));
    expect(v.texts.last, 'Box on the right.');
    expect(v.spoken.last.$3 - 0.5, lessThan(0.3));
  });

  for (final key in ['suggest', 'ask']) {
    test('a cut question ($key) is said again after the warning, once', () {
      final v = _Voice(), s = Speaker(v);
      const q = 'Bathroom 1, or bathroom 2? Or say the name.';
      s.say(Cue(0, CueKind.info, q, priority: 3, key: key));
      s.say(hazard(0.4, 'Stairs ahead.'));
      expect(v.texts, [q, 'Stairs ahead.']);
      v.end(); // the warning ends
      expect(v.texts, [q, 'Stairs ahead.', q]);
      v.end(); // the question ends
      expect(v.texts.where((t) => t == q).length, 2);
      expect(s.queue.speaking, isNull);
    });
  }

  test('"stairs now" still cuts everything, also a question', () {
    final v = _Voice(), s = Speaker(v);
    s.say(Cue(0, CueKind.info, 'Do you want directions?', priority: 3, key: 'suggest'));
    s.say(hazard(0.2, 'Box on the right.'));
    s.say(Cue(0.3, CueKind.warning, 'Stairs now.', priority: 4, key: 'stairs_now'));
    expect(v.texts.last, 'Stairs now.');
  });

  test('a 10 s assistant answer and 3 hazards: no hazard starts later than without the answer', () {
    List<double> starts({required bool answer}) {
      final v = _Voice(), s = Speaker(v);
      if (answer) {
        s.say(Cue(0, CueKind.info, 'A long answer of the assistant that takes ten seconds to say.', priority: 3));
      }
      final out = <double>[];
      for (final (t, text) in [(1.0, 'Box on the right.'), (4.0, 'Step down ahead.'), (7.0, 'Narrow passage.')]) {
        v.now = s.now = t;
        s.say(hazard(t, text));
        out.add(v.spoken.lastWhere((x) => x.$2 == text).$3);
        v.now = s.now = t + 1.5; // each warning takes 1.5 s
        v.end();
      }
      return out;
    }

    final alone = starts(answer: false), withAnswer = starts(answer: true);
    for (var i = 0; i < 3; i++) {
      expect(withAnswer[i], lessThanOrEqualTo(alone[i]));
    }
  });
}
