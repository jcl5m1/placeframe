import 'dart:math' as math;
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';

import 'api.dart';
import 'ar_frames.dart';
import 'auth.dart';
import 'capture.dart';
import 'config.dart';
import 'device_tests.dart';
import 'floorplan.dart';
import 'geo.dart';
import 'guidance.dart';
import 'issue_report.dart';
import 'capture_view.dart';
import 'map_picker.dart';
import 'navigate.dart';
import 'poi.dart';
import 'poi_view.dart';
import 'sim.dart';
import 'test_guide.dart';
import 'tests_card.dart';
import 'top_down.dart';
import 'walk_replay.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  ClientLog.install(); // the last log lines and errors go with an issue report (#126)
  final config = await Config.load();
  final auth = Auth(config);
  await auth.restore(); // stay signed in between runs (refresh token)
  if (Sim.enabled && Config.testUser.isNotEmpty && config.serverUrl.isNotEmpty) {
    try {
      await auth.simSignIn(Config.testUser);
      debugPrint('PF: auto-login ok as ${config.username}');
    } catch (e) {
      debugPrint('PF: auto-login failed: $e');
    }
  }
  // Points of interest (lib/poi.dart) go to the map-updater, with the same login.
  PoiStore.defaultClient = MapperPoiClient(baseUrl: () => config.mapperUrl, token: auth.token);
  // Issue reports (#126) too.
  IssueReporter.instance = IssueReporter(baseUrl: () => config.mapperUrl, token: auth.token);
  if (Sim.enabled) Sim.listen(config.serverUrl); // emulator tests (lib/sim.dart): commands from the test server
  runApp(PlaceframeApp(config: config, auth: auth, api: PlaceframeApi(config, auth)));
}

class PlaceframeApp extends StatefulWidget {
  const PlaceframeApp({super.key, required this.config, required this.auth, required this.api});
  final Config config;
  final Auth auth;
  final PlaceframeApi api;

  @override
  State<PlaceframeApp> createState() => _PlaceframeAppState();
}

class _PlaceframeAppState extends State<PlaceframeApp> {
  int _tab = 0;
  final _navigator = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    // The spoken test guide (#236): its steps happen on the Localize tab; after the last step, the result page.
    TestGuide.instance.onStarted = () => setState(() {
          _tab = 0;
          IssueReporter.maybe?.screen = 'Localize';
        });
    TestGuide.instance.onFinished = (test, started) {
      final client = DeviceTestsClient.fromReporter();
      if (client == null) return;
      _navigator.currentState?.push(MaterialPageRoute<void>(
          builder: (_) => DeviceTestScreen(test: test, client: client, started: started, afterGuide: true)));
    };
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Placeframe',
      navigatorKey: _navigator,
      // The app's screen as a picture for issue reports (IssueReporter.screenshot).
      // The test guide's bar (#236) is part of the app's frame, so it stays on top of every page, also the
      // Localizing page where most steps happen.
      builder: (context, child) => RepaintBoundary(key: IssueReporter.boundaryKey, child: TestGuideFrame(child: child)),
      theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF4CC2FF), brightness: Brightness.dark)),
      home: !widget.auth.loggedIn
          ? LoginScreen(config: widget.config, auth: widget.auth, onLoggedIn: () => setState(() {}))
          : Scaffold(
              appBar: AppBar(title: Text(['Localize', 'Capture', 'Settings'][_tab]), actions: const [ReportIssueButton()]),
              body: IndexedStack(index: _tab, children: [
                LocalizeScreen(config: widget.config, api: widget.api),
                CaptureScreen(config: widget.config, api: widget.api),
                SettingsScreen(config: widget.config, auth: widget.auth, onLogout: () => setState(() {})),
              ]),
              bottomNavigationBar: NavigationBar(
                selectedIndex: _tab,
                onDestinationSelected: (i) => setState(() {
                  _tab = i;
                  IssueReporter.maybe?.screen = ['Localize', 'Capture', 'Settings'][i];
                  Sim.event({'ev': 'tab', 'name': ['Localize', 'Capture', 'Settings'][i]});
                }),
                destinations: const [
                  NavigationDestination(icon: Icon(Icons.my_location), label: 'Localize'),
                  NavigationDestination(icon: Icon(Icons.videocam), label: 'Capture'),
                  NavigationDestination(icon: Icon(Icons.settings), label: 'Settings'),
                ],
              ),
            ),
    );
  }
}

// ------------------------------------------------------------------------------------------------ login

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key, required this.config, required this.auth, required this.onLoggedIn});
  final Config config;
  final Auth auth;
  final VoidCallback onLoggedIn;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

// People sign in with Google (or Apple) through the server's Keycloak; there are no Placeframe passwords.
class _LoginScreenState extends State<LoginScreen> {
  late final _server = TextEditingController(text: widget.config.serverUrl);
  String? _error;
  bool _busy = false;

  Future<void> _login(String idp) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    widget.config.serverUrl = _server.text;
    try {
      await widget.auth.signIn(idp);
      widget.onLoggedIn();
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Placeframe')),
        body: ListView(padding: const EdgeInsets.all(20), children: [
          TextField(
              controller: _server,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(labelText: 'Server URL', hintText: 'https://your-placeframe-host')),
          const SizedBox(height: 20),
          FilledButton.icon(
              icon: const Icon(Icons.login),
              onPressed: _busy ? null : () => _login('google'),
              label: Text(_busy ? 'Signing in…' : 'Sign in with Google')),
          const SizedBox(height: 8),
          OutlinedButton.icon(
              icon: const Icon(Icons.apple),
              onPressed: _busy ? null : () => _login('apple'),
              label: const Text('Sign in with Apple')),
          const SizedBox(height: 8),
          Text('Apple works once it is set up on the server.', style: Theme.of(context).textTheme.bodySmall),
          if (_error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(_error!, style: const TextStyle(color: Colors.redAccent))),
        ]),
      );
}

// ------------------------------------------------------------------------------------------------ localize

class LocalizeScreen extends StatefulWidget {
  // How often a localized phone is queried while its localizations agree (the adaptive rate; shown in Settings).
  static const trackingIntervalSeconds = 30.0;

  const LocalizeScreen({super.key, required this.config, required this.api});
  final Config config;
  final PlaceframeApi api;

  @override
  State<LocalizeScreen> createState() => _LocalizeScreenState();
}

