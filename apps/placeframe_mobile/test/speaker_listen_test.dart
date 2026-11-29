import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/voice.dart';

// The speech dialog cuts what the app is saying (user feedback 11-29): the speech queue must not wait for the cut
// text's end, or the next cue ('Starting directions' after a spoken destination) is never said.
class _Voice extends Voice {
  final spoken = <String>[];
  final guide = <String>[];
  final barge = <bool>[];
  @override
  Future<bool> bargeIn(bool on) async {
    barge.add(on);
    return true;
  }

  @override
  Future<bool> speakGuide(String text, String id, {double rate = 1.0}) async {
    guide.add(text);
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a cue after the microphone opened is said at once', () {
    final v = _Voice();
    final s = Speaker(v);
    s.say(Cue(0, CueKind.info, 'Where would you like to go?', priority: 3));
    expect(v.spoken, ['Where would you like to go?']);
    s.say(Cue(0, CueKind.info, 'Starting directions to the sink.', priority: 2));
    expect(v.spoken.length, 1); // without the microphone: waits behind the prompt
    s.stop();
    s.say(Cue(0, CueKind.info, 'Where would you like to go?', priority: 3));
    v.onListen!(); // the speech dialog opened and cut the prompt
    s.say(Cue(1, CueKind.info, 'Starting directions to the sink.', priority: 2));
    expect(v.spoken.last, 'Starting directions to the sink.');
  });

  test('the work item guide waits for the app to be silent, and the app speech cuts it (user feedback 11-29)', () {
    final v = _Voice();
    final s = Speaker(v);
    s.say(Cue(0, CueKind.position, 'You are in the kitchen.', priority: 3, key: 'where'));
    s.sayGuide('Step 3 of 3. Tap Where am I?.');
    expect(v.guide, isEmpty); // waits: the app speaks
    s.sayGuide('Step 3 of 3. Tap Where am I?. Newer text.'); // only the newest waits
    v.onDone!('cue0'); // the app is silent
    expect(v.guide, ['Step 3 of 3. Tap Where am I?. Newer text.']);
    // The app speaks again while the guide speaks: the app wins at once, and the guide text is said again after it.
    s.say(Cue(1, CueKind.turn, 'Turn left.', priority: 1));
    expect(v.spoken.last, 'Turn left.');
    v.onDone!('guide1'); // the cut guide text ends: nothing yet, the app still speaks
    expect(v.guide, hasLength(1));
    v.onDone!('cue2');
    expect(v.guide, hasLength(2));
    expect(v.guide.last, 'Step 3 of 3. Tap Where am I?. Newer text.');
  });

  test('barge-in: the microphone listens only while a question, suggestions or Where am I? is said', () {
    final v = _Voice();
    final s = Speaker(v)..bargeIn = true;
    final cut = <Cue>[];
    s.onBarge = cut.add;
    s.say(Cue(0, CueKind.turn, 'Turn left.', priority: 3));
    expect(v.barge, isEmpty); // not for directions
    v.onDone!('cue0');
    final q = Cue(1, CueKind.info, "I could not find kitchn. Did you mean the kitchen?", priority: 3, key: 'suggest');
    s.say(q);
    expect(v.barge, [true]);
    v.onBarge!(); // the user speaks: the native side stopped the speech
    expect(cut.single, same(q));
    v.onDone!('cue1'); // its 'cut' end
    expect(v.barge, [true, false]);
    // Off in the settings: never.
    final off = Speaker(_Voice())..bargeIn = false;
    off.say(Cue(2, CueKind.position, 'You are in the kitchen.', priority: 3, key: 'where'));
    expect((off.voice as _Voice).barge, isEmpty);
  });
}
