import 'dart:async';

import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import 'guidance.dart';
import 'issue_report.dart';
import 'sim.dart';
import 'speech_level.dart';
import 'voice_feedback.dart';

// The phone's voice for spoken directions (task #43). On Android: text to speech on the navigation-guidance audio
// stream (other audio is ducked), the system speech dialog, vibration patterns (android/.../Voice.kt). Elsewhere
// (or if that fails): the screen reader's announcement and the standard haptic feedback.
class Voice {
  Voice() {
    _sub = _events.receiveBroadcastStream().listen((e) {
      if (e is! Map) return;
      // The utterance timing as Android reports it (for the tests' check of the spoken audio: tool/sim_test).
      if (e['event'] == 'start' || e['event'] == 'done') {
        Sim.event({'ev': 'tts_${e['event']}', 'id': e['id'], if (e['how'] != null) 'how': e['how']});
      }
      if (e['event'] == 'done') onDone?.call(e['id'] as String? ?? '');
      if (e['event'] == 'barge') {
        Sim.event({'ev': 'barge_in'});
        onBarge?.call();
      }
    }, onError: (Object _) {});
  }

  static const _channel = MethodChannel('placeframe/voice');
  static const _events = EventChannel('placeframe/voice/events');
  StreamSubscription<dynamic>? _sub;
  void Function(String id)? onDone;
  // The user spoke over the app (BargeIn.kt): the app's speech was stopped already.
  void Function()? onBarge;

  // Listens for the user's voice over the app's speech (true), or stops (false). False when not possible.
  Future<bool> bargeIn(bool on) async {
    try {
      return await _channel.invokeMethod<bool>('bargeIn', {'on': on}) ?? false;
    } catch (_) {
      return false;
    }
  }

  // Called when the microphone opens: speech was cut, so the speech queue must not wait for its end (Speaker).
  void Function()? onListen;
  bool native = true;
  // Voice feedback (#127, lib/voice_feedback.dart): a phrase with 'feedback' or 'report an issue' goes here instead
  // of to the screen that asked; listen() then returns nothing, and lastWasFeedback tells the screen not to say
  // that it heard nothing.
  Future<void> Function(String text)? onFeedback;
  bool lastWasFeedback = false;

  // The text-to-speech engine and voice in use: {"engine", "voice", "locale", "engines": [...]}; empty when unknown.
  Future<Map<String, dynamic>> ttsInfo() async {
    try {
      return Map<String, dynamic>.from(await _channel.invokeMethod<Map<dynamic, dynamic>>('ttsInfo') ?? const {});
    } catch (_) {
      return const {};
    }
  }

  // Says [text] at once (cuts what is being said). False when the native voice is not available.
  Future<bool> speak(String text, String id, {double rate = 1.0}) async {
    if (native) {
      try {
        if (await _channel.invokeMethod<bool>('speak', {'text': text, 'id': id, 'flush': true, 'rate': rate}) == true) {
          return true;
        }
      } on MissingPluginException {
        native = false;
      } on PlatformException {
        native = false;
      }
    }
    // Fallback: the screen reader says it (TalkBack / VoiceOver).
    // ignore: deprecated_member_use
    await SemanticsService.announce(text, TextDirection.ltr);
    Timer(Duration(milliseconds: 400 * text.split(' ').length), () => onDone?.call(id));
    return false;
  }