class _LocalizeScreenState extends State<LocalizeScreen> {
  List<MapInfo> _maps = [];
  final Set<String> _selected = {};
  bool _nearby = Config.defaultMap.isEmpty, _loadingMaps = false, _running = false, _inFlight = false;
  bool _serverTracks = true; // false once the server answers /localize/track with 404 (single-frame mode)
  // Adaptive query rate: once the place is confirmed and queries keep agreeing, odometry carries the pose and a
  // query every _trackingInterval keeps it registered; any disagreement or odometry jump goes back to every frame.
  // On a recorded 5-minute walk this sent 4x fewer queries than one per second with the same accuracy.
  bool _lastQueryAgreed = false;
  double _lastSentAt = -1e9; // AR clock seconds
  static const _trackingInterval = LocalizeScreen.trackingIntervalSeconds, _trackingProbability = 0.95;
  // Frames come from the AR session at most this often; which of them are sent is decided above (adaptive rate).
  static const _frameIntervalSeconds = 0.5;
  static const _odometryJumpMetres = 1.0, _odometryJumpSpeed = 3.0;
  Position? _fix;
  String? _status;
  Localization? _last;
  ArFrame? _lastFrame;
  int _attempts = 0, _successes = 0;
  StreamSubscription<ArFrame>? _sub;
  StreamSubscription<ArPose>? _poseSub;
  final _view = TopDownModel();
  int _viewRevision = 0;
  final Map<String, Float32List?> _mapPoints = {}; // map id -> points (null: none available)
  // With a map-updater: the map as top-down slices (see TopDownModel.sliceMeta), not points.
  final Map<String, Map<String, dynamic>?> _slicesMeta = {}; // map id -> slice description (null: none)
  final Map<String, ui.Image?> _sliceImages = {}; // "map id/k" -> decoded slice (null while loading or missing)
  // With a map-updater: the map's vector floor plan, drawn over the slices for the level the phone is on.
  final Map<String, FloorPlan?> _floorPlans = {}; // map id -> plan (null: none built, or loading)
  final _levels = LevelChooser();
  // Spoken walking directions on the floor plan (lib/navigate.dart), fed with the same poses and localizations.
  late final _nav = NavigationController(api: widget.api, config: widget.config);
  TrackedLocalization? _tracked; // the server's estimate after the latest frame
  String _sessionId = ''; // one tracking session per start: odometry restarts with the AR session
  static const _arRestartGapSeconds = 2.0; // a longer gap between AR poses: a new AR session
  // Task #288: tracking must not fail silently. No AR pose for _poseStallSeconds: said, and the session is started
  // again; the phone put down and still: localization pauses; picked up: it starts again, and both are said.
  static const _poseStallSeconds = 3.0;
  Timer? _watchdog;
  DateTime _lastPoseWall = DateTime.now();
  bool _stallSaid = false, _putDown = false;
  StreamSubscription<bool>? _stillSub;
  static const _showProbability = 0.8; // draw the place and its map points from this probability
  double? _sliceHeight; // phone height the shown map-point slice was cut at
  final _ui = ValueNotifier<int>(0); // bumped on every change; the full-screen localizing page listens
  DateTime? _startedAt, _lastLocalizedAt;
  String? _lastReason, _lastOrientation;
  int? _lastLatencyMs, _lastBytes;
  ArPose? _lastPose;
  int _poses = 0;
  final List<String> _log = []; // recent outcomes, newest first

  @override
  void initState() {
    super.initState();
    // The test guide (#236) speaks through the directions' speech queue: one voice, works with the screen off. Each
    // guide text answers a button the user pressed, so it cuts what is being said; queued behind a long text it
    // would be dropped as stale.
    TestGuide.instance.say = (text) {
      _nav.speaker.stop();
      _nav.speaker.say(Cue(_nav.speaker.now, CueKind.info, text, priority: 3, key: TestGuide.cueKey));
    };
    TestGuide.instance.sayQueued = (text) =>
        _nav.speaker.say(Cue(_nav.speaker.now, CueKind.info, text, priority: 2, key: TestGuide.cueKey));
    IssueReporter.speak = (text) => _nav.speaker.say(Cue(_nav.speaker.now, CueKind.info, text, priority: 3));
    // The guide asks for a work item's result by voice: the question first (the dialog takes the audio), then the
    // speech dialog.
    TestGuide.instance.ask = (question) async {
      _nav.speaker.stop();
      await _nav.speaker.sayAndWait(Cue(_nav.speaker.now, CueKind.info, question, priority: 3, key: TestGuide.cueKey));
      return _nav.voice.listen(prompt: question == 'What went wrong?' ? question : 'Passed or failed?');
    };
    final saved = widget.config.floorPlanLayers;
    if (saved != null) _view.layers = FloorPlanLayer.values.where((l) => saved.contains(l.name)).toSet();
    if (Sim.enabled) {
      // Emulator tests (lib/sim.dart): the simulated AR session follows the route that the directions use.
      Sim.plan = () => _nav.plan;
      Sim.route = () => _nav.session?.engine.route;
    }
    _loadMaps();
  }

  @override
  void dispose() {
    _stop();
    _nav.dispose();
    super.dispose();
  }

  Future<void> _loadMaps() async {
    setState(() {
      _loadingMaps = true;
      _status = null;
    });
    try {
      if (_nearby) {
        _fix = await currentFix();
        _maps = _fix == null
            ? []
            : await widget.api.maps(latitude: _fix!.latitude, longitude: _fix!.longitude, altitude: _fix!.altitude);
        if (_fix == null) _status = 'No location: allow location access, or show all maps';
      } else {
        _maps = await widget.api.maps();
      }
      if (_nearby) _maps = _maps.where((m) => m.placed).toList(); // maps created without GPS have no place
      _maps.sort((a, b) => b.createdAt.compareTo(a.createdAt)); // the most recently built (merged) first
      _selected.retainAll(_maps.map((m) => m.id));
      // The maps selected last time (kept on the phone); the default map only before anything was ever selected.
      final saved = widget.config.selectedMaps;
      if (_selected.isEmpty && saved != null) {
        for (final id in saved) {
          final m = _maps.where((m) => m.id == id).firstOrNull;
          if (m == null) continue;
          // An inactive map (replaced by a rebuild): the active map of the same place instead, with its floor plan.
          final use = m.active ? m : MapInfo.activeReplacement(m, _maps) ?? m;
          if (use != m) debugPrint('PF: saved map ${m.name} is inactive: using ${use.name}');
          _selected.add(use.id);
        }
      }
      if (_selected.isEmpty && saved == null && Config.defaultMap.isNotEmpty) {
        // The newest matching map: a rebuilt map keeps its predecessor's name with a suffix.
        final matches = _maps.where((m) => m.active && m.name.contains(Config.defaultMap)).toList()
          ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
        _selected.addAll(matches.map((m) => m.id).take(1));
      }
      if (_selected.isEmpty) _selected.addAll(_maps.where((m) => m.active).map((m) => m.id).take(_nearby ? 4 : 1));
      debugPrint('PF: ${_maps.length} maps: ${_maps.map((m) => '${m.name}${m.active ? '' : ' (inactive)'}').join(' | ')}');
      debugPrint('PF: selected ${_maps.where((m) => _selected.contains(m.id)).map((m) => m.name).join(', ')}');
    } catch (e) {
      _status = '$e';
    } finally {
      if (mounted) setState(() => _loadingMaps = false);
    }
  }

