import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:geolocator/geolocator.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';

import 'api.dart';
import 'ar_frames.dart';
import 'config.dart';
import 'floorplan.dart';
import 'geo.dart';
import 'guidance.dart';
import 'issue_report.dart';
import 'navigate.dart';
import 'poi.dart';
import 'poi_view.dart';
import 'server_wait.dart';
import 'sim.dart';
import 'test_guide.dart';
import 'top_down.dart';
import 'voice.dart';

// Localization as app-level state (task #304): the AR session, the tracked localization, the top-down view and
// the spoken directions live here, above the tabs, so they keep running while the user opens Settings, a work
// item, the points list, a dialog or another tab. It starts by itself after sign-in, once the maps near the phone
// are known; "Stop localizing" at the bottom of the Localize tab is the only way to stop it, and "Start localizing"
// the way back. After the app was in the background, the native AR session starts again by itself (a new odometry
// origin, handled in _onPose), and a start that failed for want of the camera permission is tried again.
class LocalizationSession extends ChangeNotifier with WidgetsBindingObserver {
  // How often a localized phone is queried while its localizations agree (the adaptive rate; shown in Settings).
  static const trackingIntervalSeconds = 30.0;

  // [voice] and [clock] (seconds, only forward) are for the unit tests.
  LocalizationSession({required this.config, required this.api, this.voice, this.clock}) {
    // The work item guide (#236) speaks in its own voice and never over the app (user, device test where-am-i 11-29:
    // the instructions interrupted the app): it waits until the app is silent, and the app's speech cuts it.
    TestGuide.instance.say = nav.speaker.sayGuide;
    TestGuide.instance.sayQueued = (text) => nav.speaker.sayGuide(text, key: 'guide:auto');
    TestGuide.instance.sayConfirm = (text) => nav.speaker.sayGuide(text, key: 'guide:confirm');
    IssueReporter.speak = (text) => nav.speaker.say(Cue(nav.speaker.now, CueKind.info, text, priority: 3));
    // The guide asks for a work item's result by voice: the question first (the dialog takes the audio), then the
    // speech dialog.
    TestGuide.instance.ask = (question) async {
      nav.speaker.stop();
      await nav.speaker.sayAndWait(Cue(nav.speaker.now, CueKind.info, question, priority: 3, key: TestGuide.cueKey));
      return nav.voice.listen(prompt: question == 'What went wrong?' ? question : 'Passed or failed?');
    };
    // Localization runs from the app's start, so a work item step "localizing" or "the phone knows where you are"
    // may be done before the step is said: the guide then goes on by itself.
    TestGuide.instance.isDone = (want) => switch (want) {
          'localizing' => running,
          'certain:true' => nav.engine?.certain ?? false,
          _ => false,
        };
    final saved = config.floorPlanLayers;
    if (saved != null) view.layers = FloorPlanLayer.values.where((l) => saved.contains(l.name)).toSet();
    if (Sim.enabled) {
      // Emulator tests (lib/sim.dart): the simulated AR session follows the route that the directions use.
      Sim.plan = () => nav.plan;
      Sim.route = () => nav.session?.engine.route;
      Sim.say = (c) =>
          nav.speaker.say(Cue(nav.speaker.now, c.kind, c.text, priority: c.priority, key: c.key, haptic: c.haptic));
    }
    // A room renamed in the list of places (task #344): the top-down view shows the new name.
    nav.onRoomRenamed = (mapId, roomId, name) {
      final plan = _floorPlans[mapId];
      if (plan == null || !PlanRoom.rename(plan, roomId, name)) return;
      viewRevision++;
      notifyListeners();
    };
    WidgetsBinding.instance.addObserver(this);
  }

  final Config config;
  final PlaceframeApi api;
  final Voice? voice;
  final double Function()? clock;

  List<MapInfo> maps = [];
  final Set<String> selected = {};
  bool nearby = Config.defaultMap.isEmpty, loadingMaps = false, running = false;
  Position? fix;
  String? status;
  // The last frame the localizer agreed on (AR clock), and the odometry walked since then: the status line shows how
  // old the fix is instead of a bare percentage (user feedback 11-29: with a query every 30 s, the age matters).
  double? lastFixT;
  double walkedSinceFix = 0;
  double fixConfidence = 0;

  // Task #319 (user issue 20261129-194809-739075): the tracker stays sure which alignment is right (98-99%) also
  // when no frame agrees with the map for a long time, for example in an area that the map does not cover (44 s and
  // 29 m on 11-29). Then the position comes from odometry only, and the status says so, with no '% sure': the last
  // map fix is more than LocalizationRule.odometryOnlyMetres of walking ago, or older than odometryOnlySeconds and the last frame
  // sent did not agree. (While the frames agree, a still phone in the adaptive rate is queried only every 30 s: that
  // stays "Localized".) [mapConfidence]: the map-based confidence, the mean localizer confidence of the last
  // _recentQueries frames sent (0 for a frame that did not agree).
  static const _recentQueries = 8; // the odometry-only thresholds: LocalizationRule (lib/guidance.dart)
  final List<double> _recent = [];
  int _missesInRow = 0;
  double get mapConfidence => _recent.isEmpty ? 0 : _recent.reduce((a, b) => a + b) / _recent.length;
  bool get odometryOnly {
    final now = lastPose?.timestamp, t = lastFixT;
    if (confidentAlignment == null) return false;
    return LocalizationRule.odometryOnly(
        fixAge: t == null || now == null ? null : now - t, walkedSinceFix: walkedSinceFix, lastFrameMissed: _missesInRow > 0);
  }

