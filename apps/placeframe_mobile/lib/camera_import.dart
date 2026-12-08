import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'consent.dart';
import 'import_queue.dart';
import 'import_speech.dart';
import 'map_picker.dart';
import 'sim.dart';

// Import from camera: connect to a camera, pick recordings, choose the map and the options, and start. The copy
// from the camera to the phone and the upload run native and in the background (kotlin/.../transfer: CameraSource,
// Copier, CopyService, then the upload queue of lib/import_queue.dart). This file has the list's rules, the
// channel calls and the screen.
//
// For blind and low-vision users: each control has a TalkBack label and is at least 88 dp high; each recording is
// one sentence; the app's voice says each step (texts: ImportText in lib/import_speech.dart) and, before an Android
// system dialog opens, what comes and which button to choose. A normal wait is not said.

// ---------------------------------------------------------------------------------------------------- the model

class CameraInfo {
  const CameraInfo(
      {required this.model, this.source = '', this.serial = '', this.battery, this.waiting = 0, this.copying = false});

  factory CameraInfo.fromMap(Map<dynamic, dynamic> m) => CameraInfo(
      model: m['model'] as String? ?? 'camera',
      source: m['source'] as String? ?? '',
      serial: m['serial'] as String? ?? '',
      battery: (m['battery_percent'] as num?)?.toInt(),
      waiting: (m['waiting'] as num?)?.toInt() ?? 0,
      copying: m['copying'] == true);

  final String model, source, serial;
  bool get cable => source == 'saf'; // a USB drive, a card or a folder: no battery state, no Wi-Fi
  final int? battery; // percent, null: not known
  final int waiting; // rows of this camera whose copy continues now
  final bool copying;
}

// What the user sees for one recording of the camera.
enum RecState { fresh, copying, waitsForCamera, onPhone, uploading, uploaded, mapReady, notSupported }

class CameraRecording {
  const CameraRecording({
    required this.path,
    required this.name,
    required this.size,
    required this.modifiedMs,
    this.durationS,
    this.supported = true,
    this.note,
    this.hasThumbnail = false,
    this.queueState,
    this.serverStatus,
    this.serverJobState,
    this.mapName,
  });

  factory CameraRecording.fromMap(Map<dynamic, dynamic> m) => CameraRecording(
      path: m['path'] as String,
      name: m['name'] as String,
      size: (m['size'] as num).toInt(),
      modifiedMs: (m['modified_ms'] as num?)?.toInt() ?? 0,
      durationS: (m['duration_s'] as num?)?.toDouble(),
      supported: m['supported'] != false,
      note: m['note'] as String?,
      hasThumbnail: m['has_thumbnail'] == true,
      queueState: m['queue_state'] as String?);

  final String path, name;
  final int size, modifiedMs;
  final double? durationS; // null: the camera did not say
  final bool supported;
  final String? note;
  final bool hasThumbnail;
  final String? queueState; // the state of this recording's row in the phone's queue, or null
  final String? serverStatus; // the server's check: new, paused, uploading, uploaded; null: not asked or no answer
  final String? serverJobState; // queued, running, succeeded, failed
  final String? mapName;

  CameraRecording withServer(Map<String, dynamic>? item) => CameraRecording(
      path: path, name: name, size: size, modifiedMs: modifiedMs, durationS: durationS, supported: supported, note: note,
      hasThumbnail: hasThumbnail, queueState: queueState,
      serverStatus: item?['status'] as String?,
      serverJobState: item?['job_state'] as String?,
      mapName: item?['map_name'] as String?);

  // The length of the recording in seconds: from the camera, else an estimate from the size (a 360 recording has
  // about 12 megabytes for each second).
  double get seconds => durationS ?? size / 12e6;
  bool get durationEstimated => durationS == null;

  RecState get state {
    if (!supported) return RecState.notSupported;
    switch (queueState) {
      case RowState.selected || RowState.copying:
        return RecState.copying;
      case RowState.copyWaiting:
        return RecState.waitsForCamera;
      case RowState.copied || RowState.uploadWaiting || RowState.paused:
        return RecState.onPhone;
      case RowState.uploading:
        return RecState.uploading;
      case RowState.uploaded || RowState.processing:
        return RecState.uploaded;
      case RowState.done:
        return RecState.mapReady;
    }
    if (serverStatus == 'uploaded') return serverJobState == 'succeeded' ? RecState.mapReady : RecState.uploaded;
    // A part on the server from before ('paused', 'uploading') continues with this import: for the user it is new.
    return RecState.fresh;
  }

  // The user can select it: it is not on the phone and not on the server.
  bool get selectable => state == RecState.fresh;

  // Selected when the list opens: new, and 30 seconds or longer. A shorter recording is most likely a mistake; the
  // user can select it.
  bool get selectedByDefault => selectable && seconds >= shortSeconds;

  static const shortSeconds = 30;
}