  Future<void> _start() async {
    if (_selected.isEmpty) return setState(() => _status = 'Select at least one map');
    if (!Sim.enabled && !await cameraAllowed()) return setState(() => _status = 'Camera permission is needed');
    _attempts = _successes = _poses = 0;
    _last = _lastPose = null;
    _lastReason = _lastOrientation = null;
    _lastLatencyMs = _lastBytes = null;
    _startedAt = DateTime.now();
    _lastLocalizedAt = null;
    _log.clear();
    _view.reset();
    _tracked = null;
    _lastQueryAgreed = false;
    _lastSentAt = -1e9;
    _sessionId = List.generate(16, (_) => math.Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    _serverTracks = true;
    _sliceHeight = null;
    _levels.reset();
    try {
      await ArFrames.start(intervalSeconds: _frameIntervalSeconds);
    } catch (e) {
      return setState(() => _status = 'AR tracking unavailable: $e');
    }
    _sub = ArFrames.frames.listen(_onFrame, onError: (Object e) => debugPrint('PF: AR frames error: $e'));
    _poseSub = ArFrames.poses.listen(_onPose, onError: (Object e) => debugPrint('PF: AR error: $e'));
    _lastPoseWall = DateTime.now();
    _stallSaid = _putDown = false;
    if (!Sim.enabled) _watchdog = Timer.periodic(const Duration(seconds: 1), (_) => _checkStall());
    _stillSub = ArFrames.still.listen(_onStill, onError: (Object e) => debugPrint('PF: no motion sensor: $e'));
    setState(() {
      _running = true;
      _status = 'Point the camera at the mapped space…';
    });
    localizingNow.value = true;
    if (!mounted) return;
    Sim.event({'ev': 'localizing'});
    await _showRunPage();
  }

  // The localizing page. Only its Stop button stops localizing (user feedback 11-29, #283: the odometry stopped
  // while the user went through the menus): the back gesture leaves it running, the Localize tab shows that it runs
  // and opens the page again, and the other tabs, Settings and What to test can be used meanwhile.
  bool _stopAsked = false, _pageOpen = false;

  Future<void> _showRunPage() async {
    if (_pageOpen || !mounted) return;
    _pageOpen = true;
    _stopAsked = false;
    IssueReporter.maybe?.screen = 'Localizing';
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    await Navigator.of(context).push(MaterialPageRoute<void>(fullscreenDialog: true, builder: _runPage));
    _pageOpen = false;
    IssueReporter.maybe?.screen = 'Localize';
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    if (_stopAsked) {
      await _stop();
    } else if (_running) {
      Sim.event({'ev': 'localizing_page_left'});
      debugPrint('PF: localizing page left; localization goes on');
      _changed();
    }
  }

  // No AR pose for a while: say so once, and start the AR session again (it ends when the camera is taken).
  void _checkStall() {
    if (!_running || _putDown) return;
    final gap = DateTime.now().difference(_lastPoseWall).inMilliseconds / 1000;
    if (gap < _poseStallSeconds) return;
    if (!_stallSaid) {
      _stallSaid = true;
      debugPrint('PF: no AR pose for ${gap.toStringAsFixed(1)} s');
      Sim.event({'ev': 'tracking_stopped'});
      _nav.speaker.say(Cue(_nav.speaker.now, CueKind.position,
          'Tracking stopped. Hold the phone up, with the camera to the front, and move it slowly.',
          priority: 3, haptic: Haptic.alert, key: 'stalled'));
    }
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed && gap.round() % 5 == 0) {
      ArFrames.start(intervalSeconds: _frameIntervalSeconds).catchError((Object e) => debugPrint('PF: AR restart: $e'));
    }
  }

  // The phone put down (still and flat) or picked up again (lib/ar_frames.dart ArFrames.still).
  void _onStill(bool still) {
    if (!_running || still == _putDown) return;
    _putDown = still;
    Sim.event({'ev': still ? 'put_down' : 'picked_up'});
    _nav.session?.engine.paused = still;
    if (still) {
      _nav.speaker.say(Cue(_nav.speaker.now, CueKind.position, 'Phone put down. Localization paused.',
          priority: 3, key: 'put_down'));
    } else {
      _lastQueryAgreed = false; // query at once
      _lastSentAt = -1e9;
      _lastPoseWall = DateTime.now();
      _stallSaid = false;
      _nav.relocalize();
      _nav.speaker.say(Cue(_nav.speaker.now, CueKind.position, 'Phone picked up. Finding your position. Hold the phone up, '
          'with the camera to the front.', priority: 3, key: 'picked_up'));
    }
    _changed();
  }

  Future<void> _stop() async {
    _watchdog?.cancel();
    _watchdog = null;
    await _stillSub?.cancel();
    _stillSub = null;
    _nav.stopRoute(say: false);
    await _sub?.cancel();
    await _poseSub?.cancel();
    _sub = null;
    _poseSub = null;
    if (_running) await ArFrames.stop();
    if (mounted) setState(() => _running = false);
    localizingNow.value = false;
  }

  void _changed() {
    _ui.value++;
    if (mounted) setState(() {});
  }

