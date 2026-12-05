import 'dart:async';

import 'package:flutter/services.dart';

// The recording upload queue as the screens see it. The queue itself, the upload job and the token are native
// (Android: kotlin/.../transfer, platform channel placeframe/transfer): they must run when no screen exists, after
// an app restart and after a phone restart. This file only reads the state and sends the user's commands.

// The states of a queue row (St in Transfer.kt).
abstract final class RowState {
  static const selected = 'selected', copying = 'copying', copyWaiting = 'copy_waiting', copied = 'copied';
  static const uploading = 'uploading', uploadWaiting = 'upload_waiting', uploaded = 'uploaded';
  static const processing = 'processing', done = 'done', jobFailed = 'job_failed';
  static const paused = 'paused', cancelled = 'cancelled', failed = 'failed';
}

class QueueRow {
  const QueueRow({
    required this.id,
    required this.name,
    required this.size,
    required this.state,
    this.uploadedBytes = 0,
    this.copiedBytes = 0,
    this.errorCode,
    this.errorText,
    this.jobState,
    this.jobText,
    this.nextTryMs = 0,
    this.user = '',
    this.server = '',
    this.hasCopy = false,
    this.keepCopy = false,
    this.newMap = false,
    this.mapId,
    this.createdMs = 0,
    this.fromCamera = false,
  });

  factory QueueRow.fromMap(Map<dynamic, dynamic> m) => QueueRow(
        id: (m['id'] as num).toInt(),
        name: m['name'] as String? ?? '',
        size: (m['size'] as num?)?.toInt() ?? 0,
        state: m['state'] as String? ?? '',
        uploadedBytes: (m['uploaded_bytes'] as num?)?.toInt() ?? 0,
        copiedBytes: (m['copied_bytes'] as num?)?.toInt() ?? 0,
        errorCode: m['error_code'] as String?,
        errorText: m['error_text'] as String?,
        jobState: m['job_state'] as String?,
        jobText: m['job_text'] as String?,
        nextTryMs: (m['next_try_ms'] as num?)?.toInt() ?? 0,
        user: m['user'] as String? ?? '',
        server: m['server'] as String? ?? '',
        hasCopy: m['has_copy'] == true,
        keepCopy: m['keep_copy'] == true,
        newMap: m['new_map'] == true,
        mapId: m['map_id'] as String?,
        createdMs: (m['created_ms'] as num?)?.toInt() ?? 0,
        fromCamera: m['camera_path'] != null,
      );

  final int id;
  final String name;
  final int size;
  final String state;
  final int uploadedBytes, copiedBytes;
  final String? errorCode, errorText;
  final String? jobState, jobText;
  final int nextTryMs;
  final String user, server;
  final bool hasCopy, keepCopy, newMap;
  final String? mapId;
  final int createdMs;
  final bool fromCamera; // the recording comes from a camera: it has a copy phase before the upload

  bool get waitsForSignIn => state == RowState.uploadWaiting && errorCode == 'sign_in';
  bool get isFinal => const {RowState.done, RowState.jobFailed, RowState.cancelled, RowState.failed}.contains(state);
  bool get canPause =>
      const {RowState.copied, RowState.uploading, RowState.uploadWaiting}.contains(state) || isCopyPhase;

  // Paused before the copy from the camera was complete.
  bool get pausedInCopy => state == RowState.paused && fromCamera && copiedBytes < size;

  bool get isCopyPhase => const {RowState.selected, RowState.copying, RowState.copyWaiting}.contains(state);

  // The part of the upload that is done, 0 to 100.
  int get percent => size <= 0 ? 0 : (uploadedBytes * 100 ~/ size).clamp(0, 100);

  // The part of the copy from the camera that is done, 0 to 100.
  int get copyPercent => size <= 0 ? 0 : (copiedBytes * 100 ~/ size).clamp(0, 100);
}

// "6.2 GB", "340 MB".
String shownSize(int bytes) => bytes >= 1 << 30
    ? '${(bytes / (1 << 30)).toStringAsFixed(1)} GB'
    : bytes >= 1 << 20
        ? '${(bytes / (1 << 20)).round()} MB'
        : '${(bytes / 1024).ceil()} kB';

