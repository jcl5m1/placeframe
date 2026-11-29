import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/voice.dart';

// The speech dialog cuts what the app is saying (user feedback 11-29): the speech queue must not wait for the cut
// text's end, or the next cue ('Starting directions' after a spoken destination) is never said.
class _Voice extends Voice {
  final spoken = <String>[];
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
}