  void _onPose(ArPose p) {
    var previous = _lastPose;
    _lastPoseWall = DateTime.now();
    if (_stallSaid) {
      _stallSaid = false;
      debugPrint('PF: AR poses again');
    }
    if (!Sim.enabled && previous != null && p.timestamp - previous.timestamp > _arRestartGapSeconds) {
      // No poses for a while: the AR session was stopped and started again (the app was in the background), so its
      // odometry has a new origin. A new tracking session; the directions wait for the next fix.
      debugPrint('PF: AR restarted after ${(p.timestamp - previous.timestamp).toStringAsFixed(1)} s');
      _sessionId = List.generate(16, (_) => math.Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join();
      _tracked = null;
      _lastQueryAgreed = false;
      _view.reset();
      _nav.arRestarted();
      previous = null;
    }
    // Tracking regained: ARCore may have re-anchored its world while it was lost.
    if (previous != null && previous.tracking != 'normal' && p.tracking == 'normal') _lastQueryAgreed = false;
    if (previous != null && previous.tracking == 'normal' && p.tracking == 'normal') {
      final step = p.worldFromCamera.distanceTo(previous.worldFromCamera);
      final dt = math.max(p.timestamp - previous.timestamp, 0.05);
      // The odometry re-anchored itself: the map alignment changed, so query at once.
      if (step > _odometryJumpMetres && step / dt > _odometryJumpSpeed) _lastQueryAgreed = false;
    }
    _lastPose = p;
    _poses++;
    _nav.onPose(p.timestamp, p.worldFromCamera, p.trackingOk);
    if (p.tracking != 'normal') return _changed();
    _view.addPose(p.worldFromCamera, p.timestamp);
    _view.route = _nav.session?.engine.route?.json;
    final mapId = _tracked?.mapId;
    _view.pois = mapId == null ? const [] : [for (final p in PoiStore.forMap(mapId).pois) (p.level, p.p3, p.name)];
    _updateSlices();
    _updateFloorLevel();
    final h = _view.focusDisplay![1];
    if (_view.registered && (_sliceHeight == null || (h - _sliceHeight!).abs() > 0.25)) _cutMapSlice();
    _viewRevision++;
    _changed(); // the map pose shown is the server's alignment applied to this odometry pose: updated at 10 Hz
  }

  Future<void> _onFrame(ArFrame f) async {
    _lastFrame = f;
    if (_putDown) {
      _status = 'Paused: the phone is put down. Pick it up to localize again.';
      return _changed();
    }
    if (!f.trackingOk) {
      _status = 'Waiting for AR tracking: move the phone slowly'; // the server needs the odometry pose
      return _changed();
    }
    if (_inFlight) return; // one request at a time; later frames are newer anyway
    if (_trackingMode && f.timestamp - _lastSentAt < _trackingInterval) return;
    _lastSentAt = f.timestamp;
    _inFlight = true;
    _attempts++;
    _lastOrientation = f.orientation;
    _lastBytes = f.jpeg.length;
    final t = Stopwatch()..start();
    try {
      final tr = await _localize(f);
      _onTracked(f, tr);
      _lastQueryAgreed = tr.frameAgreed;
    } catch (e) {
      _lastQueryAgreed = false;
      _status = 'Error';
      _lastReason = e is ApiException ? e.detail : '$e';
      debugPrint('PF: frame ${f.orientation}: error: $_lastReason');
    } finally {
      _inFlight = false;
      _lastLatencyMs = t.elapsedMilliseconds;
      final time = DateTime.now().toIso8601String().substring(11, 19);
      _log.insert(0, '$time ${'${_lastLatencyMs}ms'.padLeft(6)}  ${_lastReason ?? ''}');
      if (_log.length > 12) _log.removeLast();
      _changed();
    }
  }

  // Tracked localization when the server offers it (POST /localize/track); otherwise single-frame localization
  // (POST /localize), whose best match per frame gives the alignment. A 404 from /localize/track switches this
  // session to single frames.
  Future<TrackedLocalization> _localize(ArFrame f) async {
    if (_serverTracks) {
      try {
        return await widget.api.localizeTracked(f.jpeg, f.cameraConfig, _selected.toList(), _sessionId, f.worldFromCamera);
      } on ApiException catch (e) {
        if (e.status != 404 && e.status != 405) rethrow;
        _serverTracks = false;
        debugPrint('PF: the server has no /localize/track: single-frame localization');
      }
    }
    try {
      final found =
          await widget.api.localize(f.jpeg, f.cameraConfig, _selected.toList(), uprightFromCamera: f.uprightFromCamera);
      return TrackedLocalization.fromSingleFrame(f.worldFromCamera, found);
    } on ApiException catch (e) {
      if (e.status != 422) rethrow; // 422: no localization in this frame
      return TrackedLocalization.fromSingleFrame(f.worldFromCamera, const []);
    }
  }

  void _onTracked(ArFrame f, TrackedLocalization tr) {
    _tracked = tr;
    if (tr.mapId != null) IssueReporter.maybe?.mapId = tr.mapId; // sent with an issue report
    final align = tr.odomFromMap;
    _nav.onTracked(f.timestamp,
        probability: tr.probability, sigmaM: tr.sigmaM, frameAgreed: tr.frameAgreed, odomFromMap: align);
    if (tr.probability >= _showProbability && align != null) {
      // The display frame follows the map; a reset (first fix or a different place) needs the map points re-cut.
      if (_view.addAlignment(f.timestamp, align, f.worldFromCamera.t)) _sliceHeight = null;
      if (tr.frameAgreed) _view.addFix(f.timestamp, f.worldFromCamera.t);
    }
    if (tr.frameAgreed) {
      _successes++;
      _lastLocalizedAt = DateTime.now();
    }
    final pct = '${(100 * tr.probability).round()}%';
    _status = tr.probability >= _showProbability
        ? 'Localized · $pct'
        : tr.mapId != null
            ? 'Localizing… $pct'
            : 'Not localized';
    final c = tr.frameConfidence;
    _lastReason = '${tr.frameCandidates} candidates · '
        '${tr.frameAgreed ? 'agreed (${tr.frameSource}, conf ${c!.toStringAsFixed(2)}, ${tr.frameInliers} inliers)' : 'none agreed'}'
        ' → $pct';
    debugPrint('PF: tracked ${f.orientation} $_lastReason hyps=${tr.hypotheses} sigma=${tr.sigmaM?.toStringAsFixed(2)}');
    final mapId = tr.mapId;
    if (mapId != null && widget.config.mapperUrl.isNotEmpty && !_slicesMeta.containsKey(mapId)) {
      _slicesMeta[mapId] = null;
      final t = Stopwatch()..start();
      widget.api.mapSlices(mapId).then((meta) {
        _slicesMeta[mapId] = meta;
        debugPrint('PF: map slices ${mapId.substring(0, 8)}: ${meta?['levels']} levels, '
            '${meta?['width']}x${meta?['height']} px, ${t.elapsedMilliseconds} ms');
        _updateSlices();
      }, onError: (Object e) => debugPrint('PF: map slices unavailable: $e'));
    }
    if (mapId != null && widget.config.mapperUrl.isNotEmpty && !_floorPlans.containsKey(mapId)) {
      _floorPlans[mapId] = null;
      widget.api.floorPlanJson(mapId).then((json) {
        final plan = json == null ? null : FloorPlan.fromJson(json);
        _floorPlans[mapId] = plan;
        if (json != null) _nav.setPlan(mapId, json, mapInfo: _maps.where((m) => m.id == mapId).firstOrNull?.json);
        debugPrint('PF: floor plan ${mapId.substring(0, 8)}: '
            '${plan == null ? 'none' : '${plan.levels.length} levels (${plan.levels.map((l) => l.name).join(', ')})'}');
        _updateFloorLevel();
        _viewRevision++;
        _changed();
      }, onError: (Object e) {
        _floorPlans.remove(mapId); // try again with a later frame
        debugPrint('PF: floor plan unavailable: $e');
      });
    }
    if (mapId != null && widget.config.mapperUrl.isEmpty && !_mapPoints.containsKey(mapId)) {
      _mapPoints[mapId] = null;
      final map = _maps.where((m) => m.id == mapId).firstOrNull;
      (map == null ? Future<Float32List?>.value(null) : widget.api.mapPoints(map.reconstructionId)).then((pts) {
        _mapPoints[mapId] = pts;
        debugPrint('PF: map points ${mapId.substring(0, 8)}: ${(pts?.length ?? 0) ~/ 3}');
        _cutMapSlice();
        _changed();
      }, onError: (Object e) => debugPrint('PF: map points unavailable: $e'));
    }
    _cutMapSlice();
  }

  bool get _trackingMode => _lastQueryAgreed && (_tracked?.probability ?? 0) >= _trackingProbability;

  Pose? get _confidentAlignment {
    final tr = _tracked;
    return tr != null && tr.probability >= _showProbability ? tr.odomFromMap : null;
  }

  // The two slices around the phone's height in the localized map, blended by distance (slice k is at
  // y = y0 + k * step). The slices within _preloadSlices of them are loaded ahead, so moving up or down shows the
  // next one at once; a slice not loaded yet is replaced by the nearest loaded one (never black), and decoded slices
  // more than _keepSlices away are freed (~1 MB each).
  static const _preloadSlices = 2, _keepSlices = 6;

  void _updateSlices() {
    final mapId = _tracked?.mapId, meta = mapId == null ? null : _slicesMeta[mapId];
    final here = _view.focusMapPosition; // the phone, or the play head of a replayed walk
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
    _view
      ..sliceMeta = meta
      ..sliceMapY = here[1]
      ..sliceBlend = blend
      ..sliceLower = a
      ..sliceUpper = b;
  }

  // The floor plan of the localized map, at the level the phone is on (from its height in the map).
  void _updateFloorLevel() {
    final mapId = _tracked?.mapId, plan = mapId == null ? null : _floorPlans[mapId];
    final here = _view.focusMapPosition;
    if (!identical(_view.floorPlan, plan)) {
      _view.floorPlan = plan;
      _levels.reset();
    }
    final k = plan == null || here == null ? null : _levels.choose(plan, here);
    if (k != _view.floorLevel) debugPrint('PF: floor level ${k == null ? '-' : plan!.levels[k].name}');
    _view.floorLevel = k;
  }

  void _toggleLayer(FloorPlanLayer layer, bool on) {
    on ? _view.layers.add(layer) : _view.layers.remove(layer);
    widget.config.floorPlanLayers = _view.layers.map((l) => l.name).toList();
    _viewRevision++;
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
    widget.api.mapSliceImage(mapId, k).then((png) async {
      if (png == null) {
        _sliceImages.remove(key); // try again later
        return;
      }
      final frame = await (await ui.instantiateImageCodec(png)).getNextFrame();
      if (!_sliceImages.containsKey(key)) return frame.image.dispose(); // freed while loading
      _sliceImages[key] = frame.image;
      debugPrint('PF: map slice $k: ${png.length ~/ 1000} KB, ${t.elapsedMilliseconds} ms');
      _updateSlices();
      _viewRevision++;
      _changed();
    }, onError: (Object e) {
      _sliceImages.remove(key);
      debugPrint('PF: map slice $k unavailable: $e');
    });
    return null;
  }

  // The map points of the localized map, in the view's map-fixed display frame, cut at the phone's height.
  void _cutMapSlice() {
    final cur = _view.focusDisplay, mapId = _tracked?.mapId;
    final pts = !_view.registered || mapId == null ? null : _mapPoints[mapId];
    if (pts == null || cur == null) {
      _view.mapPointsXZ = null;
      _view.mapPointCount = 0;
      return;
    }
    _sliceHeight = cur[1];
    _view.setMapPoints(pts, _sliceHeight!);
    _viewRevision++;
  }

  // The full-screen page while localizing: the top-down view and verbose stats for debugging.
  Widget _runPage(BuildContext context) {
    String mapName(String id) => _maps.where((m) => m.id == id).map((m) => m.name).firstOrNull ?? id.substring(0, 8);
    String age(DateTime? t) => t == null ? '-' : '${DateTime.now().difference(t).inSeconds} s ago';
    String v3(List<double> v) => v.map((x) => x.toStringAsFixed(2)).join(', ');
    return Scaffold(
      appBar: AppBar(
        // Back: the Localize tab, localization goes on (the tab can open this page again); Stop: it ends.
        leading: Semantics(
          button: true,
          label: 'Back to the menus. Localizing goes on.',
          excludeSemantics: true,
          onTap: () => Navigator.of(context).pop(),
          child: IconButton(icon: const Icon(Icons.arrow_back), tooltip: 'Back to the menus. Localizing goes on.',
              onPressed: () => Navigator.of(context).pop()),
        ),
        // The map it localized in; before that, which map(s) it is searching.
        title: ValueListenableBuilder<int>(
          valueListenable: _ui,
          builder: (context, _, _) {
            final id = _tracked?.mapId;
            final n = _selected.length;
            return Text(
                id != null
                    ? 'Localizing · ${mapName(id)}'
                    : 'Localizing · searching ${n == 1 ? mapName(_selected.first) : '$n maps'}',
                overflow: TextOverflow.ellipsis);
          },
        ),
        actions: [
          const ReportIssueButton(screenName: 'Localizing'),
          TextButton.icon(icon: const Icon(Icons.stop), label: const Text('Stop'), onPressed: () {
            _stopAsked = true;
            Navigator.of(context).pop();
          }),
        ],
      ),
      body: ValueListenableBuilder<int>(
        valueListenable: _ui,
        builder: (context, _, _) {
          final pose = _lastPose, tr = _tracked, align = _confidentAlignment;
          final ok = align != null;
          final mapPose = align == null || pose == null ? null : align.inverse() * pose.worldFromCamera;
          final rows = <(String, String)>[
            ('Tracking', '${pose?.tracking ?? '-'} · $_poses poses · path ${_view.pathLength.toStringAsFixed(1)} m'),
            ('Odometry', pose == null ? '-' : v3(pose.worldFromCamera.t)),
            ('Probability', tr == null ? '-' : '${(100 * tr.probability).toStringAsFixed(1)}% this is the right place'
                ' · ±${tr.sigmaM?.toStringAsFixed(2) ?? '-'} m · ${tr.fixes} fixes'),
            ('Places tracked', tr == null ? '-' : '${tr.hypotheses} · elsewhere ${(100 * tr.unknown).toStringAsFixed(0)}%'),
            ('Query rate', _trackingMode ? 'tracking: every ${_trackingInterval.round()} s (odometry carries the pose)'
                : 'searching: every frame'),
            ('Frames', '$_successes agreed / $_attempts sent'
                '${_attempts > 0 ? ' (${(100 * _successes / _attempts).round()}%)' : ''} · ${_inFlight ? 'request in flight' : 'idle'}'),
            ('Last frame', tr == null ? '-' : '${tr.frameCandidates} candidate poses · ${tr.frameAgreed ? 'one agreed' : 'none agreed'}'),
            ('Localization conf.', tr?.frameConfidence == null ? '-'
                : '${(100 * tr!.frameConfidence!).toStringAsFixed(0)}% · ${tr.frameInliers} inliers · ${tr.frameSource}'),
            ('Last request', '${_lastOrientation ?? '-'} · ${_lastBytes == null ? '-' : '${(_lastBytes! / 1024).round()} KB'}'
                ' · ${_lastLatencyMs ?? '-'} ms'),
            ('Last agreed', '${tr?.mapId == null ? '-' : mapName(tr!.mapId!)} · ${age(_lastLocalizedAt)}'),
            ('Map points', _view.mapPointCount > 0 ? '${_view.mapPointCount} within ±1 m of the phone' : 'once localized'),
            ('Running', age(_startedAt).replaceAll(' ago', '')),
          ];
          return ListView(padding: const EdgeInsets.all(12), children: [
            // Spoken directions first: the rest of this page is for checking the localization.
            NavigationPanel(nav: _nav),
            PoiPanel(
              mapId: () => _tracked?.mapId,
              where: _poiPlace,
              listen: (prompt) => _nav.voice.listen(prompt: prompt),
              heardFeedback: () => _nav.voice.lastWasFeedback,
              say: (text) => _nav.speaker.say(Cue(_nav.speaker.now, CueKind.info, text, priority: 3)),
              onChanged: _nav.loadPois,
            ),
            Text(_status ?? '', style: Theme.of(context).textTheme.titleLarge?.copyWith(
                color: ok ? Colors.greenAccent : (_status == 'Error' ? Colors.redAccent : null))),
            Text(mapPose == null
                ? 'Map pose: -'
                : 'Map pose: ${v3(mapPose.t)} m · heading ${_heading(mapPose).toStringAsFixed(0)}°',
                style: const TextStyle(fontFamily: 'monospace', fontSize: 15)),
            const SizedBox(height: 8),
            TopDownView(model: _view, revision: _viewRevision, onSelectTime: (t) {
              _view.playTime = t; // a selected walk point: the map around the walk height there
              _replayMoved();
            }),
            WalkPlayer(model: _view, onChanged: _replayMoved),
            Text('Blue: path (AR odometry) · green: frames that agreed with the place · grey: map points · '
                'all within ±1 m of the phone height',
                style: Theme.of(context).textTheme.bodySmall),
            if (_view.floorPlan != null) ...[
              Text('Floor plan: white walls · green floor (yellow: passages) · orange rooms and stairs · '
                  'violet objects · × hazards',
                  style: Theme.of(context).textTheme.bodySmall),
              Wrap(spacing: 6, children: [
                for (final l in FloorPlanLayer.values)
                  FilterChip(
                    label: Text(l.label),
                    selected: _view.layers.contains(l),
                    onSelected: (on) => _toggleLayer(l, on),
                  ),
              ]),
            ],
            const SizedBox(height: 8),
            Table(columnWidths: const {0: IntrinsicColumnWidth()}, children: [
              for (final (k, v) in rows)
                TableRow(children: [
                  Padding(padding: const EdgeInsets.only(right: 12, bottom: 3), child: Text(k, style: const TextStyle(color: Colors.white60))),
                  Text(v),
                ]),
            ]),
            const SizedBox(height: 8),
            for (final line in _log)
              Text(line, style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white70)),
          ]);
        },
      ),
    );
  }