  // The work item guide's voice (test_guide.dart, user feedback 11-29): another voice of the same language when the
  // phone has one, and a higher pitch, so the test steps sound different from the app.
  static const guidePitch = 1.3, guideRate = 0.95;
  Future<bool> speakGuide(String text, String id, {double rate = 1.0}) async {
    if (native) {
      try {
        return await _channel.invokeMethod<bool>('speak',
                {'text': text, 'id': id, 'flush': true, 'rate': rate * guideRate, 'pitch': guidePitch, 'alt_voice': true}) ==
            true;
      } catch (_) {}
    }
    return speak(text, id, rate: rate);
  }

  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }

  // Vibration pattern: off/on durations in milliseconds, starting with a pause.
  Future<void> vibrate(List<int> pattern) async {
    try {
      await _channel.invokeMethod<void>('vibrate', {'pattern': pattern});
    } catch (_) {
      await HapticFeedback.heavyImpact();
    }
  }

  static const patterns = {
    Haptic.tick: [0, 40],
    Haptic.turn: [0, 70, 90, 70],
    Haptic.warning: [0, 250, 120, 250],
    Haptic.arrive: [0, 80, 70, 80, 70, 300],
    Haptic.alert: [0, 450, 150, 450],
  };

  Future<void> haptic(Haptic h) async {
    final p = patterns[h];
    if (p != null) await vibrate(p);
  }

  Future<void> keepScreenOn(bool on) async {
    try {
      await _channel.invokeMethod<void>('keepScreenOn', {'on': on});
    } catch (_) {}
  }

  Future<bool> screenReaderOn() async {
    try {
      return await _channel.invokeMethod<bool>('screenReader') ?? false;
    } catch (_) {
      return false;
    }
  }

  // The system speech dialog: what the user said (best first), empty when cancelled. Throws when the phone has no
  // speech recognition. feedback: false when the answer is a report already (the feedback form, #317), so that
  // 'feedback' in it is not taken as voice feedback.
  Future<List<String>> listen({String prompt = 'Where to?', bool feedback = true}) async {
    // Silence first: the microphone must not hear the app's own voice (user feedback 11-29).
    await stop();
    onListen?.call();
    final r = await _channel.invokeMethod<List<dynamic>>('listen', {'prompt': prompt});
    final said = [for (final s in r ?? const []) s as String];
    Sim.event({'ev': 'listen_result', 'phrases': said});
    final report = !feedback || onFeedback == null ? null : VoiceFeedback.fromAlternatives(said);
    lastWasFeedback = report != null;
    if (report != null) {
      onFeedback!(report);
      return const [];
    }
    return said;
  }

  // Duplex (Duplex.kt): the microphone opens now, while the question [echo] is said; the answer, best first (empty:
  // nothing heard). Null when not possible (no permission or recognizer): then the speech dialog after the question.
  Future<List<String>?> listenDuplex(String echo, {int timeoutMs = 12000, bool feedback = true}) async {
    List<dynamic>? r;
    try {
      r = await _channel.invokeMethod<List<dynamic>>('listenDuplex', {'echo': echo, 'timeout_ms': timeoutMs});
    } catch (_) {
      return null;
    }
    if (r == null) return null;
    final said = [for (final s in r) s as String];
    Sim.event({'ev': 'listen_result', 'phrases': said, 'duplex': true});
    final report = !feedback || onFeedback == null ? null : VoiceFeedback.fromAlternatives(said);
    lastWasFeedback = report != null;
    if (report != null) {
      onFeedback!(report);
      return const [];
    }
    return said;
  }

  void dispose() {
    _sub?.cancel();
    stop();
  }
}

// Speaks the engine's cues one at a time through SpeechQueue (lib/guidance.dart): urgent cues cut less urgent ones,
// stale cues are dropped. The vibration of a cue plays when the cue starts.
class Speaker {
  Speaker(this.voice, {this.rate = 1.0, this.progress}) {
    voice.onDone = _done;
    voice.onListen = _cut;
    voice.onBarge = _barged;
    // The feedback form and voice feedback ask "What is the problem?" with this speaker's voice (#317).
    IssueReporter.listen = askReport;
  }

  // Asks [question] (cue key 'ask') and listens (ask); 'feedback' in the answer is not voice feedback. Throws when the
  // phone has no speech recognition.
  Future<List<String>> askReport(String question) =>
      ask(Cue(now, CueKind.info, question, priority: 3, key: 'ask'), prompt: question, feedback: false);

  // The speech dialog cut what was being said: no 'done' comes for it. Without this, the next cues (for example
  // 'Starting directions' after a spoken destination) wait behind it and are dropped as stale.
  void _cut() {
    queue.clear();
    _currentId = null;
    _bargeCue = null; // the native listen stopped the barge-in microphone
    _awaitDone?.complete();
    _awaitDone = _awaited = _awaitedId = null;
  }

  final Voice voice;
  double rate;
  final double? Function()? progress; // the user's distance along the route (for stale cues)
  final queue = SpeechQueue();
  void Function(Cue c)? onStart; // a cue starts to be said
  double now = 0; // AR clock of the latest pose
  int _n = 0;
  String? _currentId;
  final List<String> history = []; // what was said, newest first (shown on screen)

  Cue? _awaited;
  String? _awaitedId;
  Completer<void>? _awaitDone;

  // Says [c] and completes when it has been said (or cut, or dropped, or after [timeout]): for a prompt before the
  // speech dialog, which takes the audio and the microphone.
  Future<void> sayAndWait(Cue c, {Duration timeout = const Duration(seconds: 6)}) {
    _awaitDone?.complete();
    final done = _awaitDone = Completer<void>();
    _awaited = c;
    _awaitedId = null;
    say(c);
    return done.future.timeout(timeout, onTimeout: () {});
  }

  // Settings > Verbose speech (lib/speech_level.dart): off, a cue whose key is verbose is not said (only logged).
  // [verboseSetting]: read at each cue (the Settings switch works at once); null: [verbose].
  bool verbose = false;
  bool Function()? verboseSetting;
  bool _muted(String key, String text) {
    if (spoken(key, verbose: verboseSetting?.call() ?? verbose)) return false;
    Sim.event({'ev': 'cue_muted', 'key': key, 'text': text});
    return true;
  }