String recStateText(RecState s) => switch (s) {
      RecState.fresh => 'New',
      RecState.copying => 'Copying to this phone',
      RecState.waitsForCamera => 'Copy not complete',
      RecState.onPhone => 'On this phone',
      RecState.uploading => 'Uploading',
      RecState.uploaded => 'Uploaded',
      RecState.mapReady => 'Map ready',
      RecState.notSupported => 'Not supported yet',
    };

const _months = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October',
  'November', 'December'];

// "Today 14:05", "Yesterday 09:30", "3 December 14:05" (with the year when it is not this year).
String recordingTime(int ms, DateTime now) {
  if (ms <= 0) return 'Time not known';
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  final hm = '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  final days = DateTime(now.year, now.month, now.day).difference(DateTime(t.year, t.month, t.day)).inDays;
  if (days == 0) return 'Today $hm';
  if (days == 1) return 'Yesterday $hm';
  return '${t.day} ${_months[t.month - 1]}${t.year == now.year ? '' : ' ${t.year}'} $hm';
}

// "20 seconds", "1 minute", "12 minutes", "about 12 minutes" (an estimate).
String recordingLength(CameraRecording r) {
  final s = r.seconds;
  final text = s < 60
      ? '${s.round()} seconds'
      : s < 90
          ? '1 minute'
          : '${(s / 60).round()} minutes';
  return r.durationEstimated ? 'about $text' : text;
}

// A recording as one sentence for TalkBack: "Today 14:05, 12 minutes, 6.2 gigabytes, new, selected."
String recordingSentence(CameraRecording r, {required bool selected, required DateTime now, bool serverKnown = true}) {
  final state = r.state;
  final parts = [
    recordingTime(r.modifiedMs, now),
    recordingLength(r),
    spokenSize(r.size),
    recStateText(state).toLowerCase(),
    if (state == RecState.fresh && !serverKnown) 'server state not known',
    if (r.selectable) selected ? 'selected' : 'not selected',
  ];
  return '${parts.join(', ')}.';
}

// The line above the list: "3 selected, 14.8 GB. Free on this phone: 61 GB."
String selectionSummary(int count, int bytes, int freeBytes) =>
    '${count == 0 ? 'Nothing selected' : '$count selected, ${shownSize(bytes)}'}. Free on this phone: ${shownSize(freeBytes)}.';

// Newest first.
List<CameraRecording> sortRecordings(Iterable<CameraRecording> list) =>
    list.toList()..sort((a, b) => b.modifiedMs != a.modifiedMs ? b.modifiedMs.compareTo(a.modifiedMs) : b.name.compareTo(a.name));

// Where the recordings go.
enum TargetKind { gps, existing, newMap }

class ImportOptions {
  TargetKind target = TargetKind.newMap;
  String? mapId; // target existing
  String newMapName = '', folder = ''; // target newMap
  String updatedName = ''; // target existing: the name for the updated map (optional)
  bool makeActive = true; // target existing: the updated map becomes the active one
  bool allowMetered = false; // upload on Wi-Fi and mobile data
  bool keepCopies = false;
}

// A source of this build (Cameras.sources in CopyService.kt).
class CameraSourceInfo {
  const CameraSourceInfo(this.id, this.label, this.available, this.note, {this.ready = false, this.needsConsent = false});
  final String id, label;
  final bool available;
  final String? note;
  // The source has its camera now: for the cable source, the phone sees a drive.
  final bool ready;
  // The Insta360 SDK: the user did not agree yet (Insta360SdkConsent in lib/consent.dart asks before the connect).
  final bool needsConsent;

  CameraSourceInfo consented() => CameraSourceInfo(id, label, available, note, ready: ready);
}

class CameraListing {
  const CameraListing(this.recordings, this.freeBytes);
  final List<CameraRecording> recordings;
  final int freeBytes;
}

class EnqueueResult {
  const EnqueueResult(this.ids, this.skipped, this.missingBytes);
  final List<int> ids;
  final List<String> skipped; // recordings that do not fit on the phone
  final int missingBytes;
}

// The camera methods of the transfer channel (TransferPlugin.kt).
class CameraImport {
  CameraImport(this.queue);
  final ImportQueue queue;

  Stream<Map<dynamic, dynamic>> get events => queue.cameraEvents;

