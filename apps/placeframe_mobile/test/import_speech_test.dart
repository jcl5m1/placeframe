import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/import_speech.dart';
import 'package:placeframe_mobile/voice.dart';

// The speech of Import from camera with the app's real speech queue (emulator test import_folder, 12-05): the user
// chose "Use a cable or a card" while the app spoke. The app then said the old line "No camera found. ... choose
// Search again." and dropped the cable step, because the step waited longer than the queue's time limit.
class _Voice extends Voice {
  final spoken = <(String, String)>[]; // (id, text), in the order of the starts

  List<String> get texts => [for (final s in spoken) s.$2];
  String idOf(String text) => spoken.lastWhere((s) => s.$2 == text).$1;

  @override
  Future<bool> speak(String text, String id, {double rate = 1.0}) async {
    spoken.add((id, text));
    return true;
  }

  @override
  Future<bool> bargeIn(bool on) async => true;

  @override
  Future<void> stop() async {}

  @override
  Future<void> vibrate(List<int> pattern) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // As lib/main.dart gives the Import screen its voice: a needed text is the screen's new state.
  void say(Speaker s, String text) => s.say(importCue(s.now, text, 'import', state: true));
  final picker = ImportText.dialog('folder_picker_no_drive');

  test('the user chooses "Use a cable or a card" while the app speaks: the cable step is said, the old lines are not', () async {
    final v = _Voice();
    final s = Speaker(v)..now = 34.4;
    // The screen opens: the search line starts.
    say(s, ImportText.searching);
    final searching = v.idOf(ImportText.searching);
    // 0.4 s later no camera answered. The search line is not true any more: it is cut.
    s.now = 34.8;
    say(s, ImportText.notFound);
    expect(v.texts, [ImportText.searching, ImportText.notFound]);
    final notFound = v.idOf(ImportText.notFound);
    v.onDone!(searching); // Android reports the end of the cut line: nothing more starts
    expect(v.texts.length, 2);
    // 0.7 s later, in the middle of "No camera found", the user chooses "Use a cable or a card".
    s.now = 35.5;
    say(s, ImportText.cableSearching);
    expect(v.texts.last, ImportText.cableSearching); // said at once
    v.onDone!(notFound);
    expect(v.texts.length, 3);
    // 10 s later the phone found no drive: the app says the folder picker's buttons and waits for the end.
    s.now = 45.6;
    var said = false;
    final wait = s.sayAndWait(importCue(s.now, picker, 'import', state: true), timeout: sayTimeout(picker)).then((_) => said = true);
    expect(v.texts.last, picker);
    await Future<void>.delayed(Duration.zero);
    expect(said, isFalse); // Android's folder picker does not open before the end of the line
    s.now = 62;
    v.onDone!(v.idOf(picker));
    await wait;
    expect(said, isTrue);
    expect(v.texts, [ImportText.searching, ImportText.notFound, ImportText.cableSearching, picker]);
    expect(s.queue.dropped.map((c) => c.text), [ImportText.searching, ImportText.notFound, ImportText.cableSearching]);
  });

  test('an old line that still waits is removed by the new state, and the new state is said at once', () {
    final v = _Voice();
    final s = Speaker(v)..now = 10;
    s.say(Cue(10, CueKind.position, 'You are in the kitchen. Facing the sink, 1 metre ahead.', priority: 3, key: 'where'));
    say(s, ImportText.searching); // waits behind the answer
    s.now = 10.4;
    say(s, ImportText.notFound); // the search ended: the search line is removed, this line waits
    s.now = 11;
    say(s, ImportText.cableSearching); // the user's choice
    expect(v.texts.length, 1);
    s.now = 14;
    v.onDone!(v.spoken.first.$1);
    // Only the line that is true now.
    expect(v.texts.sublist(1), [ImportText.cableSearching]);
    v.onDone!(v.spoken.last.$1);
    expect(v.texts.length, 2);
  });

  test('an instruction is never dropped because it waited too long', () {
    final v = _Voice();
    final s = Speaker(v)..now = 100;
    // A long answer of the app is being said (not a text of the Import screen: nothing cancels it).
    s.say(Cue(100, CueKind.position, 'You are in the kitchen. Facing the sink, 1 metre ahead.', priority: 3, key: 'where'));
    say(s, ImportText.cableSearching);
    s.say(Cue(100, CueKind.info, 'A text with no keep.', priority: 3, key: 'other'));
    expect(v.texts.length, 1);
    // 20 s later (the queue's limit is 8 s) the answer ends.
    s.now = 120;
    v.onDone!(v.spoken.first.$1);
    expect(v.texts.last, ImportText.cableSearching);
    v.onDone!(v.spoken.last.$1);
    expect(v.texts.length, 2); // the other text was too old
    expect(s.queue.dropped.map((c) => c.text), ['A text with no keep.']);
  });

