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

// Another user's map near the recording that takes contributions (the server's shared_candidate, #517). The server
// does not add the recording to it without the user's consent.
class SharedCandidate {
  const SharedCandidate({required this.mapId, this.name, this.owner, this.distanceM});

  static SharedCandidate? fromMap(Object? m) {
    if (m is! Map || m['map_id'] is! String) return null;
    return SharedCandidate(
        mapId: m['map_id'] as String,
        name: m['name'] as String?,
        owner: m['owner'] as String?,
        distanceM: (m['distance_m'] as num?)?.round());
  }

  final String mapId;
  final String? name, owner;
  final int? distanceM;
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
    this.newName = '',
    this.folder = '',
    this.replace = false,
    this.allowShared = false,
    this.uploadId,
    this.locationNote,
    this.matchText,
    this.matchGps,
    this.serverMapName,
    this.shared,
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
        newName: m['new_name'] as String? ?? '',
        folder: m['folder'] as String? ?? '',
        replace: m['replace'] == true,
        allowShared: m['allow_shared'] == true,
        uploadId: m['upload_id'] as String?,
        locationNote: m['location_note'] as String?,
        matchText: m['match_text'] as String?,
        matchGps: m['match_gps'] as String?,
        serverMapName: m['server_map_name'] as String?,
        shared: SharedCandidate.fromMap(m['shared_candidate']),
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
  final String newName, folder; // the name and the folder that the row sends with its target
  final bool replace, allowShared;
  final String? uploadId; // the server's upload id, when the upload was created
  final String? locationNote; // the user's text about the place
  final String? matchText; // the server's sentence about the map choice (match.text)
  final String? matchGps; // good, spotty, none: the GPS of the recording, known when the job starts
  final String? serverMapName;
  final SharedCandidate? shared; // another user's map near the recording

  // The map is chosen by the server from the GPS (map_id "gps").
  bool get byGps => mapId == gpsMapId;

  // The server's job started: the map and the name cannot change any more (POST /uploads/{id}/info).
  bool get jobStarted =>
      const {RowState.done, RowState.jobFailed}.contains(state) ||
      const {'running', 'succeeded', 'failed'}.contains(jobState);

  // Change… of the map: until the job starts, and not for a row that ended.
  bool get canChangeMap => !jobStarted && !isFinal;

  bool get noGps => matchGps == 'none';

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

// The map_id of "Pick the map by GPS": the server picks the user's own map nearest to the recording's GPS.
const gpsMapId = 'gps';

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

// A row as one sentence for TalkBack: "VID_1.insv, 6.2 gigabytes. Uploading, 64 percent. Map: ..."
String rowLabel(QueueRow r, {required bool allowMetered, String? mapText}) =>
    '${r.name}, ${spokenSize(r.size)}. ${rowStatus(r, allowMetered: allowMetered)}.${mapText == null ? '' : ' $mapText'}';

// What the app's voice says for a change of a row, with the cue key (lib/speech_level.dart), or null for no speech.
// A wait for Wi-Fi, for the server or for a retry is normal and is not said. The sign-in line has its own path
// (ImportQueue.takeSignInNotice), so it is said one time for all rows. The end of the copy from the camera is said one
// time for all rows too (the "phase" event, lib/import_speech.dart): a row that goes to 'copied' or to
// 'copy_waiting' is not said here. The end of an upload and a ready map are said for all rows together
// (UploadSpeech), not here.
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

// The spoken lines for the end of uploads and for ready maps.
// - A round of uploads: the rows that are copied or uploaded (also when they wait), and the rows uploaded since the
//   round began. Paused, cancelled and failed rows leave the round. The round ends when all its rows are uploaded.
// - Uploads that end within [window] of the first of them give one line ("Uploaded 3 of 5."), with the count at the
//   end of the window.
// - "Map ready: <name>." is said one time for each map (the map's name, else its id): the other recordings of the
//   same map that become ready are not said. The maps said are forgotten when no row is copied, uploaded or built
//   any more, so the next import of the same map is said again.
class UploadSpeech {
  UploadSpeech(this.emit, {this.window = const Duration(seconds: 3)});

  final void Function(({String text, String key}) line) emit;
  final Duration window;
  final _round = <int>{};
  final _uploaded = <int>{};
  final _ready = <String>{};
  Timer? _batch;

  static const _pending = {
    RowState.selected, RowState.copying, RowState.copyWaiting, RowState.copied, RowState.uploading,
    RowState.uploadWaiting,
  };
  static const _afterUpload = {RowState.uploaded, RowState.processing, RowState.done, RowState.jobFailed};
  static const _building = {RowState.uploaded, RowState.processing};

  // The rows at the start (the app opens while recordings wait or upload).
  void track(Iterable<QueueRow> rows) => _round.addAll(rows.where((r) => _pending.contains(r.state)).map((r) => r.id));