  // The status line's "Localized", for the spoken directions too (#319: one rule, so the screen and the voice agree).
  bool get localized => confidentAlignment != null && !odometryOnly;

  // 'Localized · map 87% · fix 12 s ago · 3.2 m walked', or 'Odometry only · last map fix 44 s ago, 29 m' (#319);
  // else the status.
  String? get statusLine {
    final t = lastFixT, now = lastPose?.timestamp;
    if (!(status ?? '').startsWith('Localized') || now == null) return status;
    if (t == null) return 'Odometry only · no map fix yet';
    final age = math.max(0, now - t).round();
    final ago = age < 120 ? '$age s' : '${(age / 60).round()} min';
    return odometryOnly
        ? 'Odometry only · last map fix $ago ago, ${walkedSinceFix.round()} m'
        : 'Localized · map ${(100 * mapConfidence).round()}% · fix $ago ago · ${walkedSinceFix.toStringAsFixed(1)} m walked';
  }
  // The user wants localization on: true from the start; false after "Stop localizing". [suspended]: a capture
  // recording has the AR session; localization goes on after it.
  bool _wanted = true, _suspended = false, _starting = false;
  Set<String> _runningMaps = {}; // the maps the running session searches; a different selection restarts it

  bool _inFlight = false;
  bool _serverTracks = true; // false once the server answers /localize/track with 404 (single-frame mode)
  // Adaptive query rate: once the place is confirmed and queries keep agreeing, odometry carries the pose and a
  // query every _trackingInterval keeps it registered; any disagreement or odometry jump goes back to every frame.
  // On a recorded 5-minute walk this sent 4x fewer queries than one per second with the same accuracy.
  bool _lastQueryAgreed = false;
  double _lastSentAt = -1e9; // AR clock seconds
  // Turning "Odometry only" sends the next frame at once, without waiting for the tracking rate (#343).
  final _requery = OdometryOnlyRequery();
  // After an error answer the next frame waits (lib/server_wait.dart): Retry-After while the server loads the map
  // (503 map_loading: shown as "Loading the map…", not as an error), a growing wait while the server is not
  // available. On its own clock: the AR clock starts again with each AR session.
  final _wait = ServerWait();
  final _clock = Stopwatch()..start();
  double get _now => clock?.call() ?? _clock.elapsedMicroseconds / 1e6;
  bool get mapLoading => _wait.loading(_now);
  static const _trackingInterval = trackingIntervalSeconds, _trackingProbability = 0.95;
  // Frames come from the AR session at most this often; which of them are sent is decided above (adaptive rate).
  static const _frameIntervalSeconds = 0.5;
  static const _odometryJumpMetres = 1.0, _odometryJumpSpeed = 3.0;
  StreamSubscription<ArFrame>? _sub;
  StreamSubscription<ArPose>? _poseSub;
  final view = TopDownModel();
  int viewRevision = 0;
  final Map<String, Float32List?> _mapPoints = {}; // map id -> points (null: none available)
  // With a map-updater: the map as top-down slices (see TopDownModel.sliceMeta), not points.
  final Map<String, Map<String, dynamic>?> _slicesMeta = {}; // map id -> slice description (null: none)
  final Map<String, ui.Image?> _sliceImages = {}; // "map id/k" -> decoded slice (null while loading or missing)
  // With a map-updater: the map's vector floor plan, drawn over the slices for the level the phone is on.
  final Map<String, FloorPlan?> _floorPlans = {}; // map id -> plan (null: none built, or loading)
  final _levels = LevelChooser();
  // Spoken walking directions on the floor plan (lib/navigate.dart), fed with the same poses and localizations.
  late final nav = NavigationController(api: api, config: config, voice: voice);
  // Points of interest (lib/poi_view.dart): the voice part and the buttons are in different places on the tab.
  late final pois = PoiActions(
    mapId: () => tracked?.mapId,
    where: _poiPlace,
    listen: (prompt) => nav.voice.listen(prompt: prompt),
    heardFeedback: () => nav.voice.lastWasFeedback,
    say: (text) => nav.speaker.say(Cue(nav.speaker.now, CueKind.info, text, priority: 3)),
    onChanged: nav.loadPois,
  );
  TrackedLocalization? tracked; // the server's estimate after the latest frame
  String _sessionId = ''; // one tracking session per start: odometry restarts with the AR session
  static const _arRestartGapSeconds = 2.0; // a longer gap between AR poses: a new AR session
  // Task #288: tracking must not fail silently. No AR pose for _poseStallSeconds: said, and the session is started
  // again; the phone put down and still: localization pauses; picked up: it starts again, and both are said.
  static const _poseStallSeconds = 3.0;
  Timer? _watchdog;
  DateTime _lastPoseWall = DateTime.now();
  bool _stallSaid = false, _stallWarned = false, _putDown = false;
  StreamSubscription<bool>? _stillSub;
  static const _showProbability = 0.8; // draw the place and its map points from this probability
  double? _sliceHeight; // phone height the shown map-point slice was cut at
  // Bumped on every pose and answer (10 Hz); the tab's live part listens. The session itself notifies on changes of
  // state (started, stopped, maps), so the rest of the tab is not rebuilt at 10 Hz.
  final live = ValueNotifier<int>(0);
  DateTime? startedAt, lastLocalizedAt;
  String? lastReason, lastOrientation;
  int? lastLatencyMs, lastBytes;
  ArPose? lastPose;
  int poses = 0, attempts = 0, successes = 0;
  final List<String> log = []; // recent outcomes, newest first