  // The play head of the walk replay moved (or the replay stopped): the slices, the floor level and the map points
  // follow the walk height there.
  void _replayMoved() {
    _updateSlices();
    _updateFloorLevel();
    if (_view.registered) _cutMapSlice();
    _viewRevision++;
    _changed();
  }

  // Where a new point of interest goes: the phone's map position (confident localizations only), the floor plan
  // level shown, and the room the phone is in.
  PoiPlace? _poiPlace() {
    final id = _tracked?.mapId, p = _confidentAlignment == null ? null : _view.mapPosition;
    if (id == null || p == null) return null;
    final k = _view.floorLevel, plan = _nav.mapId == id ? _nav.plan : null;
    final room = plan == null || k == null ? null : plan.roomAt(k, P2(p[0], p[2])).room?.spoken;
    return PoiPlace(id, p, level: k, room: room);
  }

  // Compass-style heading of the camera's view direction in the map's horizontal plane (map x/z, degrees).
  static double _heading(Pose mapFromCamera) {
    final r = mapFromCamera.rotationMatrix;
    return (math.atan2(r[2], r[8]) * 180 / math.pi) % 360;
  }

  @override
  Widget build(BuildContext context) {
    final last = _last;
    final mapName = last == null ? null : _maps.where((m) => m.id == last.mapId).map((m) => m.name).firstOrNull;
    // The Start/Stop button stays at the bottom of the screen; the rest scrolls above it.
    return Column(children: [
      Expanded(child: ListView(padding: const EdgeInsets.fromLTRB(16, 16, 16, 8), children: [
      // First: does a test need the user now (#281)?
      const TestsCard(),
      const SizedBox(height: 8),
      Row(children: [
        Expanded(
          child: SegmentedButton<bool>(
            segments: const [ButtonSegment(value: true, label: Text('Nearby (GPS)')), ButtonSegment(value: false, label: Text('All maps'))],
            selected: {_nearby},
            onSelectionChanged: _running
                ? null
                : (v) {
                    _nearby = v.first;
                    _loadMaps();
                  },
          ),
        ),
        IconButton(onPressed: _loadingMaps || _running ? null : _loadMaps, icon: const Icon(Icons.refresh)),
      ]),
      if (_nearby && _fix != null)
        Text('GPS ${_fix!.latitude.toStringAsFixed(5)}, ${_fix!.longitude.toStringAsFixed(5)} '
            '± ${_fix!.accuracy.round()} m · radius ${widget.config.mapRadiusMeters.round()} m'),
      if (_loadingMaps) const LinearProgressIndicator(),
      if (!_loadingMaps && _maps.isEmpty)
        const Padding(padding: EdgeInsets.all(8), child: Text('No maps found. Try “All maps”: maps without a GPS placement are not found by location.')),
      if (_maps.isNotEmpty) ...[
        const SizedBox(height: 12),
        MapPicker(
          maps: _maps,
          selected: _selected,
          enabled: !_running,
          onChanged: (ids) {
            setState(() => _selected
              ..clear()
              ..addAll(ids));
            widget.config.selectedMaps = ids.toList();
          },
        ),
        for (final m in _maps.where((m) => _selected.contains(m.id)))
          Padding(
            padding: const EdgeInsets.only(top: 4, left: 4),
            child: Text('${m.folder.isEmpty ? '' : '${m.folder} / '}${m.name} · ${MapPicker.created(m)}${m.active ? '' : ' · inactive'}',
                style: Theme.of(context).textTheme.bodySmall),
          ),
      ],
      const SizedBox(height: 12),
      if (_running && !_pageOpen)
        Semantics(
          button: true,
          label: 'Localizing goes on. Open the localizing page',
          excludeSemantics: true,
          onTap: _showRunPage,
          child: FilledButton.tonalIcon(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 56)),
            onPressed: _showRunPage,
            icon: const Icon(Icons.my_location),
            label: const Text('Localizing goes on: open the localizing page'),
          ),
        ),
      if (_status != null) Text(_status!, style: Theme.of(context).textTheme.titleMedium),
      if (_lastFrame != null) Text('Tracking: ${_lastFrame!.tracking} · ${_lastFrame!.width}×${_lastFrame!.height}'),
      if (_attempts > 0) Text('Localized $_successes of $_attempts frames'),
      if (last != null)
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Last localization: ${mapName ?? last.mapId.substring(0, 8)}', style: Theme.of(context).textTheme.titleSmall),
              Text('Position in map: ${last.mapFromCamera.t.map((v) => v.toStringAsFixed(2)).join(', ')} m'),
              Text('Confidence ${last.confidence.toStringAsFixed(2)} · ${last.latencyMs} ms'),
              if (last.metrics['num_inliers'] != null) Text('Inliers: ${last.metrics['num_inliers']}'),
            ]),
          ),
        ),
      ])),
      SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _running ? _stop : _start,
              icon: Icon(_running ? Icons.stop : Icons.play_arrow),
              label: Text(_running ? 'Stop localizing' : 'Start localizing'),
            ),
          ),
        ),
      ),
    ]);
  }
}