// "6.2 gigabytes", "340 megabytes": for the screen reader and the app's voice.
String spokenSize(int bytes) => bytes >= 1 << 30
    ? '${(bytes / (1 << 30)).toStringAsFixed(1)} gigabytes'
    : bytes >= 1 << 20
        ? '${(bytes / (1 << 20)).round()} megabytes'
        : '${(bytes / 1024).ceil()} kilobytes';

// The state of a row as one short text. A wait for the network or the server is a normal state, not an error.
String rowStatus(QueueRow r, {required bool allowMetered}) {
  switch (r.state) {
    case RowState.selected:
      return 'Waits for its copy from the camera';
    case RowState.copying:
      return 'Copying from the camera, ${r.copyPercent} percent';
    case RowState.copyWaiting:
      return r.errorCode == 'no_space'
          ? 'Waits for space on the phone, ${r.copyPercent} percent copied'
          : 'Waits for the camera, ${r.copyPercent} percent copied';
    case RowState.copied:
      return allowMetered ? 'Waits for the network' : 'Waits for Wi-Fi';
    case RowState.uploading:
      return 'Uploading, ${r.percent} percent';
    case RowState.uploadWaiting:
      if (r.waitsForSignIn) return 'Sign in again to continue the upload';
      if (r.errorCode == 'server_busy' || r.errorCode == 'other_device') {
        return 'Waits for the server: ${r.errorText ?? ''}'.trim();
      }
      if (r.errorCode == 'no_network') {
        return '${allowMetered ? 'Waits for the network' : 'Waits for Wi-Fi'}, ${r.percent} percent uploaded';
      }
      return 'Waits for the connection, ${r.percent} percent uploaded';
    case RowState.uploaded:
      return 'Uploaded';
    case RowState.processing:
      final stage = r.jobState == 'running' && r.jobText != null ? ', step ${r.jobText}' : '';
      return r.jobState == 'running' ? 'Placeframe builds the map$stage' : 'Uploaded. Waits for the map build';
    case RowState.done:
      return r.jobText == null ? 'Map ready' : 'Map ready: ${r.jobText}';
    case RowState.jobFailed:
      return 'The map build failed: ${r.errorText ?? r.jobText ?? 'no reason given'}';
    case RowState.paused:
      return r.pausedInCopy
          ? 'Paused, ${r.copyPercent} percent copied from the camera'
          : 'Paused, ${r.percent} percent uploaded';
    case RowState.cancelled:
      return 'Cancelled';
    case RowState.failed:
      return r.errorCode == 'bad_copy'
          ? 'Not copied from the camera: ${r.errorText ?? 'the copy is not complete'}'
          : 'Not uploaded: ${r.errorText ?? 'the server refused the file'}';
  }
  return r.state;
}

// A row as one sentence for TalkBack: "VID_1.insv, 6.2 gigabytes. Uploading, 64 percent."
String rowLabel(QueueRow r, {required bool allowMetered}) =>
    '${r.name}, ${spokenSize(r.size)}. ${rowStatus(r, allowMetered: allowMetered)}.';