  // #529: import texts had priority 3, above hazards (2): a hazard waited behind them.
  group('import texts come after directions and hazards', () {
    Cue hazard(double t, {int priority = 2}) =>
        Cue(t, CueKind.warning, 'Caution, stairs going down ahead in 3 metres.', priority: priority, key: 'ev:hazard:h1');
    Cue turn(double t) => Cue(t, CueKind.turn, 'Turn left now.', priority: 3, key: 'turn:1:now');

    // #537: a hazard also cuts the answer that is being said; the answer is said again after the hazards.
    test('a hazard queued after an import text is said first', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.say(Cue(10, CueKind.position, 'You are in the kitchen.', priority: 3, key: 'where'));
      s.say(importCue(10, ImportText.cableSearching, 'import'));
      s.say(Cue(10.5, CueKind.warning, 'Narrow passage in 2 metres.', priority: 1, key: 'ev:hazard:n1'));
      s.say(hazard(10.6));
      expect(v.texts, ['You are in the kitchen.', 'Narrow passage in 2 metres.', 'Caution, stairs going down ahead in 3 metres.']);
      s.now = 11;
      for (var i = 0; i < 2; i++) {
        v.onDone!(v.spoken.last.$1);
      }
      expect(v.texts, [
        'You are in the kitchen.',
        'Narrow passage in 2 metres.',
        'Caution, stairs going down ahead in 3 metres.',
        'You are in the kitchen.',
        ImportText.cableSearching,
      ]);
    });

    test('a hazard or a direction queued after an import text is said before it', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.say(Cue(10, CueKind.position, 'You are in the kitchen.', priority: 3, key: 'where'));
      s.say(importCue(10, 'Uploaded 1 of 2.', 'import'));
      s.say(importCue(10, ImportText.lowBattery(10), 'import'));
      s.say(hazard(10.2));
      s.say(turn(10.3));
      s.say(Cue(10.4, CueKind.door, 'Door on the left.', priority: 1, key: 'ev:door:d1'));
      expect(v.texts, ['You are in the kitchen.', 'Caution, stairs going down ahead in 3 metres.']);
      for (var i = 0; i < 5; i++) {
        v.onDone!(v.spoken.last.$1);
      }
      expect(v.texts, [
        'You are in the kitchen.',
        'Caution, stairs going down ahead in 3 metres.',
        'You are in the kitchen.',
        'Turn left now.',
        'Door on the left.',
        'Uploaded 1 of 2.',
        ImportText.lowBattery(10),
      ]);
    });

    test('a hazard cuts an import text; a needed import text is said again after the hazard', () {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      s.say(importCue(10, ImportText.cableSearching, 'import'));
      final cut = v.spoken.last.$1;
      s.say(hazard(11, priority: 1)); // also the narrow passage (priority 1) cuts it
      expect(v.texts.last, 'Caution, stairs going down ahead in 3 metres.');
      v.onDone!(cut); // the end of the cut utterance: nothing starts
      expect(v.texts.length, 2);
      s.now = 30; // a needed text is not dropped for its age
      v.onDone!(v.spoken.last.$1);
      expect(v.texts, [ImportText.cableSearching, 'Caution, stairs going down ahead in 3 metres.', ImportText.cableSearching]);
    });

    test('a progress text that a hazard cut is not said again', () {
      final v = _Voice();
      final s = Speaker(v)
        ..now = 10
        ..verbose = true; // progress texts are said only with verbose speech
      s.say(importCue(10, 'Copying VID_1.insv. 50 percent.', 'import:progress'));
      s.say(hazard(10.5));
      v.onDone!(v.spoken.last.$1);
      expect(v.texts, ['Copying VID_1.insv. 50 percent.', 'Caution, stairs going down ahead in 3 metres.']);
    });

    test('a dialog waits for the end of its line when a hazard cut the line', () async {
      final v = _Voice();
      final s = Speaker(v)..now = 10;
      var said = false;
      final wait = s.sayAndWait(importCue(10, picker, 'import', state: true), timeout: sayTimeout(picker)).then((_) => said = true);
      final first = v.spoken.last.$1;
      s.say(hazard(12));
      v.onDone!(first); // the cut utterance ends
      await Future<void>.delayed(Duration.zero);
      expect(said, isFalse);
      v.onDone!(v.spoken.last.$1); // the hazard ends: the line is said again
      expect(v.texts.last, picker);
      await Future<void>.delayed(Duration.zero);
      expect(said, isFalse);
      v.onDone!(v.spoken.last.$1);
      await wait;
      expect(said, isTrue);
    });
  });

  test('a progress text and a confirmation can be dropped; they do not cancel the screen state', () {
    expect(importCue(0, 'Copying. 50 percent.', 'import:progress').keep, isFalse);
    expect(importCue(0, 'Selected. 3 selected.', 'import:confirm').keep, isFalse);
    final c = importCue(0, 'Uploaded 1 of 2.', 'import');
    expect(c.keep, isTrue);
    expect(c.cancels, isEmpty);
    expect(c.tag, isNull);
  });

  test('the wait before an Android dialog is longer than the speaking time of each dialog line', () {
    // Measured on the emulator: the folder picker line (58 words) takes 16 s.
    expect(sayTimeout(picker).inSeconds, greaterThan(25));
    for (final text in ImportText.dialogs.values) {
      final words = text.split(' ').length;
      expect(sayTimeout(text).inMilliseconds, greaterThan(words * 400 + 4000), reason: text);
    }
  });

  test('the notification line is said only when Android will show its dialog', () {
    expect(notificationDialogComes(granted: false, sdk: 34, refusedForGood: false), isTrue);
    expect(notificationDialogComes(granted: true, sdk: 34, refusedForGood: false), isFalse); // allowed already
    expect(notificationDialogComes(granted: false, sdk: 32, refusedForGood: false), isFalse); // Android 12: no dialog
    expect(notificationDialogComes(granted: false, sdk: 34, refusedForGood: true), isFalse); // refused two times
  });
}