// ------------------------------------------------------------------------------------------------ capture

// True while the Localize screen runs the AR session (also with its page closed).
final localizingNow = ValueNotifier<bool>(false);

class CaptureScreen extends StatefulWidget {
  const CaptureScreen({super.key, required this.config, required this.api});
  final Config config;
  final PlaceframeApi api;

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

// A capture kept on the device, with its server-side progress (saved next to the capture as `<id>.json`).
class LocalCapture {
  LocalCapture(this.json);
  final Map<String, dynamic> json;
  String get id => json['id'] as String;
  String get name => json['name'] as String;
  String? get status => json['status'] as String?;

  static Future<List<LocalCapture>> all() async {
    final root = await CaptureSession.root();
    final files = root.listSync().whereType<File>().where((f) => f.path.endsWith('.json')).toList();
    final list = [for (final f in files) LocalCapture(jsonDecode(await f.readAsString()) as Map<String, dynamic>)];
    list.sort((a, b) => (b.json['recorded_at'] as String).compareTo(a.json['recorded_at'] as String));
    return list;
  }

  Future<void> save() async =>
      File('${(await CaptureSession.root()).path}/$id.json').writeAsString(jsonEncode(json));
}

class _CaptureScreenState extends State<CaptureScreen> {
  final _name = TextEditingController();
  CaptureSession? _session;
  StreamSubscription<ArFrame>? _frames;
  StreamSubscription<Position>? _gps;
  Position? _fix;
  String _tracking = '-';
  DateTime? _startedAt;
  List<LocalCapture> _captures = [];
  bool _usePriors = true;
  String? _message;
  final Set<String> _busy = {};
  Timer? _ticker;
  // Where the capture goes: a new map, or merged into an existing map (needs the map-updater, Config.mapperUrl).
  bool _newMap = true;
  final Set<String> _target = {};
  List<MapInfo> _maps = [];
  // Live view while recording.
  CaptureTrack _track = CaptureTrack();
  StreamSubscription<ArPose>? _poseSub;
  Pose? _lastPose;
  String _trackingReason = '';