  Future<T> _call<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on PlatformException catch (e) {
      throw QueueException(e.code, e.message ?? 'The camera import has a problem.');
    }
  }

  Future<List<CameraSourceInfo>> sources() async {
    final list = await _call(() => queue.raw('sources')) as List? ?? const [];
    return [
      for (final m in list.cast<Map<dynamic, dynamic>>())
        CameraSourceInfo(m['id'] as String, m['label'] as String, m['available'] == true, m['note'] as String?,
            ready: m['ready'] == true, needsConsent: m['needs_consent'] == true)
    ];
  }

  // The consent to the Insta360 SDK (Insta360Consent.kt): true or false; null when the build has no SDK.
  Future<bool?> sdkConsent() async {
    final m = await _call(() => queue.raw('insta360Consent')) as Map?;
    return m == null || m['in_build'] != true ? null : m['given'] == true;
  }

  // [given] true: Agree in the dialog. False: withdrawn in Settings.
  Future<void> setSdkConsent(bool given) => _call(() => queue.raw('insta360Consent', {'given': given}));

  Future<CameraInfo> connect(String source, {Map<String, dynamic> options = const {}}) async =>
      CameraInfo.fromMap(await _call(() => queue.raw('connect', {'source': source, 'options': options})) as Map);

  // The app said the line for the Android dialog that comes next.
  Future<void> dialogSaid() => _call(() => queue.raw('dialogSaid'));

  Future<CameraListing> list({required String server, required String user}) async {
    final m = await _call(() => queue.raw('list', {'server': server, 'user': user})) as Map;
    return CameraListing(
        sortRecordings([for (final r in (m['recordings'] as List? ?? const [])) CameraRecording.fromMap(r as Map)]),
        (m['free_bytes'] as num?)?.toInt() ?? 0);
  }

  Future<Uint8List?> thumbnail(String path) async => await _call(() => queue.raw('thumbnail', {'path': path})) as Uint8List?;

  // The server's answer for each recording (by name and size), or null when the server did not answer.
  Future<Map<String, Map<String, dynamic>>?> serverCheck(String server, List<CameraRecording> list) async {
    if (list.isEmpty) return {};
    try {
      final body = await queue.raw('serverCheck', {
        'server': server,
        'files': [for (final r in list) {'name': r.name, 'size': r.size}]
      }) as String;
      return {
        for (final item in (jsonDecode(body) as List).cast<Map<String, dynamic>>()) '${item['name']}|${item['size']}': item
      };
    } catch (_) {
      return null;
    }
  }

  Future<EnqueueResult> enqueue(List<CameraRecording> list, ImportOptions o, {required String server, required String user}) async {
    final existing = o.target == TargetKind.existing;
    final m = await _call(() => queue.raw('enqueueCamera', {
          'paths': [for (final r in list) r.path],
          'target': {'map_id': existing ? o.mapId : null, 'new_map': !existing, 'folder': existing ? '' : o.folder.trim()},
          'new_name': (existing ? o.updatedName : o.newMapName).trim(),
          'replace': existing && o.makeActive,
          'keep_copy': o.keepCopies,
          'server': server,
          'user': user,
        })) as Map;
    return EnqueueResult([for (final i in m['ids'] as List) (i as num).toInt()],
        [for (final n in (m['skipped'] as List? ?? const [])) n as String], (m['missing_bytes'] as num?)?.toInt() ?? 0);
  }

  Future<void> disconnect() async {
    try {
      await queue.raw('disconnect');
    } catch (_) {}
  }
}

// --------------------------------------------------------------------------------------------------- the screen