  // [rows]: all rows of the queue after this change.
  void change(QueueRow? before, QueueRow after, Iterable<QueueRow> rows) {
    if (_pending.contains(after.state)) {
      _round.add(after.id);
      _uploaded.remove(after.id);
    } else if (!_afterUpload.contains(after.state)) {
      removed(after.id);
    } else if (before != null && before.state != after.state && !_afterUpload.contains(before.state)) {
      _round.add(after.id);
      _uploaded.add(after.id);
      _batch ??= Timer(window, _flush);
    }
    if (after.state == RowState.done && before != null && before.state != RowState.done) {
      if (_ready.add(after.jobText ?? after.mapId ?? '#${after.id}')) {
        emit((text: mapReadyLine(after.jobText), key: 'import'));
      }
    }
    if (!rows.any((r) => _pending.contains(r.state) || _building.contains(r.state))) _ready.clear();
  }

  void removed(int id) {
    _round.remove(id);
    _uploaded.remove(id);
    if (_batch == null && _round.every(_uploaded.contains)) _endRound();
  }

  void _flush() {
    _batch = null;
    if (_uploaded.isEmpty) return;
    emit((text: uploadedLine(_uploaded.length, _round.length), key: 'import'));
    if (_round.every(_uploaded.contains)) _endRound();
  }

  void _endRound() {
    _round.clear();
    _uploaded.clear();
  }

  void dispose() => _batch?.cancel();
}

// "Uploaded 2 of 5.": the uploads of the round that ended, of all recordings of the round. A file name took about
// 13 s to say, and the end of the copy from the camera waited behind such lines.
String uploadedLine(int uploaded, int total) => total <= 1
    ? 'Uploaded. Placeframe now builds the map.'
    : uploaded >= total
        ? 'Uploaded $uploaded of $total. Placeframe now builds the map.'
        : 'Uploaded $uploaded of $total.';

String mapReadyLine(String? name) => name == null ? 'Map ready.' : 'Map ready: $name.';

// The answer of setInfo: the fields that were stored, and the ones that the server did not take with its reason.
class InfoResult {
  const InfoResult({this.applied = const [], this.notApplied = const {}, this.sent = false});
  final List<String> applied;
  final Map<String, String> notApplied;
  final bool sent; // the server has it; false: the row keeps it for its upload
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
  ImportQueue({MethodChannel? channel, Stream<dynamic>? events, Duration uploadWindow = const Duration(seconds: 3)})
      : _channel = channel ?? const MethodChannel('placeframe/transfer'),
        _events = events ?? const EventChannel('placeframe/transfer/events').receiveBroadcastStream() {
    _uploads = UploadSpeech(_spoken.add, window: uploadWindow);
  }

  // The app's queue. Null on a platform or in a test without one.
  static ImportQueue? instance;

  final MethodChannel _channel;
  final Stream<dynamic> _events;
  final _rows = <int, QueueRow>{};
  final _changes = StreamController<QueueChange>.broadcast();
  final _signIn = StreamController<void>.broadcast();
  final _spoken = StreamController<({String text, String key})>.broadcast();
  late final UploadSpeech _uploads;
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
    _uploads.track(_rows.values);
    _changes.add(const QueueChange(0, null));
  }

  void _onEvent(dynamic e) {
    if (e is! Map) return;
    switch (e['type']) {
      case 'row':
        final r = QueueRow.fromMap(e['row'] as Map);
        final before = _rows[r.id];
        final say = spokenChange(before, r);
        _rows[r.id] = r;
        _changes.add(QueueChange(r.id, r));
        if (say != null) _spoken.add(say);
        _uploads.change(before, r, _rows.values);
      case 'removed':
        final id = (e['id'] as num).toInt();
        _rows.remove(id);
        _uploads.removed(id);
        _changes.add(QueueChange(id, null));
      case 'sign_in_needed':
        _signIn.add(null);
      case 'camera' || 'phase':
        _camera.add(e);
    }
  }

  // Adds recordings that are on the phone. The queue owns the files from now on: it deletes each file when the
  // server has it (unless [keepCopy]). [mapId] is an existing map or "gps" (the default: the server picks the map);
  // null makes a new map.
  Future<List<int>> enqueue(List<PickedFile> files,
      {required String server, required String user, String? mapId = gpsMapId, String folder = '', String newName = '', bool replace = false, bool keepCopy = false}) async {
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

  // Late information for a row (POST /uploads/{id}/info, #545): [fields] has map_id or new_map, new_name, folder,
  // replace, location_note. The row keeps it; when the upload has an id, the server gets it now.
  Future<InfoResult> setInfo(int id, Map<String, Object?> fields) async {
    final m = await _call(() => _channel.invokeMapMethod<String, dynamic>('info', {'id': id, 'fields': fields}));
    return InfoResult(
        applied: [for (final a in (m?['applied'] as List? ?? const [])) a as String],
        notApplied: {
          for (final e in ((m?['not_applied'] as Map?) ?? const {}).entries) e.key as String: e.value as String
        },
        sent: m?['sent'] == true);
  }

  // The recording goes to another user's map too, with allow_shared: only after the user agreed. True: the new
  // row waits for the camera, because the copy on the phone is deleted.
  Future<bool> addToShared(int id, String mapId) async {
    final m = await _call(() => _channel.invokeMapMethod<String, dynamic>('addToShared', {'id': id, 'map_id': mapId}));
    return m?['waits_for_camera'] == true;
  }

  // The rows that the window for recordings without GPS asked already, in this run of the app.
  final noGpsAsked = <int>{};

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
    _uploads.dispose();
    _changes.close();
    _signIn.close();
    _spoken.close();
    _camera.close();
  }
}