  bool get inFlight => _inFlight;
  bool get stopped => !running && !_wanted;
  bool get suspended => _suspended;

  // After sign-in: the maps, then localization.
  Future<void> begin() async {
    _wanted = true;
    await loadMaps();
  }

  bool _disposed = false;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _watchdog?.cancel();
    _stillSub?.cancel();
    _sub?.cancel();
    _poseSub?.cancel();
    if (running) ArFrames.stop();
    running = false;
    _disposed = true;
    nav.dispose();
    pois.dispose();
    super.dispose();
  }

  // The stop and start steps wait for the platform; the app may have been closed meanwhile.
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from the background: a start that failed (camera permission given in the system settings, say) is tried
    // again. Only the permission's state is read here: asking again would show the dialog, whose closing resumes the
    // app again.
    if (state != AppLifecycleState.resumed || Sim.enabled || running || !_wanted || _suspended) return;
    Permission.camera.isGranted.then((ok) {
      if (ok) _ensure();
    });
  }

  Future<void> loadMaps() async {
    loadingMaps = true;
    status = null;
    notifyListeners();
    try {
      if (nearby) {
        fix = await currentFix();
        maps = fix == null ? [] : await api.maps(latitude: fix!.latitude, longitude: fix!.longitude, altitude: fix!.altitude);
        if (fix == null) status = 'No location: allow location access, or show all maps';
      } else {
        maps = await api.maps();
      }
      if (nearby) maps = maps.where((m) => m.placed).toList(); // maps created without GPS have no place
      if (nearby && maps.any((m) => !m.active)) {
        // An inactive map nearby: its active successor may be placed elsewhere (user issue 20261129-205650-ed9bf0:
        // the lakehouse's active map was placed 16 km away, so only the inactive one was found). Add it.
        try {
          final all = await api.maps();
          for (final m in [...maps]) {
            final rep = m.active ? null : MapInfo.activeReplacement(m, all);
            if (rep != null && !maps.any((x) => x.id == rep.id)) maps.add(rep);
          }
        } catch (e) {
          debugPrint('PF: all maps unavailable: $e');
        }
      }
      maps.sort((a, b) => b.createdAt.compareTo(a.createdAt)); // the most recently built (merged) first
      selected.retainAll(maps.map((m) => m.id));
      // A selected map that is now inactive: the active map of the same place instead (also on a reload).
      for (final id in [...selected]) {
        final m = maps.firstWhere((m) => m.id == id);
        final rep = m.active ? null : MapInfo.activeReplacement(m, maps);
        if (rep != null) {
          debugPrint('PF: selected map ${m.name} is inactive: using ${rep.name}');
          selected
            ..remove(id)
            ..add(rep.id);
        }
      }
      // The maps selected last time (kept on the phone); the default map only before anything was ever selected.
      final saved = config.selectedMaps;
      if (selected.isEmpty && saved != null) {
        for (final id in saved) {
          final m = maps.where((m) => m.id == id).firstOrNull;
          if (m == null) continue;
          // An inactive map (replaced by a rebuild): the active map of the same place instead, with its floor plan.
          final use = m.active ? m : MapInfo.activeReplacement(m, maps) ?? m;
          if (use != m) debugPrint('PF: saved map ${m.name} is inactive: using ${use.name}');
          selected.add(use.id);
        }
      }
      if (selected.isEmpty && saved == null && Config.defaultMap.isNotEmpty) {
        // The newest matching map: a rebuilt map keeps its predecessor's name with a suffix.
        final matches = maps.where((m) => m.active && m.name.contains(Config.defaultMap)).toList()
          ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
        selected.addAll(matches.map((m) => m.id).take(1));
      }
      if (selected.isEmpty) selected.addAll(maps.where((m) => m.active).map((m) => m.id).take(nearby ? 4 : 1));
      debugPrint('PF: ${maps.length} maps: ${maps.map((m) => '${m.name}${m.active ? '' : ' (inactive)'}').join(' | ')}');
      debugPrint('PF: selected ${maps.where((m) => selected.contains(m.id)).map((m) => m.name).join(', ')}');
    } catch (e) {
      status = '$e';
    } finally {
      loadingMaps = false;
      notifyListeners();
    }
    await _ensure();
  }

  void setNearby(bool v) {
    nearby = v;
    loadMaps();
  }

  // A different map selection: a running localization starts again with the new maps.
  Future<void> select(Set<String> ids) async {
    selected
      ..clear()
      ..addAll(ids);
    config.selectedMaps = ids.toList();
    notifyListeners();
    await _ensure();
  }

  // "Start localizing" (only shown when stopped). Said, as "Stop localizing" is: the user may not see the screen.
  Future<void> startByUser() async {
    _wanted = true;
    nav.speaker.say(Cue(nav.speaker.now, CueKind.info, 'Localizing.', priority: 3, key: 'confirm'));
    await _ensure();
  }

  // A capture recording needs the AR session: localization stops, and goes on after [resume].
  Future<void> suspend() async {
    _suspended = true;
    await stop(byUser: false);
    status = 'Paused while a capture is recorded';
    notifyListeners();
  }

  Future<void> resume() async {
    _suspended = false;
    await _ensure();
  }

  // Running with the selected maps when the user wants it and nothing else has the AR session.
  Future<void> _ensure() async {
    if (!_wanted || _suspended || loadingMaps || _starting) return;
    if (running && _runningMaps.length == selected.length && _runningMaps.containsAll(selected)) return;
    if (running) await stop(byUser: false);
    if (selected.isEmpty) {
      status = maps.isEmpty ? status : 'Select at least one map';
      return notifyListeners();
    }
    _starting = true;
    try {
      await _start();
    } finally {
      _starting = false;
    }
  }

  Future<void> _start() async {
    if (!Sim.enabled && !await cameraAllowed()) {
      status = 'Camera permission is needed';
      return notifyListeners();
    }
    attempts = successes = poses = 0;
    lastPose = null;
    lastReason = lastOrientation = null;
    lastLatencyMs = lastBytes = null;
    startedAt = DateTime.now();
    lastLocalizedAt = null;
    log.clear();
    view.reset();
    tracked = null;
    lastFixT = null;
    walkedSinceFix = 0;
    _recent.clear();
    _missesInRow = 0;
    _lastQueryAgreed = false;
    _lastSentAt = -1e9;
    _requery.reset();
    _wait.reset();
    nav.mapLoading = false;
    _sessionId = _newSessionId();
    _serverTracks = true;
    _sliceHeight = null;
    _levels.reset();
    try {
      await ArFrames.start(intervalSeconds: _frameIntervalSeconds);
    } catch (e) {
      status = 'AR tracking unavailable: $e';
      return notifyListeners();
    }
    _sub = ArFrames.frames.listen(_onFrame, onError: (Object e) => debugPrint('PF: AR frames error: $e'));
    _poseSub = ArFrames.poses.listen(_onPose, onError: (Object e) => debugPrint('PF: AR error: $e'));
    _lastPoseWall = DateTime.now();
    _stallSaid = _putDown = _still = _dark = false;
    _darkSince = null;
    if (!Sim.enabled) _watchdog = Timer.periodic(const Duration(seconds: 1), (_) => _checkStall());
    _stillSub = ArFrames.still.listen(_onStill, onError: (Object e) => debugPrint('PF: no motion sensor: $e'));
    _runningMaps = Set.of(selected);
    running = true;
    status = 'Point the camera at the mapped space…';
    notifyListeners();
    debugPrint('PF: localizing started (${selected.length} maps)');
    Sim.event({'ev': 'localizing'});
  }

  // [byUser]: "Stop localizing"; it stays stopped until "Start localizing".
  Future<void> stop({bool byUser = true}) async {
    if (byUser) _wanted = false;
    _watchdog?.cancel();
    _watchdog = null;
    await _stillSub?.cancel();
    _stillSub = null;
    nav.stopRoute(say: false);
    await _sub?.cancel();
    await _poseSub?.cancel();
    _sub = null;
    _poseSub = null;
    final was = running;
    running = false;
    if (was) {
      await ArFrames.stop();
      debugPrint('PF: localizing stopped${byUser ? ' by the user' : ''}');
      Sim.event({'ev': 'localizing_stopped', 'by_user': byUser});
    }
    if (byUser) {
      status = 'Stopped. Tap Start localizing to localize again.';
      nav.speaker.say(Cue(nav.speaker.now, CueKind.info, 'Localizing stopped.', priority: 3, key: 'confirm'));
    }
    notifyListeners();
  }

  static String _newSessionId() =>
      List.generate(16, (_) => math.Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join();

  // No AR pose for a while: say so once, and start the AR session again (it ends when the camera is taken).
  void _checkStall() {
    if (!running || _putDown) return;
    final gap = DateTime.now().difference(_lastPoseWall).inMilliseconds / 1000;
    if (gap < _poseStallSeconds) return;
    if (!_stallSaid) {
      _stallSaid = true;
      debugPrint('PF: no AR pose for ${gap.toStringAsFixed(1)} s');
      Sim.event({'ev': 'tracking_stopped'});
    }
    // Said only while guiding, after 30 s (user issue 20261129-221521-456f7d); shorter gaps stay silent.
    if (!_stallWarned && nav.guiding && gap >= GuidanceEngine.lostWarnSeconds) {
      _stallWarned = true;
      nav.speaker.say(GuidanceEngine.bad(nav.speaker.now, GuidanceEngine.lostText, key: 'stalled'));
    }
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed && gap.round() % 5 == 0) {
      ArFrames.start(intervalSeconds: _frameIntervalSeconds).catchError((Object e) => debugPrint('PF: AR restart: $e'));
    }
  }

  // Put down: the phone still and flat (accelerometer, lib/motion.dart), or the camera dark (face down: ARCore says
  // INSUFFICIENT_LIGHT for _darkSeconds). A quiet pause, and a quiet re-localization after the pick-up (#288 change,
  // user issue 20261129-210952-50d967): nothing is said until the user asks for something that needs the position.
  static const _darkSeconds = 1.5;
  bool _still = false, _dark = false;
  double? _darkSince;

  void _onStill(bool still) {
    _still = still;
    _updatePutDown(still ? 'still' : 'moved');
  }

  void _updatePutDown(String why) {
    final down = _still || _dark;
    if (!running || down == _putDown) return;
    _putDown = down;
    Sim.event({'ev': down ? 'put_down' : 'picked_up', 'why': why});
    debugPrint('PF: ${down ? 'put down' : 'picked up'} ($why)');
    nav.session?.engine.paused = down;
    if (!down) {
      _lastQueryAgreed = false; // query at once
      _lastSentAt = -1e9;
      _lastPoseWall = DateTime.now();
      _stallSaid = false;
      nav.relocalize();
    }
    _changed();
  }

  void _changed() => live.value++;

  void _onPose(ArPose p) {
    final dark = p.tracking != 'normal' && p.trackingReason == 'INSUFFICIENT_LIGHT';
    if (!dark) {
      _darkSince = null;
      if (_dark) {
        _dark = false;
        _updatePutDown('camera light');
      }
    } else {
      _darkSince ??= p.timestamp;
      if (!_dark && p.timestamp - _darkSince! >= _darkSeconds) {
        _dark = true;
        _updatePutDown('camera dark');
      }
    }
    var previous = lastPose;
    _lastPoseWall = DateTime.now();
    if (_stallSaid) {
      _stallSaid = false;
      debugPrint('PF: AR poses again');
    }
    if (_stallWarned) {
      _stallWarned = false;
      // Only in the same activity as the warning: the directions still run (user, #288 work item).
      if (nav.guiding) {
        nav.speaker.say(Cue(nav.speaker.now, CueKind.position, 'Tracking is back.',
            priority: 1, key: 'certain', tag: locGood, cancels: const {locBad}));
      }
    }
    if (!Sim.enabled && previous != null && p.timestamp - previous.timestamp > _arRestartGapSeconds) {
      // No poses for a while: the AR session was stopped and started again (the app was in the background), so its
      // odometry has a new origin. A new tracking session; the directions wait for the next fix.
      debugPrint('PF: AR restarted after ${(p.timestamp - previous.timestamp).toStringAsFixed(1)} s');
      _sessionId = _newSessionId();
      tracked = null;
      lastFixT = null;
      walkedSinceFix = 0;
      _recent.clear();
      _missesInRow = 0;
      _lastQueryAgreed = false;
      _requery.reset();
      view.reset();
      nav.arRestarted();
      previous = null;
    }
    // Tracking regained: ARCore may have re-anchored its world while it was lost.
    if (previous != null && previous.tracking != 'normal' && p.tracking == 'normal') _lastQueryAgreed = false;
    if (previous != null && previous.tracking == 'normal' && p.tracking == 'normal') {
      final step = p.worldFromCamera.distanceTo(previous.worldFromCamera);
      if (step < _odometryJumpMetres) walkedSinceFix += step;
      final dt = math.max(p.timestamp - previous.timestamp, 0.05);
      // The odometry re-anchored itself: the map alignment changed, so query at once.
      if (step > _odometryJumpMetres && step / dt > _odometryJumpSpeed) _lastQueryAgreed = false;
    }
    lastPose = p;
    poses++;
    if (_requery.observe(odometryOnly)) {
      debugPrint('PF: odometry only: the next frame is sent at once');
      Sim.event({'ev': 'odometry_only', 't': p.timestamp, 'walked': walkedSinceFix, 'n': _requery.transitions});
    }
    nav.session?.localized = localized;
    nav.mapLoading = mapLoading; // also ends by itself, at the limit
    nav.onPose(p.timestamp, p.worldFromCamera, p.trackingOk);
    if (p.tracking != 'normal') return _changed();
    view.addPose(p.worldFromCamera, p.timestamp);
    view.route = nav.session?.engine.route?.json;
    final mapId = tracked?.mapId;
    view.pois = mapId == null ? const [] : [for (final p in PoiStore.forMap(mapId).pois) (p.level, p.p3, p.name)];
    _updateSlices();
    _updateFloorLevel();
    final h = view.focusDisplay![1];
    if (view.registered && (_sliceHeight == null || (h - _sliceHeight!).abs() > 0.25)) _cutMapSlice();
    viewRevision++;
    _changed(); // the map pose shown is the server's alignment applied to this odometry pose: updated at 10 Hz
  }

  // The unit tests feed frames and poses without the platform's AR session.
  @visibleForTesting
  void debugRun(Set<String> mapIds) {
    _runningMaps = Set.of(mapIds);
    _sessionId = _newSessionId();
    running = true;
  }

  @visibleForTesting
  Future<void> debugFrame(ArFrame f) => _onFrame(f);

  @visibleForTesting
  void debugPose(ArPose p) => _onPose(p);

  Future<void> _onFrame(ArFrame f) async {
    if (_putDown) {
      status = 'Paused: the phone is put down. Pick it up to localize again.';
      return _changed();
    }
    if (!f.trackingOk) {
      status = 'Waiting for AR tracking: move the phone slowly'; // the server needs the odometry pose
      return _changed();
    }
    if (_inFlight) return; // one request at a time; later frames are newer anyway
    if (!_wait.ready(_now)) {
      // The server asked for a wait. The line above may have changed the status meanwhile.
      if (mapLoading && status != ServerWait.loadingStatus) {
        status = ServerWait.loadingStatus;
        _changed();
      }
      return;
    }
    final extra = trackingMode && f.timestamp - _lastSentAt < _trackingInterval;
    if (extra && !_requery.due(f.timestamp)) return;
    _requery.sent(f.timestamp, extra: extra);
    if (extra) Sim.event({'ev': 'odometry_only_query', 't': f.timestamp, 'n': _requery.extraQueries});
    _lastSentAt = f.timestamp;
    _inFlight = true;
    attempts++;
    lastOrientation = f.orientation;
    lastBytes = f.jpeg.length;
    final t = Stopwatch()..start();
    final session = _sessionId;
    try {
      final tr = await _localize(f);
      _wait.succeeded();
      if (!running || session != _sessionId) return; // stopped or restarted meanwhile
      _onTracked(f, tr);
      _lastQueryAgreed = tr.frameAgreed;
    } catch (e) {
      _lastQueryAgreed = false;
      final answer = _wait.failed(e, _now);
      final wait = _wait.lastWait.toStringAsFixed(_wait.lastWait < 10 ? 1 : 0);
      final reason = e is ApiException ? e.detail : '$e';
      if (answer == ServerAnswer.mapLoading) {
        status = ServerWait.loadingStatus;
        lastReason = 'the server loads the map · next frame in $wait s';
        debugPrint('PF: frame ${f.orientation}: $lastReason');
      } else {
        status = 'Error';
        lastReason = switch (answer) {
          ServerAnswer.loadingTooLong =>
            'the map did not load in ${ServerWait.loadingLimitSeconds.round()} s · next frame in $wait s',
          ServerAnswer.unavailable || ServerAnswer.rateLimited => '$reason · next frame in $wait s',
          _ => reason,
        };
        debugPrint('PF: frame ${f.orientation}: error: $lastReason');
      }
      Sim.event({'ev': 'frame_error', 'answer': answer.name, 'wait': _wait.lastWait});
    } finally {
      _inFlight = false;
      lastLatencyMs = t.elapsedMilliseconds;
      final time = DateTime.now().toIso8601String().substring(11, 19);
      log.insert(0, '$time ${'${lastLatencyMs}ms'.padLeft(6)}  ${lastReason ?? ''}');
      if (log.length > 12) log.removeLast();
      _changed();
    }
  }

  // Tracked localization when the server offers it (POST /localize/track); otherwise single-frame localization
  // (POST /localize), whose best match per frame gives the alignment. A 404 from /localize/track switches this
  // session to single frames.
  Future<TrackedLocalization> _localize(ArFrame f) async {
    if (_serverTracks) {
      try {
        final hint = positionHint(fix, DateTime.now());
        if (hint == null) _refreshFix();
        return await api.localizeTracked(f.jpeg, f.cameraConfig, _runningMaps.toList(), _sessionId, f.worldFromCamera,
            positionHint: hint);
      } on ApiException catch (e) {
        if (e.status != 404 && e.status != 405) rethrow;
        _serverTracks = false;
        debugPrint('PF: the server has no /localize/track: single-frame localization');
      }
    }
    try {
      final found = await api.localize(f.jpeg, f.cameraConfig, _runningMaps.toList(), uprightFromCamera: f.uprightFromCamera);
      return TrackedLocalization.fromSingleFrame(f.worldFromCamera, found);
    } on ApiException catch (e) {
      if (e.status != 422) rethrow; // 422: no localization in this frame
      return TrackedLocalization.fromSingleFrame(f.worldFromCamera, const []);
    }
  }

  // A new GPS fix for the position hint of later frames, in the background: a frame never waits for GPS. Only with
  // the location permission already given (no dialog in the middle of localizing), at most every 30 s.
  bool _fixing = false;
  DateTime? _fixTried;
  void _refreshFix() {
    final now = DateTime.now();
    if (Sim.enabled || _fixing || (_fixTried != null && now.difference(_fixTried!).inSeconds < 30)) return;
    _fixing = true;
    _fixTried = now;
    () async {
      try {
        final allowed = await Geolocator.checkPermission();
        if (allowed != LocationPermission.always && allowed != LocationPermission.whileInUse) return;
        fix = await Geolocator.getCurrentPosition(
            locationSettings: const LocationSettings(accuracy: LocationAccuracy.best, timeLimit: Duration(seconds: 15)));
      } catch (e) {
        debugPrint('PF: no GPS fix for the position hint: $e');
      } finally {
        _fixing = false;
      }
    }();
  }

  void _onTracked(ArFrame f, TrackedLocalization tr) {
    tracked = tr;
    if (tr.mapId != null) IssueReporter.maybe?.mapId = tr.mapId; // sent with an issue report
    final align = tr.odomFromMap;
    nav.onTracked(f.timestamp, probability: tr.probability, sigmaM: tr.sigmaM, frameAgreed: tr.frameAgreed, odomFromMap: align);
    if (tr.probability >= _showProbability && align != null) {
      // The display frame follows the map; a reset (first fix or a different place) needs the map points re-cut.
      if (view.addAlignment(f.timestamp, align, f.worldFromCamera.t)) _sliceHeight = null;
      if (tr.frameAgreed) view.addFix(f.timestamp, f.worldFromCamera.t);
    }
    if (tr.frameAgreed) {
      successes++;
      lastLocalizedAt = DateTime.now();
      lastFixT = f.timestamp;
      walkedSinceFix = 0;
    }
    fixConfidence = tr.probability;
    _recent.add(tr.frameAgreed ? (tr.frameConfidence ?? 1.0) : 0.0);
    if (_recent.length > _recentQueries) _recent.removeAt(0);
    _missesInRow = tr.frameAgreed ? 0 : _missesInRow + 1;
    final pct = '${(100 * tr.probability).round()}%';
    status = tr.probability >= _showProbability
        ? 'Localized · $pct'
        : tr.mapId != null
            ? 'Localizing… $pct'
            : 'Not localized';
    final c = tr.frameConfidence;
    lastReason = '${tr.frameCandidates} candidates · '
        '${tr.frameAgreed ? 'agreed (${tr.frameSource}, conf ${c!.toStringAsFixed(2)}, ${tr.frameInliers} inliers)' : 'none agreed'}'
        ' → $pct';
    debugPrint('PF: tracked ${f.orientation} $lastReason hyps=${tr.hypotheses} sigma=${tr.sigmaM?.toStringAsFixed(2)}');
    final mapId = tr.mapId;
    if (mapId != null && config.mapperUrl.isNotEmpty && !_slicesMeta.containsKey(mapId)) {
      _slicesMeta[mapId] = null;
      final t = Stopwatch()..start();
      api.mapSlices(mapId).then((meta) {
        _slicesMeta[mapId] = meta;
        debugPrint('PF: map slices ${mapId.substring(0, 8)}: ${meta?['levels']} levels, '
            '${meta?['width']}x${meta?['height']} px, ${t.elapsedMilliseconds} ms');
        _updateSlices();
      }, onError: (Object e) => debugPrint('PF: map slices unavailable: $e'));
    }
    if (mapId != null && config.mapperUrl.isNotEmpty && !_floorPlans.containsKey(mapId)) {
      _floorPlans[mapId] = null;
      api.floorPlanJson(mapId).then((json) {
        final plan = json == null ? null : FloorPlan.fromJson(json);
        _floorPlans[mapId] = plan;
        if (json != null) nav.setPlan(mapId, json, mapInfo: maps.where((m) => m.id == mapId).firstOrNull?.json);
        debugPrint('PF: floor plan ${mapId.substring(0, 8)}: '
            '${plan == null ? 'none' : '${plan.levels.length} levels (${plan.levels.map((l) => l.name).join(', ')})'}');
        _updateFloorLevel();
        viewRevision++;
        _changed();
      }, onError: (Object e) {
        _floorPlans.remove(mapId); // try again with a later frame
        debugPrint('PF: floor plan unavailable: $e');
      });
    }
    if (mapId != null && config.mapperUrl.isEmpty && !_mapPoints.containsKey(mapId)) {
      _mapPoints[mapId] = null;
      final map = maps.where((m) => m.id == mapId).firstOrNull;
      (map == null ? Future<Float32List?>.value(null) : api.mapPoints(map.reconstructionId)).then((pts) {
        _mapPoints[mapId] = pts;
        debugPrint('PF: map points ${mapId.substring(0, 8)}: ${(pts?.length ?? 0) ~/ 3}');
        _cutMapSlice();
        _changed();
      }, onError: (Object e) => debugPrint('PF: map points unavailable: $e'));
    }
    _cutMapSlice();
  }

  bool get trackingMode => _lastQueryAgreed && (tracked?.probability ?? 0) >= _trackingProbability;

  Pose? get confidentAlignment {
    final tr = tracked;
    return tr != null && tr.probability >= _showProbability ? tr.odomFromMap : null;
  }

  // The two slices around the phone's height in the localized map, blended by distance (slice k is at
  // y = y0 + k * step). The slices within _preloadSlices of them are loaded ahead, so moving up or down shows the
  // next one at once; a slice not loaded yet is replaced by the nearest loaded one (never black), and decoded slices
  // more than _keepSlices away are freed (~1 MB each).
  static const _preloadSlices = 2, _keepSlices = 6;

  void _updateSlices() {
    final mapId = tracked?.mapId, meta = mapId == null ? null : _slicesMeta[mapId];
    final here = view.focusMapPosition; // the phone, or the play head of a replayed walk
    if (meta == null || here == null) return;
    final levels = (meta['levels'] as num).toInt();
    final level = ((here[1] - (meta['y0'] as num)) / (meta['step'] as num)).clamp(0.0, levels - 1.0);
    final k0 = level.floor(), k1 = math.min(k0 + 1, levels - 1);
    for (var k = math.max(0, k0 - _preloadSlices); k <= math.min(levels - 1, k1 + _preloadSlices); k++) {
      _slice(mapId!, k);
    }
    _freeSlices(mapId!, k0);
    final lower = _sliceImages['$mapId/$k0'], upper = _sliceImages['$mapId/$k1'];
    var blend = level - k0;
    ui.Image? a = lower, b = upper;
    if (a == null && b == null) {
      a = _nearestSlice(mapId, k0, levels); // nothing here yet: the closest slice loaded, rather than nothing
      blend = 0;
    } else if (a == null) {
      blend = 1;
    } else if (b == null) {
      blend = 0;
    }
    view
      ..sliceMeta = meta
      ..sliceMapY = here[1]
      ..sliceBlend = blend
      ..sliceLower = a
      ..sliceUpper = b;
  }

  // The floor plan of the localized map, at the level the phone is on (from its height in the map).
  void _updateFloorLevel() {
    final mapId = tracked?.mapId, plan = mapId == null ? null : _floorPlans[mapId];
    final here = view.focusMapPosition;
    if (!identical(view.floorPlan, plan)) {
      view.floorPlan = plan;
      _levels.reset();
    }
    final k = plan == null || here == null ? null : _levels.choose(plan, here);
    if (k != view.floorLevel) debugPrint('PF: floor level ${k == null ? '-' : plan!.levels[k].name}');
    view.floorLevel = k;
  }

  void toggleLayer(FloorPlanLayer layer, bool on) {
    on ? view.layers.add(layer) : view.layers.remove(layer);
    config.floorPlanLayers = view.layers.map((l) => l.name).toList();
    viewRevision++;
    _changed();
  }

  ui.Image? _nearestSlice(String mapId, int k, int levels) {
    for (var d = 1; d < levels; d++) {
      final img = _sliceImages['$mapId/${k - d}'] ?? _sliceImages['$mapId/${k + d}'];
      if (img != null) return img;
    }
    return null;
  }

  void _freeSlices(String mapId, int around) {
    final far = _sliceImages.keys.where((key) {
      final i = key.lastIndexOf('/');
      return key.substring(0, i) != mapId || (int.parse(key.substring(i + 1)) - around).abs() > _keepSlices;
    }).toList();
    for (final key in far) {
      _sliceImages.remove(key)?.dispose();
    }
  }

  ui.Image? _slice(String mapId, int k) {
    final key = '$mapId/$k';
    if (_sliceImages.containsKey(key)) return _sliceImages[key];
    _sliceImages[key] = null; // loading
    final t = Stopwatch()..start();
    api.mapSliceImage(mapId, k).then((png) async {
      if (png == null) {
        _sliceImages.remove(key); // try again later
        return;
      }
      final frame = await (await ui.instantiateImageCodec(png)).getNextFrame();
      if (!_sliceImages.containsKey(key)) return frame.image.dispose(); // freed while loading
      _sliceImages[key] = frame.image;
      debugPrint('PF: map slice $k: ${png.length ~/ 1000} KB, ${t.elapsedMilliseconds} ms');
      _updateSlices();
      viewRevision++;
      _changed();
    }, onError: (Object e) {
      _sliceImages.remove(key);
      debugPrint('PF: map slice $k unavailable: $e');
    });
    return null;
  }

  // The map points of the localized map, in the view's map-fixed display frame, cut at the phone's height.
  void _cutMapSlice() {
    final cur = view.focusDisplay, mapId = tracked?.mapId;
    final pts = !view.registered || mapId == null ? null : _mapPoints[mapId];
    if (pts == null || cur == null) {
      view.mapPointsXZ = null;
      view.mapPointCount = 0;
      return;
    }
    _sliceHeight = cur[1];
    view.setMapPoints(pts, _sliceHeight!);
    viewRevision++;
  }

  // The play head of the walk replay moved (or the replay stopped): the slices, the floor level and the map points
  // follow the walk height there.
  void replayMoved() {
    _updateSlices();
    _updateFloorLevel();
    if (view.registered) _cutMapSlice();
    viewRevision++;
    _changed();
  }

  // Where a new point of interest goes: the phone's map position (confident localizations only), the floor plan
  // level shown, and the room the phone is in.
  PoiPlace? _poiPlace() {
    final id = tracked?.mapId, p = confidentAlignment == null ? null : view.mapPosition;
    if (id == null || p == null) return null;
    final k = view.floorLevel, plan = nav.mapId == id ? nav.plan : null;
    final room = plan == null || k == null ? null : plan.roomAt(k, P2(p[0], p[2])).room?.spoken;
    return PoiPlace(id, p, level: k, room: room);
  }
}

