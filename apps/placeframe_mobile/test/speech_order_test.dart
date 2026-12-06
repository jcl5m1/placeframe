import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/import_speech.dart';
import 'package:placeframe_mobile/voice.dart';

// #537: a hazard cue cuts any other text and is said before every waiting text; the cut text is said again after the
// hazard while it is still valid. The #534 design study found answers (priority 3) above hazards (priority 2).
class _Voice extends Voice {
  final spoken = <(String, String)>[]; // (id, text), in the order of the starts
  final guide = <String>[];
  final barge = <bool>[];

  List<String> get texts => [for (final s in spoken) s.$2];

  @override
  Future<bool> speak(String text, String id, {double rate = 1.0}) async {
    spoken.add((id, text));
    return true;
  }

  @override
  Future<bool> speakGuide(String text, String id, {double rate = 1.0}) async {
    guide.add(text);
    spoken.add((id, text));
    return true;
  }

  @override
  Future<bool> bargeIn(bool on) async {
    barge.add(on);
    return true;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> vibrate(List<int> pattern) async {}

  void end() => onDone!(spoken.last.$1);
}

const stairsText = 'Caution, stairs going down ahead in 3 metres.';
Cue hazard(double t, {int priority = 2, String text = stairsText, String key = 'ev:hazard:h1'}) =>
    Cue(t, CueKind.warning, text, priority: priority, key: key, haptic: Haptic.warning);
Cue stairsNow(double t) =>
    Cue(t, CueKind.warning, 'Stairs down now. Hold the handrail.', priority: 4, key: 'ev:stairs_now:s1:4.0');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Every class of cue the app says (the audit of #537), as the app makes it: the hazard cuts it; it is said again
  // after the hazard, or not.
  final classes = <String, (Cue, bool)>{
    'Where am I? answer': (Cue(10, CueKind.position, 'You are in the kitchen. Facing the sink.', priority: 3, key: 'where'), true),
    'Position unknown answer': (Cue(10, CueKind.position, 'Position unknown. Hold the phone up.', priority: 3), true),
    'Repeat answer': (Cue(10, CueKind.info, 'Walk 8 metres, then turn left.', priority: 3, key: 'repeat'), true),
    'destination answer': (Cue(10, CueKind.info, 'Starting directions to the sink.', priority: 3, key: 'go'), true),
    'suggestion': (Cue(10, CueKind.info, 'I could not find that. Did you mean the sink?', priority: 3, key: 'suggest'), true),
    'question': (Cue(10, CueKind.info, 'Where would you like to go?', priority: 3, key: 'ask'), true),
    'voice command reply': (Cue(10, CueKind.info, 'Directions stopped.', priority: 3), true),
    'confirmation': (Cue(10, CueKind.info, 'Localizing.', priority: 3, key: 'confirm'), true),
    'hint': (Cue(10, CueKind.info, 'Say help to hear what you can say.', priority: 1, key: 'hint'), true),
    'work item question': (Cue(10, CueKind.info, 'Passed or failed?', priority: 3, key: 'test_guide'), true),
    'start of a route': (Cue(10, CueKind.route, 'To the sink, 11 metres. Turn to 9 o\'clock.', priority: 3, key: 'start'), true),
    'turn now': (Cue(10, CueKind.turn, 'Turn left now.', priority: 3, key: 'turn:5.0:now', routeS: 5), true),
    'early turn warning': (Cue(10, CueKind.turn, 'In 3 metres, turn left.', priority: 1, key: 'turn:5.0:pre', routeS: 5), true),
    'bear': (Cue(10, CueKind.turn, 'Off the route. Bear left.', priority: 2, key: 'bear'), true),
    'stuck': (Cue(10, CueKind.turn, 'Turn to 9 o\'clock, then walk 2 metres.', priority: 3, key: 'stuck'), true),
    'off the route': (Cue(10, CueKind.offRoute, 'You are off the route. Stop. Finding a new route.', priority: 3, key: 'off'), true),
    'arrival': (Cue(10, CueKind.arrive, 'You have arrived at the sink.', priority: 2, key: 'arrive', routeS: 9), true),
    'door': (Cue(10, CueKind.door, 'Door in 2 metres.', priority: 1, key: 'ev:door:d1:4.0', routeS: 4), true),
    'end of the stairs': (Cue(10, CueKind.room, 'Bottom of the stairs, main level.', priority: 3, key: 'ev:stairs_end:s1:8.0'), true),
    'room name': (Cue(10, CueKind.room, 'You are in the hallway.', priority: 0, key: 'ev:room:r1:3.0'), false),
    'reassurance': (Cue(10, CueKind.info, 'On route. Keep going.', priority: 0, key: 'reassure'), false),
    'tracking lost': (GuidanceEngine.bad(10, GuidanceEngine.lostText, key: 'lost'), true),
    'finding the position': (GuidanceEngine.bad(10, 'Still finding your position.', key: 'finding', priority: 2), true),
    'loading the map': (GuidanceEngine.bad(10, 'Loading the map.', key: 'loading', priority: 1), true),
    'position found': (Cue(10, CueKind.position, 'Position found. 95 percent sure.', priority: 1, key: 'tracking'), true),
    'tracking is back': (Cue(10, CueKind.position, 'Tracking is back.', priority: 1, key: 'certain'), true),
    'import step (keep)': (importCue(10, 'Choose Allow in the dialog.', 'import', state: true), true),
    'import progress': (importCue(10, 'Copying. 50 percent.', 'import:progress'), false),
    'import confirmation': (importCue(10, 'Selected. 3 selected.', 'import:confirm'), false),
  };

  group('a hazard cuts every other text; the cut text is said again when still valid', () {
    for (final e in classes.entries) {
      final (cue, again) = e.value;
      test('${e.key} (priority ${cue.priority})${again ? '' : ': not said again'}', () {
        final v = _Voice();
        final s = Speaker(v)
          ..now = 10
          ..verbose = true;
        s.say(cue);
        expect(v.texts, [cue.text]);
        final cut = v.spoken.last.$1;
        s.now = 11;
        s.say(hazard(11));
        expect(v.texts.last, stairsText, reason: 'the hazard is said at once');
        v.onDone!(cut); // the end of the cut utterance: nothing starts
        expect(v.texts.length, 2);
        s.now = 14;
        v.end(); // the hazard ends
        expect(v.texts, [cue.text, stairsText, if (again) cue.text]);
      });
    }

    test('the narrow passage (a hazard of priority 1) also cuts an answer', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.say(Cue(10, CueKind.position, 'You are in the kitchen.', priority: 3, key: 'where'));
      s.say(hazard(10.5, priority: 1, text: 'Narrow passage in 2 metres.', key: 'ev:hazard:n1'));
      v.end();
      expect(v.texts, ['You are in the kitchen.', 'Narrow passage in 2 metres.', 'You are in the kitchen.']);
    });

    test('a work item guide text that the hazard cut is said again when the app is silent', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.sayGuide('Walk to the kitchen.');
      s.say(hazard(10.5));
      v.end();
      expect(v.texts, ['Walk to the kitchen.', stairsText, 'Walk to the kitchen.']);
      expect(v.guide, ['Walk to the kitchen.', 'Walk to the kitchen.']);
    });
  });

  group('hazards come before every waiting text', () {
    test('answers and turns that wait are said after the hazard', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.say(Cue(10, CueKind.door, 'Door in 2 metres.', priority: 1, key: 'ev:door:d1'));
      s.say(hazard(10.1));
      expect(v.texts.last, stairsText);
      s.say(Cue(10.2, CueKind.info, 'Directions stopped.', priority: 3));
      s.say(Cue(10.3, CueKind.turn, 'Turn left now.', priority: 3, key: 'turn:5.0:now'));
      s.say(hazard(10.4, priority: 1, text: 'Narrow passage in 2 metres.', key: 'ev:hazard:n1'));
      expect(v.texts.last, stairsText, reason: 'no text cuts the hazard');
      for (var i = 0; i < 4; i++) {
        v.end();
      }
      expect(v.texts, [
        'Door in 2 metres.',
        stairsText,
        'Narrow passage in 2 metres.',
        'Directions stopped.',
        'Turn left now.',
        'Door in 2 metres.',
      ]);
    });

    test('stairs now is the first hazard: it cuts the other hazards, and they keep their order', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.say(Cue(10, CueKind.position, 'You are in the kitchen.', priority: 3, key: 'where'));
      s.say(hazard(10.1, priority: 1, text: 'Narrow passage in 2 metres.', key: 'ev:hazard:n1'));
      s.say(hazard(10.2, text: 'Chair ahead in 2 metres.', key: 'ev:hazard:c1'));
      expect(v.texts.last, 'Chair ahead in 2 metres.', reason: 'priority 2 cuts the narrow passage');
      s.say(hazard(10.3));
      s.say(stairsNow(10.4));
      expect(v.texts.last, 'Stairs down now. Hold the handrail.');
      for (var i = 0; i < 2; i++) {
        v.end();
      }
      expect(v.texts, [
        'You are in the kitchen.',
        'Narrow passage in 2 metres.',
        'Chair ahead in 2 metres.',
        'Stairs down now. Hold the handrail.',
        stairsText,
        'You are in the kitchen.',
      ]);
    });

    test('a turn or an answer never cuts a hazard', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.say(hazard(10));
      s.say(Cue(10.1, CueKind.turn, 'Turn left now.', priority: 3, key: 'turn:5.0:now'));
      s.say(Cue(10.2, CueKind.position, 'You are in the kitchen.', priority: 3, key: 'where'));
      s.say(Cue(10.3, CueKind.offRoute, 'Wrong way. Turn around.', priority: 3, key: 'wrong'));
      expect(v.texts, [stairsText]);
    });
  });

  group('a cut direction is not said again when it is out of date', () {
    test('a newer instruction replaces a cut turn that waits', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.say(Cue(10, CueKind.turn, 'In 3 metres, turn left.', priority: 1, key: 'turn:5.0:pre', routeS: 5));
      s.say(hazard(10.5));
      s.say(Cue(11, CueKind.turn, 'Off the route. Bear right.', priority: 2, key: 'bear'));
      v.end();
      expect(v.texts, ['In 3 metres, turn left.', stairsText, 'Off the route. Bear right.']);
      expect(s.queue.dropped.map((c) => c.text), contains('In 3 metres, turn left.'));
    });

    test('a cut turn is not said again when a newer instruction already waits', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.say(Cue(10, CueKind.route, 'To the sink, 11 metres.', priority: 3, key: 'start'));
      s.say(Cue(10.2, CueKind.turn, 'Turn left now.', priority: 3, key: 'turn:5.0:now', routeS: 5));
      s.say(hazard(10.5));
      v.end();
      v.end();
      expect(v.texts, ['To the sink, 11 metres.', stairsText, 'Turn left now.']);
    });

    test('a cut answer is still said when a new instruction comes', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.say(Cue(10, CueKind.position, 'You are in the kitchen.', priority: 3, key: 'where'));
      s.say(hazard(10.5));
      s.say(Cue(11, CueKind.turn, 'Turn left now.', priority: 3, key: 'turn:5.0:now', routeS: 5));
      v.end();
      v.end();
      expect(v.texts, ['You are in the kitchen.', stairsText, 'You are in the kitchen.', 'Turn left now.']);
    });

    test('a cut direction whose point the user passed is not said again', () {
      var at = 0.0;
      final v = _Voice();
      final s = Speaker(v, progress: () => at)..now = 10;
      s.say(Cue(10, CueKind.door, 'Door in 2 metres.', priority: 1, key: 'ev:door:d1', routeS: 2));
      s.say(hazard(10.5));
      at = 2.5;
      v.end();
      expect(v.texts, ['Door in 2 metres.', stairsText]);
    });

    test('a cut direction drops after the queue limit, counted from the cut; a cut answer does not', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.say(Cue(10, CueKind.turn, 'Bear left.', priority: 1, key: 'bear'));
      s.now = 13;
      s.say(hazard(13)); // 3 s after the cue: within 4 s of the cut it is said
      s.now = 16;
      v.end();
      expect(v.texts.last, 'Bear left.');
      s.now = 16.5;
      s.say(hazard(16.5, text: 'Chair ahead.', key: 'ev:hazard:c1'));
      s.now = 21; // 4.5 s after the cut
      v.end();
      expect(v.texts, ['Bear left.', stairsText, 'Bear left.', 'Chair ahead.']);

      final v2 = _Voice();
      final s2 = Speaker(v2)..now = 10;
      s2.say(Cue(10, CueKind.position, 'You are in the kitchen.', priority: 3, key: 'where'));
      s2.say(hazard(10.5));
      s2.now = 40;
      v2.end();
      expect(v2.texts.last, 'You are in the kitchen.');
    });
  });

  test('barge-in: the microphone is off while the hazard is said, and on again for the answer said again', () {
    final v = _Voice();
    final s = Speaker(v)
      ..now = 10
      ..bargeIn = true;
    s.say(Cue(10, CueKind.position, 'You are in the kitchen.', priority: 3, key: 'where'));
    s.say(hazard(10.5));
    v.end();
    expect(v.barge, [true, false, true]);
    expect(v.texts.last, 'You are in the kitchen.');
  });

  test('a prompt that waits for its end (sayAndWait) ends after it is said again', () async {
    final v = _Voice();
    final s = Speaker(v)..now = 10;
    var said = false;
    final wait = s.sayAndWait(Cue(10, CueKind.info, 'Passed or failed?', priority: 3, key: 'test_guide')).then((_) => said = true);
    final first = v.spoken.last.$1;
    s.say(hazard(10.5));
    v.onDone!(first);
    v.end(); // the hazard
    await Future<void>.delayed(Duration.zero);
    expect(said, isFalse);
    expect(v.texts.last, 'Passed or failed?');
    v.end();
    await wait;
    expect(said, isTrue);
  });
}