// What the screen needs from the app; tests give fakes.
class ImportEnv {
  ImportEnv({
    required this.camera,
    required this.say,
    required this.sayAndWait,
    required this.server,
    required this.user,
    required this.maps,
    this.mapInUse,
    this.notificationsNeeded,
    this.askNotifications,
    this.openStatus,
    this.sourceOptions = const {},
    this.testCamera = false,
    this.gpsTarget = false,
    this.confirmUpload,
    this.contributeDefault,
    this.confirmSdk,
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;

  final CameraImport camera;
  final void Function(String text, String key) say; // the app's speech queue; key: a cue key of speech_level.dart
  final Future<void> Function(String text, String key) sayAndWait; // ends when the text was said
  final String Function() server; // the map updater URL
  final String Function() user;
  final Future<List<MapInfo>> Function() maps;
  final String? Function()? mapInUse; // the map that localization uses now
  final Future<bool> Function()? notificationsNeeded; // true: Android will show its permission dialog
  final Future<void> Function()? askNotifications;
  final void Function(BuildContext context)? openStatus; // opens Import status
  final Map<String, Map<String, dynamic>> sourceOptions; // options for connect, by source id
  final bool testCamera; // use the fake camera of the tests (debug builds list it as the source "fake")
  final bool gpsTarget; // the server can pick the map by the recording's GPS
  // The daily upload consent (lib/consent.dart, ConsentGate.upload): false = do not start. [wifiOnly]: the upload
  // waits for Wi-Fi.
  final Future<bool> Function(BuildContext context, {required bool wifiOnly})? confirmUpload;
  // The contribute switch of the uploads (the account's default, GET {map-updater}/quota): true, false, or null when
  // not known. The list step shows it, also when the upload consent is not asked (Always accept).
  final Future<bool?> Function()? contributeDefault;
  // The one-time consent to the Insta360 SDK before its first start (Insta360SdkConsent.ask in lib/consent.dart, the
  // default). True: Agree.
  final Future<bool> Function(BuildContext context)? confirmSdk;
  final DateTime Function() now;
}

enum _Step { connecting, failed, list, copying, ended }

class ImportScreen extends StatefulWidget {
  const ImportScreen({super.key, required this.env});
  final ImportEnv env;

  @override
  State<ImportScreen> createState() => _ImportScreenState();
}

class _ImportScreenState extends State<ImportScreen> {
  final _options = ImportOptions();
  final _newName = TextEditingController(), _folder = TextEditingController(), _updatedName = TextEditingController();
  final _selected = <String>{}; // paths
  final _thumbs = <String, Uint8List>{};
  StreamSubscription<Map<dynamic, dynamic>>? _events;
  StreamSubscription<QueueChange>? _rows;
  Timer? _poll;
  _Step _step = _Step.connecting;
  String _status = ImportText.searching;
  String? _error;
  List<CameraSourceInfo> _sources = const [];
  CameraInfo? _info;
  List<CameraRecording> _recs = const [];
  List<MapInfo> _maps = const [];
  int _free = 0;
  bool _serverKnown = true;
  bool _busy = false;
  List<int> _batch = const []; // the row ids of the copy that this screen started or continues
  bool _open = true;
  bool? _contribute; // the contribute switch of the uploads; null: not known
  bool _contributeKnown = false;

  ImportEnv get _env => widget.env;
  CameraImport get _cam => _env.camera;
  ImportQueue get _q => _cam.queue;

  @override
  void initState() {
    super.initState();
    _options.allowMetered = _q.allowMetered;
    final inUse = _env.mapInUse?.call();
    if (_env.gpsTarget) {
      _options.target = TargetKind.gps;
    } else if (inUse != null) {
      _options
        ..target = TargetKind.existing
        ..mapId = inUse;
    }
    _events = _cam.events.listen(_onEvent);
    _rows = _q.changes.listen((_) {
      if (mounted && _step == _Step.copying) setState(() {});
    });
    // The states from the server, every 30 s while the screen is open.
    _poll = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_step == _Step.list && !_busy) _loadList(quiet: true);
    });
    _start();
  }

  @override
  void dispose() {
    _open = false;
    _events?.cancel();
    _rows?.cancel();
    _poll?.cancel();
    _newName.dispose();
    _folder.dispose();
    _updatedName.dispose();
    // A running copy keeps the camera (the native side refuses the disconnect then).
    _cam.disconnect();
    super.dispose();
  }

  void _say(String text, [String key = 'import']) => _env.say(text, key);

  void _set(VoidCallback f) {
    if (mounted) setState(f);
  }

  void _event(String name, [Map<String, dynamic> more = const {}]) => Sim.event({'ev': 'import', 'step': name, ...more});

  Future<void> _start() async {
    try {
      _sources = [for (final s in await _cam.sources()) if (s.id != 'fake' || _env.testCamera) s];
      unawaited(_env.maps().then((m) => _set(() => _maps = m)).catchError((Object _) {}));
      if (_env.contributeDefault != null) {
        unawaited(_env.contributeDefault!().then((v) => _set(() {
              _contribute = v;
              _contributeKnown = true;
            })).catchError((Object _) => _set(() => _contributeKnown = true)));
      }
      // The notification permission: the progress of the copy and of the upload are notifications.
      if (await _env.notificationsNeeded?.call() ?? false) {
        await _env.sayAndWait(ImportText.dialog('notifications'), 'import');
        await _env.askNotifications?.call();
      }
    } catch (_) {}
    final first = _preferred;
    if (first == null) {
      return _fail('No camera source is in this build. A later version connects to the camera over Wi-Fi or by cable.');
    }
    await _connect(first, auto: true);
  }

  // The source that the screen tries by itself: the test camera in a test, else a source that has its camera now
  // (a drive on the cable), else the first one of this build (the Wi-Fi search when the build has it).
  CameraSourceInfo? get _preferred {
    final available = _sources.where((s) => s.available);
    return available.where((s) => s.id == 'fake').firstOrNull ??
        available.where((s) => s.ready).firstOrNull ??
        available.firstOrNull;
  }

  // [auto]: the screen opened; the user did not choose the source. The cable source then opens no folder picker
  // when the phone sees no drive.
  Future<void> _connect(CameraSourceInfo source, {bool auto = false}) async {
    if (!_open) return;
    if (source.needsConsent) {
      // Licence clause 16 of the Insta360 SDK: the user agrees before the SDK starts the first time.
      _event('sdk_consent');
      final agreed = await (_env.confirmSdk?.call(context) ??
          Insta360SdkConsent.ask(context, say: (text) => _say(text))).catchError((Object _) => false);
      if (!_open) return;
      if (!agreed) {
        _event('sdk_consent_no');
        return _fail(ImportText.sdkNotNow);
      }
      try {
        await _cam.setSdkConsent(true);
      } on QueueException catch (e) {
        return _fail(ImportText.problem(e.message));
      }
      _event('sdk_consent_yes');
      source = source.consented();
      _sources = [for (final s in _sources) s.id == source.id ? source : s];
    }
    final cable = source.id == 'saf';
    final searching = cable ? ImportText.cableSearching : ImportText.searching;
    _set(() {
      _step = _Step.connecting;
      _status = searching;
      _error = null;
    });
    _say(searching);
    _event('searching', {'source': source.id});
    try {
      final info = await _cam.connect(source.id, options: {...?_env.sourceOptions[source.id], if (cable) 'auto': auto});
      _info = info;
      if (info.copying || info.waiting > 0) {
        // A copy of this camera was not complete: it continues by itself.
        _batch = [for (final r in _q.rows) if (r.isCopyPhase) r.id];
        _say(ImportText.continues(info.waiting));
        _event('continues', {'count': info.waiting});
        return _set(() {
          _step = _Step.copying;
          _status = ImportText.continues(info.waiting);
        });
      }
      await _loadList();
    } on QueueException catch (e) {
      _fail(switch ((cable, e.code)) {
        (true, 'camera_not_found') => ImportText.cableNoDrive,
        (true, 'camera_gone') => ImportText.cableGone,
        (true, 'camera_permission') =>
          e.message.startsWith('No folder') ? ImportText.cableNoFolder : ImportText.cablePermission,
        (true, 'camera_refused') => ImportText.cableNoRecordings,
        (_, 'camera_not_found') => ImportText.notFound,
        (_, 'camera_gone') => ImportText.cameraGone,
        (_, 'sdk_consent') => ImportText.sdkNotNow,
        _ => ImportText.problem(e.message),
      });
    }
  }

  String get _goneText => (_info?.cable ?? false) ? ImportText.cableGone : ImportText.cameraGone;

  void _fail(String text) {
    _say(text);
    _event('failed', {'text': text});
    _set(() {
      _step = _Step.failed;
      _status = text;
      _error = text;
    });
  }

  Future<void> _loadList({bool quiet = false}) async {
    try {
      final listing = await _cam.list(server: _env.server(), user: _env.user());
      final check = await _cam.serverCheck(_env.server(), listing.recordings);
      final recs = [for (final r in listing.recordings) r.withServer(check?['${r.name}|${r.size}'])];
      if (!_open) return;
      final info = _info!;
      if (!quiet) {
        _selected
          ..clear()
          ..addAll([for (final r in recs) if (r.selectedByDefault) r.path]);
      } else {
        _selected.removeWhere((p) => !recs.any((r) => r.path == p && r.selectable));
      }
      _set(() {
        _recs = recs;
        _free = listing.freeBytes;
        _serverKnown = check != null;
        _step = _Step.list;
        _status = 'Connected to the ${info.model}.';
      });
      if (quiet) return;
      final fresh = recs.where((r) => r.state == RecState.fresh).length;
      final text = ImportText.connected(info.model, info.battery, recs.length, fresh, _selected.length, _selectedBytes);
      final battery = info.battery;
      _say([
        text,
        if (check == null) ImportText.serverUnknown,
        if (battery != null && battery < 15) ImportText.lowBattery(battery),
      ].join(' '));
      _event('connected', {'model': info.model, 'recordings': recs.length, 'new': fresh, 'selected': _selected.length});
      unawaited(_loadThumbs(recs));
    } on QueueException catch (e) {
      if (!quiet) {
        _fail(switch (e.code) {
          'camera_gone' => _goneText,
          'camera_permission' when (_info?.cable ?? false) => ImportText.cablePermission,
          _ => ImportText.problem(e.message),
        });
      }
    }
  }

  // One picture at a time: the camera answers one request at a time.
  Future<void> _loadThumbs(List<CameraRecording> recs) async {
    for (final r in recs.where((r) => r.hasThumbnail && !_thumbs.containsKey(r.path))) {
      if (!_open || _step != _Step.list) return;
      try {
        final b = await _cam.thumbnail(r.path);
        if (b != null && b.length > 100) _set(() => _thumbs[r.path] = b);
      } catch (_) {
        return;
      }
    }
  }

  void _onEvent(Map<dynamic, dynamic> e) {
    if (e['type'] == 'camera') {
      switch (e['state']) {
        case 'found':
          final text = ImportText.found(e['detail'] as String? ?? 'camera');
          _say(text);
          _set(() => _status = text);
        case 'dialog':
          // The line is said in full before the native side opens the Android dialog.
          final text = ImportText.dialog(e['detail'] as String? ?? '');
          _set(() => _status = text);
          _event('dialog', {'kind': e['detail']});
          _env.sayAndWait(text, 'import').whenComplete(() {
            _event('dialog_said', {'kind': e['detail']});
            return _cam.dialogSaid();
          });
        case 'drive_gone' || 'drive_back':
          // The drive went away in the middle of a copy; the native side waits for it.
          final text = e['state'] == 'drive_gone' ? ImportText.driveGone : ImportText.driveBack;
          _say(text);
          _event(e['state'] as String);
          if (_step == _Step.copying) _set(() => _status = text);
      }
    } else if (e['type'] == 'phase' && e['phase'] == 'copy_done' && _step == _Step.copying) {
      // The app's voice says the end (ImportSpeech); the screen shows the same text.
      final text = ImportText.copyEnd(
          reason: e['reason'] as String? ?? 'done',
          copied: (e['copied'] as num?)?.toInt() ?? 0,
          total: (e['total'] as num?)?.toInt() ?? 0,
          failed: (e['failed'] as num?)?.toInt() ?? 0,
          cable: e['cable'] == true,
          allowMetered: _q.allowMetered);
      _event('copy_end', {'reason': e['reason'], 'copied': e['copied'], 'total': e['total']});
      _set(() {
        _step = _Step.ended;
        _status = text;
      });
    }
  }

  List<CameraRecording> get _chosen => [for (final r in _recs) if (_selected.contains(r.path) && r.selectable) r];
  int get _selectedBytes => _chosen.fold(0, (s, r) => s + r.size);

  void _toggle(CameraRecording r) {
    if (!r.selectable) return _say('${recStateText(r.state)}. ${r.note ?? 'This recording cannot be selected.'}', 'import:confirm');
    _set(() => _selected.contains(r.path) ? _selected.remove(r.path) : _selected.add(r.path));
    _say('${_selected.contains(r.path) ? 'Selected' : 'Not selected'}. ${_selected.length} selected, ${spokenSize(_selectedBytes)}.',
        'import:confirm');
  }

  Future<void> _startImport() async {
    final chosen = _chosen;
    if (chosen.isEmpty) return _refuse(ImportText.nothingSelected);
    if (_options.target == TargetKind.existing && _options.mapId == null) return _refuse(ImportText.chooseMap);
    if (_env.user().isEmpty) return _refuse(ImportText.signIn);
    final confirm = _env.confirmUpload;
    if (confirm != null && !await confirm(context, wifiOnly: !_options.allowMetered)) {
      _event('refused', {'text': 'upload consent cancelled'});
      return;
    }
    if (!mounted) return;
    _options
      ..newMapName = _newName.text
      ..folder = _folder.text
      ..updatedName = _updatedName.text;
    _set(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_options.allowMetered != _q.allowMetered) await _q.setAllowMetered(_options.allowMetered);
      final r = await _cam.enqueue(chosen, _options, server: _env.server(), user: _env.user());
      _batch = r.ids;
      // The oldest recordings are copied first; when the phone has no space for all, the newest ones are left out.
      final oldestFirst = [...chosen]..sort((a, b) => a.modifiedMs.compareTo(b.modifiedMs));
      final bytes = oldestFirst.take(r.ids.length).fold(0, (s, c) => s + c.size);
      final text = [
        if (r.skipped.isNotEmpty) ImportText.notAllFit(r.ids.length, r.missingBytes),
        ImportText.started(r.ids.length, bytes, cable: _info?.cable ?? false),
      ].join(' ');
      _say(text);
      _event('started', {'count': r.ids.length, 'skipped': r.skipped.length});
      _set(() {
        _step = _Step.copying;
        _status = text;
      });
    } on QueueException catch (e) {
      _refuse(e.code == 'no_space' || e.code == 'nothing' || e.code == 'no_account' ? e.message : ImportText.problem(e.message));
    } finally {
      _set(() => _busy = false);
    }
  }

  void _refuse(String text) {
    _say(text);
    _event('refused', {'text': text});
    _set(() => _error = text);
  }

  // "Copying 2 of 3, 64 percent."
  (String, double) get _progress {
    final rows = [for (final r in _q.rows) if (_batch.contains(r.id)) r];
    if (rows.isEmpty) return ('Copying.', 0);
    final total = rows.fold(0, (s, r) => s + r.size), done = rows.fold(0, (s, r) => s + (r.isCopyPhase || r.pausedInCopy ? r.copiedBytes : r.size));
    final at = rows.indexWhere((r) => r.state == RowState.copying);
    final frac = total <= 0 ? 0.0 : done / total;
    return (at < 0 ? 'Copying.' : 'Copying ${at + 1} of ${rows.length}, ${rows[at].copyPercent} percent.', frac);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
        appBar: AppBar(title: const Text('Import from camera')),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          // The step of now. TalkBack reads a change by itself (live region); the app's voice says it too.
          Semantics(liveRegion: true, child: Text(_status, style: theme.textTheme.titleMedium)),
          if (_error != null && _error != _status)
            Semantics(
                liveRegion: true,
                child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_error!, style: TextStyle(color: theme.colorScheme.error)))),
          const SizedBox(height: 12),
          if (_step == _Step.connecting) const LinearProgressIndicator(),
          if (_step == _Step.failed || _step == _Step.connecting) ..._sourceButtons(),
          if (_step == _Step.list) ..._listStep(theme),
          if (_step == _Step.copying) ..._copyStep(),
          if (_step == _Step.ended) ...[
            _statusButton(filled: true),
            const SizedBox(height: 8),
            _button('Done', 'Closes Import from camera', () => Navigator.of(context).maybePop()),
          ],
        ]),
        // The primary button of the list step stays at the bottom of the screen (as Stop localizing on the Localize
        // tab): the list of recordings and options is longer than the screen, and the user must not have to search
        // for the button below it. TalkBack finds it by touch at the bottom edge, and it is last in the swipe order.
        bottomNavigationBar: _step != _Step.list
            ? null
            : SafeArea(child: Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 8), child: _startButton())));
  }

  Widget _startButton() {
    final count = _chosen.length;
    return _button('Start import', 'Copies the selected recordings to the phone, then uploads them', _busy ? null : _startImport,
        filled: true,
        icon: Icons.download,
        semantics: count == 0 ? 'Start import, nothing selected' : 'Start import, ${ImportText.recordings(count)}, ${spokenSize(_selectedBytes)}');
  }

  Widget _button(String label, String hint, VoidCallback? onPressed, {bool filled = false, IconData? icon, String? semantics}) =>
      Semantics(
          label: semantics ?? label,
          hint: hint,
          button: true,
          enabled: onPressed != null,
          excludeSemantics: true,
          onTap: onPressed,
          child: filled
              ? FilledButton.icon(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(88)),
                  icon: Icon(icon ?? Icons.arrow_forward),
                  label: Text(label),
                  onPressed: onPressed)
              : OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(88)),
                  icon: Icon(icon ?? Icons.arrow_forward),
                  label: Text(label),
                  onPressed: onPressed));

  Widget _statusButton({bool filled = false}) => _button('Import status', 'Opens the list of recordings with the state of each one',
      _env.openStatus == null ? null : () => _env.openStatus!(context), filled: filled, icon: Icons.list_alt);

  List<Widget> _sourceButtons() => [
        const SizedBox(height: 8),
        if (_step == _Step.failed)
          _button('Search again', 'Looks for the camera again', () {
            final s = _preferred;
            if (s != null) _connect(s);
          }, filled: true, icon: Icons.refresh),
        for (final s in _sources.where((s) => s.id == 'saf')) ...[
          const SizedBox(height: 8),
          _button(
              s.label,
              s.available ? 'Reads the recordings from a cable or a card' : 'Not in this build',
              () => s.available ? _connect(s) : _say(ImportText.notInBuild(s.label)),
              icon: Icons.usb),
        ],
      ];

  List<Widget> _listStep(ThemeData theme) {
    final now = _env.now();
    final count = _chosen.length, bytes = _selectedBytes;
    final existing = _options.target == TargetKind.existing;
    return [
      Semantics(liveRegion: true, child: Text(selectionSummary(count, bytes, _free))),
      if (!_serverKnown)
        Padding(padding: const EdgeInsets.only(top: 4), child: Text('Server state not known.', style: theme.textTheme.bodySmall)),
      const SizedBox(height: 8),
      if (_recs.isEmpty) const Text('No recordings on the camera.'),
      for (final r in _recs) _recordingRow(r, now, theme),
      const SizedBox(height: 16),
      Semantics(header: true, child: Text('Where the recordings go', style: theme.textTheme.titleMedium)),
      _choice('Pick the map by GPS', _env.gpsTarget ? 'The server picks the map that is nearest to the recording' : 'Not available yet',
          _options.target == TargetKind.gps, _env.gpsTarget ? () => _set(() => _options.target = TargetKind.gps) : null),
      _choice('Choose a map myself', 'Adds the recordings to a map that you choose', existing,
          () => _set(() => _options.target = TargetKind.existing)),
      _choice('Create a new map', 'Makes a new map from the recordings', _options.target == TargetKind.newMap,
          () => _set(() => _options.target = TargetKind.newMap)),
      if (existing) ...[
        const SizedBox(height: 8),
        MapPicker(
            maps: _maps,
            selected: {if (_options.mapId != null) _options.mapId!},
            // One target map: the latest one ticked.
            onChanged: (ids) => _set(() {
                  final added = ids.difference({if (_options.mapId != null) _options.mapId!});
                  _options.mapId = added.isNotEmpty ? added.first : ids.firstOrNull;
                })),
        if (_options.mapId != null && _options.mapId == _env.mapInUse?.call())
          Padding(padding: const EdgeInsets.only(top: 4), child: Text('This is the map in use.', style: theme.textTheme.bodySmall)),
        const SizedBox(height: 8),
        _field(_updatedName, 'Name for the updated map (optional)'),
        _switch('Make the updated map the active one', 'The old map is kept, but it is not active.', _options.makeActive,
            (v) => _options.makeActive = v),
      ],
      if (_options.target == TargetKind.newMap) ...[
        const SizedBox(height: 8),
        _field(_newName, 'Name for the new map (optional)'),
        const SizedBox(height: 8),
        _field(_folder, 'Folder for the new map (optional)'),
      ],
      if (_env.contributeDefault != null) ...[
        const SizedBox(height: 16),
        Semantics(
            key: const Key('contribute-state'),
            container: true,
            child: Text(_contributeKnown ? ConsentText.contribute(_contribute) : 'Contribute switch: checking.',
                style: theme.textTheme.titleMedium)),
      ],
      const SizedBox(height: 16),
      Semantics(header: true, child: Text('Upload on', style: theme.textTheme.titleMedium)),
      _choice('Wi-Fi only', 'The upload waits for Wi-Fi', !_options.allowMetered, () => _set(() => _options.allowMetered = false)),
      _choice('Wi-Fi and mobile data', 'A recording is 2 to 10 gigabytes', _options.allowMetered,
          () => _set(() => _options.allowMetered = true)),
      _switch('Keep the copies on this phone after the upload', 'Off: each copy is deleted when the server has the recording.',
          _options.keepCopies, (v) => _options.keepCopies = v),
      const SizedBox(height: 16),
      _statusButton(), // Start import: at the bottom of the screen (build)
    ];
  }

  Widget _recordingRow(CameraRecording r, DateTime now, ThemeData theme) {
    final selected = _selected.contains(r.path) && r.selectable;
    final thumb = _thumbs[r.path];
    return Semantics(
        key: ValueKey('rec-${r.name}'),
        container: true,
        label: recordingSentence(r, selected: selected, now: now, serverKnown: _serverKnown),
        hint: r.selectable ? (selected ? 'Double tap to take it out of the import' : 'Double tap to select it') : (r.note ?? ''),
        checked: r.selectable ? selected : null,
        enabled: r.selectable,
        excludeSemantics: true,
        onTap: () => _toggle(r),
        child: Card(
            child: InkWell(
                onTap: () => _toggle(r),
                child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 88),
                    child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        child: Row(children: [
                          Icon(
                              !r.selectable
                                  ? Icons.remove_circle_outline
                                  : selected
                                      ? Icons.check_box
                                      : Icons.check_box_outline_blank,
                              size: 32),
                          const SizedBox(width: 12),
                          if (thumb != null) ...[
                            ClipRRect(
                                borderRadius: BorderRadius.circular(4),
                                child: Image.memory(thumb, width: 64, height: 48, fit: BoxFit.cover, gaplessPlayback: true,
                                    errorBuilder: (_, _, _) => const SizedBox(width: 64, height: 48))),
                            const SizedBox(width: 12),
                          ],
                          Expanded(
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                            Text(recordingTime(r.modifiedMs, now), style: theme.textTheme.titleMedium),
                            Text('${recordingLength(r)} · ${shownSize(r.size)} · ${recStateText(r.state)}'),
                            if (r.note != null) Text(r.note!, style: theme.textTheme.bodySmall),
                          ])),
                        ]))))));
  }

  // One choice of a group (a radio button), at least 88 dp high.
  Widget _choice(String label, String hint, bool on, VoidCallback? onTap) => Semantics(
      label: label,
      hint: hint,
      inMutuallyExclusiveGroup: true,
      checked: on,
      enabled: onTap != null,
      excludeSemantics: true,
      onTap: onTap,
      child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 88),
              child: Opacity(
                  opacity: onTap == null ? 0.5 : 1,
                  child: Row(children: [
                    Icon(on ? Icons.radio_button_checked : Icons.radio_button_unchecked, size: 32),
                    const SizedBox(width: 12),
                    Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                      Text(label, style: Theme.of(context).textTheme.bodyLarge),
                      Text(hint, style: Theme.of(context).textTheme.bodySmall),
                    ])),
                  ])))));

  Widget _switch(String title, String subtitle, bool value, void Function(bool) set) => ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 88),
      child: SwitchListTile(
          contentPadding: EdgeInsets.zero, value: value, onChanged: (v) => _set(() => set(v)), title: Text(title), subtitle: Text(subtitle)));

  Widget _field(TextEditingController c, String label) => ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 88),
      child: Align(
          alignment: Alignment.centerLeft,
          child: TextField(controller: c, decoration: InputDecoration(labelText: label, border: const OutlineInputBorder()))));

  List<Widget> _copyStep() {
    final (text, frac) = _progress;
    return [
      Text(text),
      const SizedBox(height: 8),
      LinearProgressIndicator(value: frac),
      const SizedBox(height: 8),
      const Text('You can leave this screen. The copy continues, and a notification shows the progress.'),
      const SizedBox(height: 16),
      _statusButton(filled: true),
    ];
  }
}
