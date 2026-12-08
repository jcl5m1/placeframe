import 'dart:async';

import 'package:flutter/widgets.dart';

import 'guidance.dart';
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
    'folder_picker': "Android now shows a folder list. Choose the camera's drive, then choose Use this folder, then choose "
        "Allow. If the list shows the camera's drive already, choose Use this folder at once.",
    'folder_picker_no_drive': 'The phone does not see the camera as a drive. Android now shows a folder list. If the '
        "camera's drive is in the list, choose it. For recordings in a folder of this phone, open that folder. Then "
        'choose Use this folder, then choose Allow. To stop, choose Back.',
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
  static String started(int n, int bytes, {bool cable = false}) {
    final m = copyMinutes(bytes);
    return 'Copying ${recordings(n)} from the camera. About ${m == 1 ? '1 minute' : '$m minutes'}. '
        '${cable ? 'Keep the camera on and the cable connected.' : 'Keep the camera on and near the phone.'}';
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

  // The cable source ("Use a cable or a card"): the camera is a USB drive, or a card is in a card reader.
  static const cableSearching =
      "Turn the camera on and connect it to the phone with the cable. Searching for the camera's drive.";
  // What the camera shows is from the Insta360 manual for the X5 and X4 ("File Transfer" mode starts at the first
  // cable connection and the camera keeps the last mode). That the camera asks on its screen is an inference.
  static const cableNoDrive = 'The phone does not see the camera as a drive. Turn the camera on and connect the cable '
      "again. If the camera's screen asks for a USB mode, choose File Transfer. Then choose Use a cable or a card.";
  static const cableNoFolder = 'No folder was chosen. Choose Use a cable or a card to try again.';
  static const cableNoRecordings = "This folder has no Insta360 recordings. Choose Use a cable or a card, then choose "
      "the camera's drive or its DCIM folder.";
  static const cablePermission =
      'Android does not allow the folder any more. Choose Use a cable or a card and choose the folder again.';
  static const cableGone = "The camera's drive is not connected. Connect the cable again and choose Search again.";
  // In the middle of a copy: the copy waits about one minute for the drive.
  static const driveGone = "The camera's drive is not connected. Connect the cable again. The copy then continues by itself.";
  static const driveBack = "The camera's drive is connected again. The copy continues.";

  static String notInBuild(String label) => '$label is not in this build.';
  // "Not now" in the Insta360 SDK consent dialog.
  static const sdkNotNow = 'The Insta360 connection stays off. To import, choose Use a cable or a card. '
      'To use Wi-Fi, choose Search again and then Agree.';
  static const nothingSelected = 'No recording is selected. Select a recording first.';
  static const chooseMap = 'Choose a map first, or choose Create a new map.';
  static const signIn = 'Sign in first.';
  static const serverUnknown = 'The server did not answer. Recordings that are on the server already can show as new.';
  static String problem(String text) => 'Import has a problem: $text';
}

// The cue for a text of Import from camera and of the upload queue.
// - A needed text (key 'import') is never dropped because it waited in the speech queue (Cue.keep): these texts
//   tell the user what to do (which button comes in an Android dialog, connect the cable), and the user cannot see
//   that a text was dropped. A progress text or a confirmation can be dropped when it is late.
// - [state]: the text is the new state of the Import screen (a step of the connection, a problem, the start of the
//   copy, the answer to a button). It makes the screen's older texts untrue (the rule of #283): one that waits is
//   removed, and one that is being said is cut, so the new text is said at once. Example: the user chooses "Use a
//   cable or a card" while the app says "No camera found. ... choose Search again." Then the cable step is said,
//   not the old line.
const importStateTag = 'import:screen';
// - Priority 1, the lowest place in the speech queue: a hazard or a direction is never said after an import text
//   (SpeechQueue.isImportCue). A hazard cuts an import text; a needed text is then said again after it.
Cue importCue(double now, String text, String key, {bool state = false}) => Cue(now, CueKind.info, text,
    priority: 1, key: key, keep: key == 'import', tag: state ? importStateTag : null, cancels: state ? const {importStateTag} : const {});

// How long the app waits for a text to be said before it opens an Android dialog: the speaking time of the text
// (the slowest voice says about 2 words each second) and 5 s. A fixed 8 s opened the folder picker in the middle of
// the picker's instruction, which takes 16 s to say.
Duration sayTimeout(String text) => Duration(milliseconds: 5000 + 500 * text.trim().split(RegExp(r'\s+')).length);

// True when Android will show its notification dialog if the app asks now. Android 12 and older have no such
// dialog. After the user refused two times, Android shows no dialog any more ([refusedForGood]: the app keeps that
// answer of the last request, because Android does not tell it before a request).
bool notificationDialogComes({required bool granted, required int? sdk, required bool refusedForGood}) =>
    !granted && (sdk == null || sdk >= 33) && !refusedForGood;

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