// What the app's voice says for a change of a row, with the cue key (lib/speech_level.dart), or null for no speech.
// A wait for Wi-Fi, for the server or for a retry is normal and is not said. The sign-in line has its own path
// (ImportQueue.takeSignInNotice), so it is said one time for all rows. The end of the copy from the camera is said one
// time for all rows too (the "phase" event, lib/import_speech.dart): a row that goes to 'copied' or to
// 'copy_waiting' is not said here.
({String text, String key})? spokenChange(QueueRow? before, QueueRow after) {
  if (before == null || before.state == after.state) {
    if (before != null && after.state == RowState.copying) {
      for (final mark in const [25, 50, 75]) {
        if (before.copyPercent < mark && after.copyPercent >= mark) {
          return (text: 'Copying ${after.name}. $mark percent.', key: 'import:progress');
        }
      }
    }
    if (before != null && after.state == RowState.uploading) {
      for (final mark in const [25, 50, 75]) {
        if (before.percent < mark && after.percent >= mark) {
          return (text: 'Uploading ${after.name}. $mark percent.', key: 'import:progress');
        }
      }
    }
    return null;
  }
  switch (after.state) {
    case RowState.uploaded:
      return (text: 'Uploaded: ${after.name}. Placeframe now builds the map.', key: 'import');
    case RowState.processing:
      // The copy was cleaned up after 'uploaded' (already said), or the server had the recording before.
      return before.state == RowState.uploaded
          ? null
          : (text: 'Uploaded: ${after.name}. Placeframe now builds the map.', key: 'import');
    case RowState.done:
      return (text: after.jobText == null ? 'Map ready.' : 'Map ready: ${after.jobText}.', key: 'import');
    case RowState.jobFailed:
      return (text: 'Problem with the recording ${after.name}: ${after.errorText ?? 'the map build failed'}.', key: 'import');
    case RowState.failed:
      return (
        text: after.errorCode == 'bad_copy'
            ? 'The recording ${after.name} was not copied from the camera: ${after.errorText ?? 'the copy is not complete'}'
            : 'The recording ${after.name} was not uploaded: ${after.errorText ?? 'the server refused the file'}.',
        key: 'import'
      );
  }
  return null;
}

class QueueChange {
  const QueueChange(this.id, this.row);
  final int id;
  final QueueRow? row; // null: the row was removed
}

class PickedFile {
  const PickedFile(this.path, this.name, this.size, this.modifiedMs);
  final String path, name;
  final int size, modifiedMs;
}

// An error answer of the native side, with a text for the user.
class QueueException implements Exception {
  const QueueException(this.code, this.message);
  final String code, message;
  @override
  String toString() => message;
}

class ImportQueue {
  ImportQueue({MethodChannel? channel, Stream<dynamic>? events})
      : _channel = channel ?? const MethodChannel('placeframe/transfer'),
        _events = events ?? const EventChannel('placeframe/transfer/events').receiveBroadcastStream();

  // The app's queue. Null on a platform or in a test without one.
  static ImportQueue? instance;

  final MethodChannel _channel;
  final Stream<dynamic> _events;
  final _rows = <int, QueueRow>{};
  final _changes = StreamController<QueueChange>.broadcast();
  final _signIn = StreamController<void>.broadcast();
  final _spoken = StreamController<({String text, String key})>.broadcast();
  final _camera = StreamController<Map<dynamic, dynamic>>.broadcast();
  StreamSubscription<dynamic>? _sub;
  bool allowMetered = false;

  // All rows, oldest first.
  List<QueueRow> get rows => _rows.values.toList()..sort((a, b) => a.id.compareTo(b.id));
  Stream<QueueChange> get changes => _changes.stream;

  // The session ended and recordings wait for a sign-in.
  Stream<void> get signInNeeded => _signIn.stream;

  // The texts for the app's voice (spokenChange).
  Stream<({String text, String key})> get spoken => _spoken.stream;

  // The events of the import from a camera: {type: camera, ...} and {type: phase, ...} (lib/camera_import.dart).
  Stream<Map<dynamic, dynamic>> get cameraEvents => _camera.stream;

