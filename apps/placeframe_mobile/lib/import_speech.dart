import 'dart:async';

import 'package:flutter/widgets.dart';

import 'import_queue.dart';

const signInLine = 'Sign in again to continue the upload. The recordings stay on the phone.';

// The app's voice for the upload queue. It speaks only while the app is in front: an event that comes in the
// background is a notification (TalkBack reads it). A wait for Wi-Fi or for the server is not said. When the session
// ended while recordings wait, the sign-in line is said one time: at once when the app is in front, else when the
// user opens the app again.
class ImportSpeech with WidgetsBindingObserver {
  ImportSpeech(this.queue, this.say);

  final ImportQueue queue;
  final void Function(String text, String key) say; // key: a cue key of lib/speech_level.dart
  final _subs = <StreamSubscription<dynamic>>[];
  bool _front = true;

  void start() {
    WidgetsBinding.instance.addObserver(this);
    _subs.add(queue.spoken.listen((s) {
      if (_front) say(s.text, s.key);
    }));
    _subs.add(queue.signInNeeded.listen((_) => _signIn()));
    _signIn();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _front = state == AppLifecycleState.resumed;
    if (_front) _signIn();
  }

  Future<void> _signIn() async {
    if (!_front) return;
    if (await queue.takeSignInNotice()) say(signInLine, 'import');
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final s in _subs) {
      s.cancel();
    }
  }
}
