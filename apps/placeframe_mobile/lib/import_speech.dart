import 'dart:async';

import 'package:flutter/widgets.dart';

import 'import_queue.dart';

const signInLine = 'Sign in again to continue the upload. The recordings stay on the phone.';

// All texts that the app's voice says for Import from camera, in one place. Each one goes through the Speaker with
// the cue key 'import' (always said) or 'import:progress' (verbose speech only), see lib/speech_level.dart. A normal
// wait has no text here: the search for the camera, the wait for Wi-Fi and the wait for the server are not said.
abstract final class ImportText {
  static String recordings(int n) => n == 1 ? '1 recording' : '$n recordings';
  static String _isAre(int n) => n == 1 ? 'is' : 'are';

  // The screen opens.
  static const searching = 'Turn the camera on and keep it near the phone. Searching for the camera.';
  static String found(String model) => 'Found: $model. Connecting.';

  // Before an Android system dialog opens: what comes and which button to choose. The keys are the dialog kinds of
  // the native side (CameraDialog in CameraSource.kt), and 'notifications' for the notification permission.
  static const dialogs = <String, String>{
    'notifications': 'Android now asks to send notifications. Choose Allow.',
    'bluetooth_permission': 'Android now asks to find devices that are near. Choose Allow.',
    'wifi_join': 'Android now asks to connect to the camera. Choose Connect.',
    'folder_picker': "The Android folder picker opens now. Go to the camera's drive, choose Use this folder, then choose "
        'Allow.',
  };
  static String dialog(String kind) => dialogs[kind] ?? 'An Android dialog opens now. Choose Allow.';

  // "Connected to the X5. Battery 80 percent. 5 recordings, 3 are new. 3 selected, 14.8 gigabytes."
  static String connected(String model, int? battery, int total, int fresh, int selected, int selectedBytes) {
    final b = battery == null ? '' : ' Battery $battery percent.';
    if (total == 0) return 'Connected to the $model.$b No recordings on the camera.';
    final news = fresh == 0 ? 'none is new' : '$fresh ${_isAre(fresh)} new';
    final sel = selected == 0 ? ' Nothing is selected.' : ' $selected selected, ${spokenSize(selectedBytes)}.';
    return 'Connected to the $model.$b ${recordings(total)}, $news.$sel';
  }

  static String lowBattery(int percent) => 'Camera battery $percent percent. Connect the camera to power.';
  static String continues(int n) => 'The copy of ${recordings(n)} continues. Keep the camera on and near the phone.';

  // Camera to phone at about 25 megabytes each second.
  static int copyMinutes(int bytes) => (bytes / (25 * 1000 * 1000) / 60).ceil().clamp(1, 100000);
  static String started(int n, int bytes) {
    final m = copyMinutes(bytes);
    return 'Copying ${recordings(n)} from the camera. About ${m == 1 ? '1 minute' : '$m minutes'}. '
        'Keep the camera on and near the phone.';
  }

  static String notAllFit(int fit, int missingBytes) => 'Not enough space on the phone for all recordings: '
      '${spokenSize(missingBytes)} are missing. Only the ${fit == 1 ? 'oldest recording is' : '$fit oldest recordings are'} '
      'copied.';

  static String uploadStarts(bool allowMetered) =>
      allowMetered ? 'The upload starts when the phone has a connection.' : 'The upload starts when the phone is on Wi-Fi.';

  // The end of the copy: all on the phone, the camera is gone, or the phone is full.
  static String copyEnd({required String reason, required int copied, required int total, int failed = 0,
      bool cable = false, bool allowMetered = false}) {
    final part = '$copied of ${recordings(total)} ${_isAre(copied)} on the phone.';
    switch (reason) {
      case 'done':
        final head = failed == 0 && copied == total
            ? (total == 1 ? 'The recording is on the phone.' : 'All $total recordings are on the phone.')
            : '$part ${failed > 0 ? '${recordings(failed)} could not be copied. Open Import status for the reason. ' : ''}'
                .trim();
        return '$head You can turn the camera off.${copied > 0 ? ' ${uploadStarts(allowMetered)}' : ''}';
      case 'storage_full':
        return "The phone's storage is full. $part Make space on the phone and open Import to continue.";
      default:
        return 'The camera is not connected. $part '
            '${cable ? 'Connect the cable again' : 'Turn the camera on'} and open Import to continue.';
    }
  }

  // Errors, each with what to do.
  static const notFound = 'No camera found. Turn the camera on, keep it near the phone, and choose Search again.';
  static const cameraGone = 'The camera is not connected. Turn the camera on and choose Search again.';
  static String notInBuild(String label) => '$label is not in this build.';
  static const nothingSelected = 'No recording is selected. Select a recording first.';
  static const chooseMap = 'Choose a map first, or choose Create a new map.';
  static const signIn = 'Sign in first.';
  static const serverUnknown = 'The server did not answer. Recordings that are on the server already can show as new.';
  static String problem(String text) => 'Import has a problem: $text';
}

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
    _subs.add(queue.cameraEvents.listen((e) {
      if (e['type'] == 'phase' && e['phase'] == 'copy_done') _copyEnd();
    }));
    _signIn();
    _copyEnd();
  }

  // The end of the copy from the camera is said one time: at once when the app is in front, else when the user
  // opens the app again (a notification tells it in the background).
  Future<void> _copyEnd() async {
    if (!_front) return;
    final e = await queue.takeCopyNotice();
    if (e == null || e['reason'] == 'stopped') return;
    say(
        ImportText.copyEnd(
            reason: e['reason'] as String? ?? 'done',
            copied: (e['copied'] as num?)?.toInt() ?? 0,
            total: (e['total'] as num?)?.toInt() ?? 0,
            failed: (e['failed'] as num?)?.toInt() ?? 0,
            cable: e['cable'] == true,
            allowMetered: queue.allowMetered),
        'import');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _front = state == AppLifecycleState.resumed;
    if (_front) {
      _signIn();
      _copyEnd();
    }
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
