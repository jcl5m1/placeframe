import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/speech_level.dart';
import 'package:placeframe_mobile/test_guide.dart';
import 'package:placeframe_mobile/device_tests.dart';
import 'package:placeframe_mobile/voice.dart';

// Verbose speech (#321): off, only the needed texts are said; on, all texts.
class _Voice extends Voice {
  final spoken = <String>[];
  @override
  Future<bool> bargeIn(bool on) async => true;

  @override
  Future<bool> speakGuide(String text, String id, {double rate = 1.0}) async {
    spoken.add('guide: $text');
    return true;
  }

  @override
  Future<bool> speak(String text, String id, {double rate = 1.0}) async {
    spoken.add(text);
    return true;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> vibrate(List<int> pattern) async {}
}

// One cue per key, each said alone (the voice says 'done' after each), so the queue does not drop any.
List<String> _sayAll(Speaker s, _Voice v, List<String> keys) {
  var n = 0;
  for (final k in keys) {
    final before = v.spoken.length;
    s.say(Cue(n.toDouble(), CueKind.info, 'text $k', priority: 3, key: k));
    if (v.spoken.length > before) v.onDone!('cue${n++}');
  }
  return v.spoken;
}

const _needed = ['', 'start', 'turn:4.0:now', 'ev:door:L0_3:2.3', 'arrive', 'off', 'wrong', 'bear', 'stuck', 'where',
    'repeat', 'lost', 'stalled', 'certain', 'finding', 'go', 'ask', 'suggest', 'test_guide', 'guide'];
const _verbose = ['reassure', 'tracking', 'confirm', 'hint', 'guide:auto', 'guide:confirm'];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the table: needed keys, verbose keys, and an unknown key is needed', () {
    for (final k in _needed) {
      expect(speechLevelOf(k), SpeechLevel.needed, reason: k);
    }
    for (final k in _verbose) {
      expect(speechLevelOf(k), SpeechLevel.verbose, reason: k);
    }
    expect(speechLevelOf('a_new_key'), SpeechLevel.needed);
  });

  test('verbose off (the default): only the needed texts are said', () {
    final v = _Voice();
    final s = Speaker(v);
    expect(s.verbose, isFalse);
    expect(_sayAll(s, v, [..._needed, ..._verbose]), [for (final k in _needed) 'text $k']);
  });

  test('verbose on: every text is said', () {
    final v = _Voice();
    final s = Speaker(v)..verbose = true;
    expect(_sayAll(s, v, [..._verbose, ..._needed]), [for (final k in [..._verbose, ..._needed]) 'text $k']);
  });

  test('the setting is read at each cue (the Settings switch works at once)', () {
    var on = false;
    final v = _Voice();
    final s = Speaker(v)..verboseSetting = () => on;
    _sayAll(s, v, ['confirm']);
    expect(v.spoken, isEmpty);
    on = true;
    _sayAll(s, v, ['confirm']);
    expect(v.spoken, ['text confirm']);
  });

  test('sayAndWait of a muted cue completes at once', () async {
    final v = _Voice();
    final s = Speaker(v);
    await s.sayAndWait(Cue(0, CueKind.info, 'Directions stopped.', priority: 3, key: 'confirm'),
        timeout: const Duration(seconds: 30));
    expect(v.spoken, isEmpty);
  });

  test('work item guide: a step for a button is needed, the auto-advance and "Work item stopped." are verbose', () {
    for (final verbose in [false, true]) {
      final v = _Voice();
      final s = Speaker(v)..verbose = verbose;
      final g = TestGuide.instance
        ..say = s.sayGuide
        ..sayQueued = ((t) => s.sayGuide(t, key: 'guide:auto'))
        ..sayConfirm = ((t) => s.sayGuide(t, key: 'guide:confirm'));
      final t = DeviceTest({
        'id': 'x',
        'title': 'Test',
        'steps': ['One', 'Two', 'Three'],
        'expect': 'It works.',
      });
      g.start(t, null);
      v.onDone!('guide0');
      g.next(); // a button
      v.onDone!('guide1');
      g.next(queued: true); // the app saw the step done
      if (verbose) v.onDone!('guide2');
      g.stop();
      expect(v.spoken, [
        'guide: Test. Step 1: One Then tap Next.',
        'guide: Step 2: Two Then tap Next.',
        if (verbose) 'guide: Step 3: Three Then tap Done.',
        if (verbose) 'guide: Work item stopped.',
      ], reason: 'verbose $verbose');
      g
        ..sayQueued = null
        ..sayConfirm = null;
    }
  });
}