  @override
  void initState() {
    super.initState();
    _reload();
    _loadMaps();
  }

  Future<void> _loadMaps() async {
    try {
      final maps = await widget.api.maps();
      maps.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      if (mounted) setState(() => _maps = maps);
    } catch (e) {
      debugPrint('PF: capture: maps not loaded: $e');
    }
  }

  MapInfo? get _targetMap => _newMap ? null : _maps.where((m) => _target.contains(m.id)).firstOrNull;

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  Future<void> _reload() async {
    _captures = await LocalCapture.all();
    if (mounted) setState(() {});
  }

  Future<void> _record() async {
    // One AR session for the app: a capture would take it from the localization (and stop it at its end).
    if (localizingNow.value) return setState(() => _message = 'Localizing runs. Stop localizing on the Localize tab first.');
    if (!await cameraAllowed()) return setState(() => _message = 'Camera permission is needed');
    final session = await CaptureSession.start();
    try {
      await ArFrames.start(intervalSeconds: widget.config.captureIntervalSeconds);
    } catch (e) {
      return setState(() => _message = 'AR tracking unavailable: $e');
    }
    _track = CaptureTrack();
    _frames = ArFrames.frames.listen((f) {
      _tracking = f.tracking;
      _trackingReason = f.trackingReason;
      _track.addFrame(f);
      session.addFrame(f);
    });
    _poseSub = ArFrames.poses.listen((p) {
      if (!p.trackingOk) return;
      _lastPose = p.worldFromCamera;
      _track.addPose(p.worldFromCamera);
    });
    debugPrint('PF: capture started ${session.id}: ${_newMap ? 'new map' : 'into ${_targetMap?.name}'}');
    if (await ensureLocationPermission()) {
      _gps = Geolocator.getPositionStream(locationSettings: const LocationSettings(accuracy: LocationAccuracy.best))
          .listen((p) {
        _fix = p;
        session.addFix(p);
      });
    }
    _ticker = Timer.periodic(const Duration(milliseconds: 500), (_) => setState(() {}));
    setState(() {
      _session = session;
      _startedAt = DateTime.now();
      _message = null;
    });
  }

  Future<void> _stopRecording() async {
    final session = _session!;
    _ticker?.cancel();
    await _poseSub?.cancel();
    await _frames?.cancel();
    debugPrint('PF: capture stopped ${session.id}: ${session.frames} frames kept of ${session.received} '
        '(${session.describeTracking()}), ${_track.distance.toStringAsFixed(1)} m walked');
    await _gps?.cancel();
    await ArFrames.stop();
    setState(() => _session = null);
    try {
      final tar = await session.finish(widget.config.captureIntervalSeconds);
      final name = _name.text.trim().isEmpty ? 'phone capture ${session.id}' : _name.text.trim();
      await LocalCapture({
        'id': session.id,
        'name': name,
        'recorded_at': _startedAt!.toUtc().toIso8601String(),
        'frames': session.frames,
        'tar': tar.path,
        'tar_bytes': await tar.length(),
        'has_location': await File('${session.dir.path}/location.json').exists(),
        if (_targetMap != null) 'target_map_id': _targetMap!.id,
        if (_targetMap != null) 'target_map_name': _targetMap!.name,
        'distance_m': _track.distance,
        'status': 'recorded',
      }).save();
      await session.dir.delete(recursive: true); // the tar holds everything
      _message = 'Recorded ${session.frames} frames';
    } catch (e) {
      _message = '$e';
      debugPrint('PF: capture ${session.id} not saved: $e');
    }
    await _reload();
  }

  Future<void> _upload(LocalCapture c) async {
    setState(() => _busy.add(c.id));
    try {
      c.json['status'] = 'uploading';
      setState(() {});
      final captureId = await widget.api
          .uploadCapture(File(c.json['tar'] as String), c.name, DateTime.parse(c.json['recorded_at'] as String));
      c.json['capture_session_id'] = captureId;
      final target = c.json['target_map_id'] as String?;
      if (target != null) {
        // Merged into the existing map by the map-updater (it registers the capture to the map and rebuilds it).
        c.json['merge_job'] = await widget.api.mergeIntoMap(captureId, target, c.name);
        c.json['status'] = 'merging into ${c.json['target_map_name']}: queued';
        return;
      }
      final options = _usePriors ? {'use_prior_position': true, 'pose_prior_position_sigma_m': 2.0} : <String, dynamic>{};
      final rec = await widget.api.createReconstruction(captureId, options);
      c.json['reconstruction_id'] = rec['id'];
      c.json['status'] = rec['status'];
    } catch (e) {
      c.json['status'] = 'upload failed: $e';
    } finally {
      await c.save();
      _busy.remove(c.id);
      await _reload();
    }
  }

  Future<void> _refresh(LocalCapture c) async {
    final jobId = c.json['merge_job'] as String?;
    if (jobId != null) {
      try {
        final j = await widget.api.mergeJob(jobId);
        if (j != null) {
          final mapId = (j['result'] as Map<String, dynamic>?)?['map_id'];
          c.json['status'] = 'merging into ${c.json['target_map_name']}: ${j['state']}'
              '${j['current'] != null ? ' (${j['current']})' : ''}${j['error'] != null ? ' — ${j['error']}' : ''}';
          if (mapId != null) c.json['map_id'] = mapId;
          await c.save();
        }
      } catch (e) {
        _message = '$e';
      }
      return _reload();
    }
    final rid = c.json['reconstruction_id'] as String?;
    if (rid == null) return;
    try {
      final rec = await widget.api.reconstruction(rid);
      final cur = rec['progress_current'], tot = rec['progress_total'];
      c.json['status'] = '${rec['status']}${cur != null && tot != null ? ' $cur/$tot' : ''}';
      if (rec['status'] == 'failed') c.json['status'] = 'failed: ${rec['error'] ?? ''}';
      await c.save();
    } catch (e) {
      _message = '$e';
    }
    await _reload();
  }