  Future<T> _call<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on PlatformException catch (e) {
      throw QueueException(e.code, e.message ?? 'The upload queue has a problem.');
    }
  }

  // Null when the phone can run the upload job, else the reason ("Needs Android 14").
  Future<String?> unsupported() async {
    try {
      return await _channel.invokeMethod<String>('unsupported');
    } on MissingPluginException {
      return 'Not available on this device';
    }
  }

  // Reads the queue and starts to listen for changes.
  Future<void> start() async {
    _sub ??= _events.listen(_onEvent, onError: (Object _) {});
    await reload();
  }

  Future<void> reload() async {
    final list = await _call(() => _channel.invokeListMethod<dynamic>('queue'));
    final s = await _call(() => _channel.invokeMapMethod<String, dynamic>('settings'));
    allowMetered = s?['allow_metered'] == true;
    _rows
      ..clear()
      ..addEntries((list ?? const []).map((m) => QueueRow.fromMap(m as Map)).map((r) => MapEntry(r.id, r)));
    _changes.add(const QueueChange(0, null));
  }

  void _onEvent(dynamic e) {
    if (e is! Map) return;
    switch (e['type']) {
      case 'row':
        final r = QueueRow.fromMap(e['row'] as Map);
        final say = spokenChange(_rows[r.id], r);
        _rows[r.id] = r;
        _changes.add(QueueChange(r.id, r));
        if (say != null) _spoken.add(say);
      case 'removed':
        final id = (e['id'] as num).toInt();
        _rows.remove(id);
        _changes.add(QueueChange(id, null));
      case 'sign_in_needed':
        _signIn.add(null);
      case 'camera' || 'phase':
        _camera.add(e);
    }
  }

  // Adds recordings that are on the phone. The queue owns the files from now on: it deletes each file when the
  // server has it (unless [keepCopy]). [mapId] is an existing map; without it the recordings make a new map.
  Future<List<int>> enqueue(List<PickedFile> files,
      {required String server, required String user, String? mapId, String folder = '', String newName = '', bool replace = false, bool keepCopy = false}) async {
    final ids = await _call(() => _channel.invokeListMethod<dynamic>('enqueue', {
          'files': [
            for (final f in files) {'path': f.path, 'name': f.name, 'size': f.size, 'modified_ms': f.modifiedMs}
          ],
          'target': {'map_id': mapId, 'new_map': mapId == null, 'folder': folder},
          'new_name': newName,
          'replace': replace,
          'keep_copy': keepCopy,
          'server': server,
          'user': user,
        }));
    return [for (final i in ids ?? const []) (i as num).toInt()];
  }

  Future<void> pause(int id) => _call(() => _channel.invokeMethod<void>('pause', {'id': id}));
  Future<void> resume(int id) => _call(() => _channel.invokeMethod<void>('resume', {'id': id}));
  Future<void> retry(int id) => _call(() => _channel.invokeMethod<void>('retry', {'id': id}));
  Future<void> cancel(int id) => _call(() => _channel.invokeMethod<void>('cancel', {'id': id}));
  Future<void> remove(int id) => _call(() => _channel.invokeMethod<void>('remove', {'id': id}));
  Future<void> deleteCopy(int id) => _call(() => _channel.invokeMethod<void>('deleteCopy', {'id': id}));

  // Asks the server for the job states of the uploaded recordings now.
  Future<void> refresh() => _call(() => _channel.invokeMethod<void>('refresh'));

  // The setting "Upload recordings on mobile data".
  Future<void> setAllowMetered(bool v) async {
    await _call(() => _channel.invokeMapMethod<String, dynamic>('settings', {'allow_metered': v}));
    allowMetered = v;
    _changes.add(const QueueChange(0, null));
  }

  // True one time after the session ended while recordings wait: the app then says the sign-in line.
  Future<bool> takeSignInNotice() async {
    try {
      return await _channel.invokeMethod<bool>('takeSignInNotice') ?? false;
    } catch (_) {
      return false;
    }
  }

  // The end of the last copy from the camera that was not said yet (the "phase copy_done" event), one time.
  Future<Map<dynamic, dynamic>?> takeCopyNotice() async {
    try {
      return await _channel.invokeMapMethod<dynamic, dynamic>('takeCopyNotice');
    } catch (_) {
      return null;
    }
  }

  // Debug builds: Android's file picker. The picked file is copied into the app's private storage. Null: the user
  // picked nothing.
  Future<PickedFile?> pickLocalFile() async {
    final m = await _call(() => _channel.invokeMapMethod<String, dynamic>('pickLocalFile'));
    if (m == null) return null;
    return PickedFile(m['path'] as String, m['name'] as String, (m['size'] as num).toInt(), (m['modified_ms'] as num).toInt());
  }

  // Emulator tests: a channel method by name.
  Future<dynamic> raw(String method, [Map<String, dynamic>? args]) => _channel.invokeMethod<dynamic>(method, args);

  void dispose() {
    _sub?.cancel();
    _changes.close();
    _signIn.close();
    _spoken.close();
    _camera.close();
  }
}