// The GPS fix sent with a tracked frame (task #354; the API's position_hint): on a tiled place, a frame without a
// prediction (the first one, or after the track was lost) is then matched against the tiles near the phone. Only a
// fix younger than [maxAgeSeconds] and more accurate than [maxAccuracyMetres]; else none (the server's behaviour
// without a hint).
Map<String, dynamic>? positionHint(Position? fix, DateTime now,
    {double maxAgeSeconds = 60, double maxAccuracyMetres = 50}) {
  if (fix == null || fix.accuracy <= 0 || fix.accuracy >= maxAccuracyMetres) return null;
  final age = now.difference(fix.timestamp).inMilliseconds / 1000;
  if (age.abs() >= maxAgeSeconds) return null;
  return {
    'latitude': fix.latitude,
    'longitude': fix.longitude,
    'altitude': fix.altitude,
    'horizontal_accuracy': fix.accuracy,
  };
}

// Android needs the runtime camera permission before ARCore opens the camera; on iOS ARKit asks for it itself.
Future<bool> cameraAllowed() async => !Platform.isAndroid || await Permission.camera.request().isGranted;

Future<bool> ensureLocationPermission() async {
  if (!await Geolocator.isLocationServiceEnabled()) return false;
  var p = await Geolocator.checkPermission();
  if (p == LocationPermission.denied) p = await Geolocator.requestPermission();
  return p == LocationPermission.always || p == LocationPermission.whileInUse;
}

Future<Position?> currentFix() async {
  if (!await ensureLocationPermission()) return null;
  try {
    return await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.best, timeLimit: Duration(seconds: 15)));
  } catch (_) {
    return await Geolocator.getLastKnownPosition();
  }
}