  void say(Cue c) {
    if (_muted(c.key, c.text)) {
      if (identical(c, _awaited)) {
        _awaitDone?.complete();
        _awaitDone = _awaited = null;
      }
      return;
    }
    // The app's own speech always wins over the work item guide: a guide text being said is cut, and said again
    // when the app is silent.
    if (_guideId != null) {
      _guidePending ??= _guideText;
      _guideId = null;
    }
    final start = queue.offer(c, now, progress: progress?.call());
    // The awaited cue was cut and waits to be said again: the end of the cut utterance is not its end.
    final a = _awaited;
    if (start != null && a != null && queue.waiting(a)) _awaitedId = null;
    if (start != null) _start(start);
  }

  // The work item guide (test_guide.dart): never cuts or queues over the app's speech. Its text waits until the app
  // is silent (only the newest waits), and is said in the guide's own voice (Voice.speakGuide).
  String? _guidePending, _guideText, _guideId;
  bool get silent => _currentId == null && queue.speaking == null;

  // [key]: 'guide', or 'guide:auto' for a step the guide says by itself (verbose only).
  void sayGuide(String text, {String key = 'guide'}) {
    if (_muted(key, text)) return;
    _guidePending = text;
    _maybeGuide();
  }

  void _maybeGuide() {
    final g = _guidePending;
    if (g == null || !silent) return;
    if (_guideId != null) return; // the guide is speaking: the newest text follows when it ends
    _guidePending = null;
    final id = 'guide${_n++}';
    _guideId = id;
    _guideText = g;
    Sim.event({'ev': 'cue', 'id': id, 't': double.parse(now.toStringAsFixed(2)), 'kind': 'guide', 'key': 'test_guide',
        'priority': -1, 'haptic': 'none', 'text': g});
    voice.speakGuide(g, id, rate: rate);
  }

  // Barge-in (Config.bargeIn): while a cue with one of these keys is said, the microphone listens for the user's
  // voice; [onBarge] then gets the cue that was cut.
  static const bargeKeys = {'ask', 'suggest', 'where'};
  bool bargeIn = false;
  void Function(Cue c)? onBarge;
  Cue? _bargeCue;

  // A question asked with the microphone open (user, device test barge-in 11-29): listening starts with the
  // question, the user can answer or interrupt at once; the app's own voice is filtered out (Duplex.kt). Without
  // barge-in, or when it is not possible: the question, then the speech dialog.
  bool _duplex = false;
  Future<List<String>> ask(Cue question, {required String prompt, bool feedback = true}) async {
    if (bargeIn) {
      _duplex = true;
      final answer = voice.listenDuplex(question.text, feedback: feedback);
      say(question);
      final r = await answer;
      _duplex = false;
      if (r != null) {
        if (_currentId != null && r.isNotEmpty) stop(); // answered over the question
        return r;
      }
    }
    await sayAndWait(question);
    return voice.listen(prompt: prompt, feedback: feedback);
  }

  void _bargeFor(Cue? c) {
    final on = bargeIn && !_duplex && c != null && bargeKeys.contains(c.key);
    if (on == (_bargeCue != null)) {
      _bargeCue = on ? c : null;
      return;
    }
    _bargeCue = on ? c : null;
    voice.bargeIn(on);
  }

  void _barged() {
    final c = _bargeCue;
    _bargeCue = null;
    if (c == null) return;
    voice.bargeIn(false); // stopped on the native side already: keep both sides in step
    // The native side stopped the speech already; its 'done' (cut) follows and ends the cue as usual.
    onBarge?.call(c);
  }

  void _start(Cue c) {
    _bargeFor(c);
    final id = 'cue${_n++}';
    _currentId = id;
    if (identical(c, _awaited)) _awaitedId = id;
    Sim.event({'ev': 'cue', 'id': id, 't': double.parse(now.toStringAsFixed(2)), 'kind': c.kind.name, 'key': c.key,
        'priority': c.priority, 'haptic': c.haptic.name, 'text': c.text});
    onStart?.call(c);
    history.insert(0, c.text);
    if (history.length > 20) history.removeLast();
    voice.haptic(c.haptic);
    voice.speak(c.text, id, rate: rate);
  }

  void _done(String id) {
    if (id == _guideId) {
      _guideId = null;
      _maybeGuide();
      return;
    }
    if (id == _awaitedId) {
      _awaitDone?.complete();
      _awaitDone = _awaited = _awaitedId = null;
    }
    if (id != _currentId) return; // a cut utterance
    _currentId = null;
    _bargeFor(null);
    final next = queue.finished(now, progress: progress?.call());
    if (next != null) {
      _start(next);
    } else {
      _maybeGuide();
    }
  }

  void stop() {
    queue.clear();
    _currentId = null;
    _bargeFor(null);
    voice.stop();
  }
}