  Future<void> _createMap(LocalCapture c) async {
    try {
      final map = await widget.api.createMap(c.json['reconstruction_id'] as String, c.name);
      c.json['map_id'] = map.id;
      c.json['status'] = 'map created';
      await c.save();
    } catch (e) {
      _message = '$e';
    }
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final s = _session;
    return ListView(padding: const EdgeInsets.all(16), children: [
      TextField(controller: _name, enabled: s == null, decoration: const InputDecoration(labelText: 'Capture name (optional)')),
      const SizedBox(height: 8),
      SegmentedButton<bool>(
        segments: [
          const ButtonSegment(value: true, label: Text('New map')),
          ButtonSegment(value: false, label: const Text('Add to existing map'), enabled: widget.config.mapperUrl.isNotEmpty),
        ],
        selected: {_newMap},
        onSelectionChanged: s != null ? null : (v) => setState(() => _newMap = v.first),
      ),
      if (widget.config.mapperUrl.isEmpty)
        Text('Adding to an existing map needs a map-updater (Settings).', style: Theme.of(context).textTheme.bodySmall),
      if (!_newMap) ...[
        const SizedBox(height: 8),
        MapPicker(
          maps: _maps,
          selected: _target,
          enabled: s == null,
          // One target map: the latest one ticked.
          onChanged: (ids) => setState(() {
            final added = ids.difference(_target);
            _target
              ..clear()
              ..addAll(added.isNotEmpty ? {added.first} : ids.take(1));
          }),
        ),
        if (_targetMap != null)
          Text('Start and end in an area the map already covers.', style: Theme.of(context).textTheme.bodySmall),
      ],
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        value: _usePriors,
        onChanged: (v) => setState(() => _usePriors = v),
        title: const Text('Use AR poses as position priors'),
        subtitle: const Text('Guides the build with the phone’s tracking (2 m prior). Off = Placeframe defaults.'),
      ),
      FilledButton.icon(
        onPressed: s != null ? _stopRecording : (!_newMap && _targetMap == null ? null : _record),
        icon: Icon(s == null ? Icons.fiber_manual_record : Icons.stop),
        label: Text(s == null ? 'Start recording' : 'Stop recording'),
      ),
      if (s != null) ...[
        const SizedBox(height: 8),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          // The latest frame captured, turned upright.
          if (_track.lastFrame != null)
            SizedBox(
              width: 110,
              child: RotatedBox(
                quarterTurns: switch (_track.lastFrame!.orientation) { 'RIGHT_TOP' => 1, 'LEFT_BOTTOM' => 3, 'BOTTOM_RIGHT' => 2, _ => 0 },
                child: Image.memory(_track.lastFrame!.jpeg, gaplessPlayback: true, fit: BoxFit.contain),
              ),
            ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${s.frames} frames captured (${s.received} received)'),
              Text('${_track.distance.toStringAsFixed(1)} m walked · ${DateTime.now().difference(_startedAt!).inSeconds} s'),
              if (_track.position != null) Text('xyz ${_track.position!.map((v) => v.toStringAsFixed(2)).join(', ')} m'),
              Text('Tracking: $_tracking${_trackingReason.isEmpty ? '' : ' ($_trackingReason)'}',
                  style: TextStyle(color: _tracking == 'normal' ? null : Colors.orange)),
              Text('${_track.landmarks.length} landmarks'),
              Text(_fix == null ? 'GPS: waiting for a fix…' : 'GPS ± ${_fix!.accuracy.round()} m'),
            ]),
          ),
        ]),
        const SizedBox(height: 8),
        AspectRatio(
          aspectRatio: 1,
          child: CustomPaint(painter: CaptureTopDown(_track, _lastPose, _track.path.length * 100000 + _track.landmarks.length)),
        ),
        const Text('Walk slowly; keep the phone steady and the scene textured.'),
      ],
      if (_message != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_message!)),
      const Divider(height: 32),
      Row(children: [
        Text('Captures on this device', style: Theme.of(context).textTheme.titleSmall),
        const Spacer(),
        IconButton(
            onPressed: () async {
              for (final c in _captures) {
                await _refresh(c);
              }
            },
            icon: const Icon(Icons.refresh)),
      ]),
      for (final c in _captures)
        Card(
          child: ListTile(
            title: Text(c.name),
            subtitle: Text('${c.json['frames']} frames · ${((c.json['tar_bytes'] as num) / 1e6).toStringAsFixed(1)} MB'
                '${c.json['has_location'] == true ? ' · GPS' : ' · no GPS'}'
                '${c.json['target_map_name'] != null ? ' · into ${c.json['target_map_name']}' : ' · new map'}\n${c.status ?? ''}'),
            isThreeLine: true,
            trailing: _busy.contains(c.id)
                ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
                : PopupMenuButton<String>(
                    onSelected: (a) async {
                      if (a == 'upload') await _upload(c);
                      if (a == 'refresh') await _refresh(c);
                      if (a == 'map') await _createMap(c);
                      if (a == 'delete') {
                        await CaptureSession.delete(c.id);
                        await _reload();
                      }
                    },
                    itemBuilder: (_) => [
                      if (c.json['capture_session_id'] == null)
                        PopupMenuItem(
                            value: 'upload',
                            child: Text(c.json['target_map_id'] != null ? 'Upload and merge into the map' : 'Upload and build')),
                      if (c.json['reconstruction_id'] != null || c.json['merge_job'] != null)
                        const PopupMenuItem(value: 'refresh', child: Text('Refresh status')),
                      if ((c.status ?? '').startsWith('succeeded') && c.json['map_id'] == null)
                        const PopupMenuItem(value: 'map', child: Text('Create map')),
                      const PopupMenuItem(value: 'delete', child: Text('Delete from device')),
                    ],
                  ),
          ),
        ),
    ]);
  }
}

// ------------------------------------------------------------------------------------------------ settings

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.config, required this.auth, required this.onLogout});
  final Config config;
  final Auth auth;
  final VoidCallback onLogout;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  @override
  Widget build(BuildContext context) {
    final c = widget.config;
    Widget number(String label, double value, void Function(double) set) => TextFormField(
          initialValue: value.toString(),
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(labelText: label),
          onChanged: (v) => double.tryParse(v) != null ? set(double.parse(v)) : null,
        );
    return ListView(padding: const EdgeInsets.all(16), children: [
      // The tests the agents need on this phone (#64), first on the page.
      FilledButton.icon(
          icon: const Icon(Icons.checklist),
          label: const Text('Work items'),
          onPressed: () => Navigator.of(context)
              .push(MaterialPageRoute<void>(builder: (_) => const DeviceTestsScreen()))),
      const SizedBox(height: 12),
      Text('Server: ${c.serverUrl}\nUser: ${c.username}'),
      TextFormField(initialValue: c.realm, decoration: const InputDecoration(labelText: 'Keycloak realm'), onChanged: (v) => c.realm = v),
      TextFormField(initialValue: c.clientId, decoration: const InputDecoration(labelText: 'Client id'), onChanged: (v) => c.clientId = v),
      number('Nearby radius (m)', c.mapRadiusMeters, (v) => c.mapRadiusMeters = v),
      number('Seconds between capture frames', c.captureIntervalSeconds, (v) => c.captureIntervalSeconds = v),
      TextFormField(
          initialValue: c.mapperUrl,
          decoration: const InputDecoration(
              labelText: 'Map-updater URL (optional)',
              helperText: 'Map folders in the map picker, and adding captures to existing maps'),
          onChanged: (v) => c.mapperUrl = v),
      const SizedBox(height: 12),
      Text(
          'Localization rate is adaptive: every frame (at most 2 per second) until the phone is localized, then every '
          '${LocalizeScreen.trackingIntervalSeconds.round()} s while the localizations agree, and every frame again after a '
          'disagreement or an odometry jump.',
          style: Theme.of(context).textTheme.bodySmall),
      const SizedBox(height: 16),
      // Help: report an issue (#126); the same as the top bar button.
      OutlinedButton.icon(
          icon: const Icon(Icons.feedback_outlined),
          label: const Text('Report an issue'),
          onPressed: () => openIssueReport(context, screenName: 'Settings')),
      const SizedBox(height: 8),
      OutlinedButton(
          onPressed: () async {
            await widget.auth.logout();
            widget.onLogout();
          },
          child: Text(widget.config.username.isEmpty ? 'Sign out' : 'Sign out (${widget.config.username})')),
    ]);
  }
}

// ------------------------------------------------------------------------------------------------ location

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

// ECEF of a GPS fix (exposed for callers that query maps by position).
List<double> ecefOf(Position p) => ecefFromGeodetic(p.latitude, p.longitude, p.altitude);
