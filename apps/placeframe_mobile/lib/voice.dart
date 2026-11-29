import 'dart:async';

import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import 'guidance.dart';
import 'sim.dart';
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
    }, onError: (Object _) {});
  }

  static const _channel = MethodChannel('placeframe/voice');
  static const _events = EventChannel('placeframe/voice/events');
  StreamSubscription<dynamic>? _sub;
  void Function(String id)? onDone;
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
  // speech recognition.
  Future<List<String>> listen({String prompt = 'Where to?'}) async {
    // Silence first: the microphone must not hear the app's own voice (user feedback 11-29).
    await stop();
    onListen?.call();
    final r = await _channel.invokeMethod<List<dynamic>>('listen', {'prompt': prompt});
    final said = [for (final s in r ?? const []) s as String];
    Sim.event({'ev': 'listen_result', 'phrases': said});
    final feedback = onFeedback == null ? null : VoiceFeedback.fromAlternatives(said);
    lastWasFeedback = feedback != null;
    if (feedback != null) {
      onFeedback!(feedback);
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
  }

  // The speech dialog cut what was being said: no 'done' comes for it. Without this, the next cues (for example
  // 'Starting directions' after a spoken destination) wait behind it and are dropped as stale.
  void _cut() {
    queue.clear();
    _currentId = null;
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

  void say(Cue c) {
    final start = queue.offer(c, now, progress: progress?.call());
    if (start != null) _start(start);
  }

  void _start(Cue c) {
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
    if (id == _awaitedId) {
      _awaitDone?.complete();
      _awaitDone = _awaited = _awaitedId = null;
    }
    if (id != _currentId) return; // a cut utterance
    _currentId = null;
    final next = queue.finished(now, progress: progress?.call());
    if (next != null) _start(next);
  }

  void stop() {
    queue.clear();
    _currentId = null;
    voice.stop();
  }
}
