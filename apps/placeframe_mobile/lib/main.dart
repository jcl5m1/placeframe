import 'dart:math' as math;
import 'dart:async';
import 'dart:io';

import 'package:geolocator/geolocator.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'age_signal.dart';
import 'api.dart';
import 'ar_frames.dart';
import 'auth.dart';
import 'capture.dart';
import 'config.dart';
import 'consent.dart';
import 'device_tests.dart';
import 'devices_screen.dart';
import 'floorplan.dart';
import 'guidance.dart';
import 'geo.dart';
import 'import_queue.dart';
import 'import_speech.dart';
import 'issue_report.dart';
import 'localization.dart';
import 'login_screen.dart';
import 'camera_import.dart';
import 'capture_status.dart';
import 'capture_upload.dart';
import 'capture_view.dart';
import 'map_picker.dart';
import 'navigate.dart';
import 'poi.dart';
import 'poi_view.dart';
import 'region_block.dart';
import 'sim.dart';
import 'test_guide.dart';
import 'tests_card.dart';
import 'top_down.dart';
import 'uploads_screen.dart';
import 'voice_cloud.dart';
import 'voice_command.dart';
import 'voice_llm.dart';
import 'walk_replay.dart';

VoiceAssets? voiceAssets;

// The one-time notice before the first cloud request (VoiceNotice): on, unless the build says
// --dart-define=PF_VOICE_NOTICE=false.
const voiceNoticeOn = bool.fromEnvironment('PF_VOICE_NOTICE', defaultValue: true);

const _consentInSim = bool.fromEnvironment('PF_SIM_CONSENT');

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
  // The recording upload queue (lib/import_queue.dart): the queue and the upload job are native and run in the
  // background; here the app reads the state.
  if (Platform.isAndroid) {
    final queue = ImportQueue();
    try {
      await queue.start();
      ImportQueue.instance = queue;
    } catch (e) {
      debugPrint('PF: upload queue not available: $e');
    }
  }
  if (Sim.enabled) Sim.listen(config.serverUrl); // emulator tests (lib/sim.dart): commands from the test server
  // Voice understanding (#561): the tool list and the prompt version, sent with each request to a model back end.
  try {
    voiceAssets = VoiceAssets.fromText(toolsJson: await rootBundle.loadString('assets/voice/tools.json'),
        promptJson: await rootBundle.loadString('assets/voice/prompt.json'));
  } catch (e) {
    debugPrint('PF: voice assets not loaded: $e'); // then the string matcher only
  }
  final api = PlaceframeApi(config, auth);
  // The consent confirmations (lib/consent.dart): kept on the phone, and sent to the server for the audit. Emulator
  // test builds (PF_SIM) leave them out, so the scripted tests are not stopped by a dialog; PF_SIM_CONSENT=true keeps
  // them in.
  if (!Sim.enabled || _consentInSim) {
    final consents = ConsentStore(await SharedPreferences.getInstance(),
        user: () => config.username,
        send: (r) => auth.loggedIn ? api.postConsent(r) : Future.error('not signed in'),
        appVersion: IssueReporter.version);
    ConsentStore.instance = consents;
    ConsentGate.instance = ConsentGate(store: consents, contributeDefault: api.contributeDefault);
    if (auth.loggedIn) unawaited(consents.flush());
  }
  runApp(PlaceframeApp(config: config, auth: auth, api: api));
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
  // Localization is app-level state (task #304): it starts after sign-in and keeps running across tabs, pages and
  // dialogs.
  late final _session = LocalizationSession(config: widget.config, api: widget.api);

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
    if (widget.auth.loggedIn) {
      _session.begin();
      AgeSignal.report(widget.api); // the adults-only rule (#610): at most once in 30 days
    }
    _wireConsent();
    // The app's voice for the upload queue: uploaded, map ready, problems, and the sign-in line.
    final queue = ImportQueue.instance;
    if (queue != null) {
      _importSpeech = ImportSpeech(queue, (text, key) => _sayImport(_session, text, key))
        ..start();
    }
  }

  ImportSpeech? _importSpeech;

  // The consent confirmations speak with the app's voice and listen with its microphone (lib/consent.dart). The
  // navigation safety confirmation comes before the first directions of each day, also for a spoken destination.
  void _wireConsent() {
    final gate = ConsentGate.instance;
    if (gate == null) return;
    final sp = _session.nav.speaker;
    gate
      ..say = ((text) => sp.say(Cue(sp.now, CueKind.info, text, priority: 3, key: 'ask')))
      ..ask = ((question) async {
        try {
          return await sp.ask(Cue(sp.now, CueKind.info, question, priority: 3, key: 'ask'),
              prompt: ConsentText.voicePrompt, feedback: false);
        } catch (_) {
          return null; // no speech recognition: the buttons
        }
      });
    _session.nav.beforeDirections = () async {
      final context = _navigator.currentState?.overlay?.context;
      if (context == null) return false;
      return gate.navigationSafety(context);
    };
  }

  // Terms and Privacy, and age 18 or older (lib/consent.dart): after the sign-in, and again for a new Terms version.
  bool get _termsNeeded => !(ConsentStore.instance?.termsAccepted ?? true);

  @override
  void dispose() {
    _importSpeech?.dispose();
    _session.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Placeframe',
      navigatorKey: _navigator,
      // The app's screen as a picture for issue reports (IssueReporter.screenshot).
      // The test guide's bar (#236) is part of the app's frame, so it stays on top of every page.
      // A 451 answer from the server (#625, region_block.dart): the region message in place of every screen.
      builder: (context, child) => ValueListenableBuilder<bool>(
          valueListenable: regionBlocked,
          builder: (context, blocked, _) => blocked
              ? const RegionBlockedScreen()
              : RepaintBoundary(key: IssueReporter.boundaryKey, child: TestGuideFrame(child: child))),
      theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF4CC2FF), brightness: Brightness.dark)),
      home: !widget.auth.loggedIn
          ? LoginScreen(
              config: widget.config,
              auth: widget.auth,
              onLoggedIn: () {
                setState(() {});
                _session.begin();
                AgeSignal.report(widget.api, force: true); // the adults-only rule (#610): at each sign-in
              })
          : _termsNeeded
              ? TermsScreen(
                  store: ConsentStore.instance!,
                  openLink: openLink,
                  onAccepted: () => setState(() {}),
                  onSignOut: () async {
                    _session.stop(byUser: false);
                    await widget.auth.logout();
                    setState(() {});
                  })
              : Scaffold(
              // Nothing in the top bar but Report an issue (task #304): Stop localizing is at the bottom of the tab.
              appBar: AppBar(title: Text(['Localize', 'Capture', 'Settings'][_tab]), actions: const [ReportIssueButton()]),
              body: IndexedStack(index: _tab, children: [
                LocalizeScreen(session: _session),
                CaptureScreen(
                    config: widget.config,
                    api: widget.api,
                    session: _session,
                    onOpenMap: (id) async {
                      setState(() => _tab = 0);
                      await _session.loadMaps();
                      await _session.select({id});
                    }),
                SettingsScreen(
                    config: widget.config,
                    auth: widget.auth,
                    session: _session,
                    onLogout: () {
                      _session.stop(byUser: false);
                      setState(() {});
                    }),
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

// The sign-in screen is in lib/login_screen.dart.

// ------------------------------------------------------------------------------------------------ localize

// The Localize tab: a view of the app's LocalizationSession (lib/localization.dart), which runs whether or not this
// tab is shown. Voice first (tasks #285, #318), from the top: does a work item need the user, the tracking status
// and the directions state, one big microphone button for every spoken request, the big buttons "Where am I?",
// "Get directions" (or "Stop directions"), "Add a point" and "List points"; then the Debug section (top-down map,
// walk replay, map layers, map choice, statistics) and at the very bottom "Stop localizing" (task #304: an unusual
// request, so out of the way). Every control is a labelled button of at least 48 dp.
class LocalizeScreen extends StatefulWidget {
  const LocalizeScreen({super.key, required this.session});
  final LocalizationSession session;

  @override
  State<LocalizeScreen> createState() => _LocalizeScreenState();
}

class _LocalizeScreenState extends State<LocalizeScreen> {
  late final _commands = VoiceCommands(
      nav: widget.session.nav,
      pois: widget.session.pois,
      pairDevice: (context) => Navigator.of(context)
          .push(MaterialPageRoute<void>(builder: (_) => PairDeviceScreen(env: DevicesEnv.of(widget.session)))),
      importFromCamera: ImportQueue.instance == null ? null : (context) => openImportFromCamera(context, widget.session),
      importStatus: ImportQueue.instance == null ? null : (context) => openImportStatus(context, widget.session),
      currentMap: () => widget.session.maps.where((m) => m.id == widget.session.nav.mapId).firstOrNull,
      // Voice understanding (#562, #566): the cloud model through the map-updater by default; Settings can turn it
      // off. The on-device model (#573) is the fallback when it is built.
      assets: voiceAssets,
      policy: () => VoicePolicy.parse(widget.session.config.voiceUnderstanding),
      backend: CloudBackend(
          endpoint: () {
            final base = widget.session.config.mapperUrl;
            return base.isEmpty ? null : Uri.parse('$base/voice/route');
          },
          headers: widget.session.api.authHeaders),
      notice: VoiceNotice(
          given: () => widget.session.config.voiceNoticeGiven,
          setGiven: () => widget.session.config.voiceNoticeGiven = true,
          enabled: voiceNoticeOn && !Sim.enabled));

  @override
  Widget build(BuildContext context) {
    final s = widget.session;
    final theme = Theme.of(context);
    // A plain scroll view, not a lazy list: every control is in the accessibility tree, also the ones below the
    // screen (TalkBack and the emulator tests find "Stop localizing" without scrolling first).
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
      child: ListenableBuilder(
        listenable: s,
        builder: (context, _) => SafeArea(
          top: false,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            // First: does a work item need the user now (#281)?
            const TestsCard(),
            const SizedBox(height: 8),
            _TrackingStatus(session: s),
            NavigationStatus(nav: s.nav),
            const SizedBox(height: 12),
            VoiceCommandButton(commands: _commands),
            const SizedBox(height: 12),
            NavigationButtons(nav: s.nav),
            const SizedBox(height: 12),
            PoiPanel(actions: s.pois),
            const SizedBox(height: 24),
            const Divider(),
            Semantics(header: true, child: Text('Debug', style: theme.textTheme.headlineSmall)),
            const SizedBox(height: 8),
            _LiveView(session: s),
            const SizedBox(height: 8),
            _MapChoice(session: s),
            const SizedBox(height: 8),
            _Details(session: s),
            const SizedBox(height: 24),
            Semantics(
              hint: s.running ? 'Stops the camera tracking and the spoken directions' : 'Starts the camera tracking',
              child: SizedBox(
                height: 56,
                child: s.running
                    ? OutlinedButton.icon(
                        onPressed: () => s.stop(),
                        icon: const Icon(Icons.stop),
                        label: const Text('Stop localizing'),
                      )
                    : FilledButton.icon(
                        onPressed: s.suspended ? null : s.startByUser,
                        icon: const Icon(Icons.play_arrow),
                        label: const Text('Start localizing'),
                      ),
              ),
            ),
            if (!s.running && s.status != null)
              Padding(padding: const EdgeInsets.only(top: 6), child: Text(s.status!, style: theme.textTheme.bodySmall)),
          ]),
        ),
      ),
    );
  }
}

// The tracking status (10 Hz), just below the work items: green while localized, amber with "Odometry only" while
// no frame agrees with the map (task #319).
class _TrackingStatus extends StatelessWidget {
  const _TrackingStatus({required this.session});
  final LocalizationSession session;

  @override
  Widget build(BuildContext context) {
    final s = session;
    final theme = Theme.of(context);
    return ValueListenableBuilder<int>(
      valueListenable: s.live,
      builder: (context, _, _) {
        final status = s.running ? (s.statusLine ?? '') : (s.status ?? 'Not localizing');
        final color = s.confidentAlignment == null
            ? (status == 'Error' ? Colors.redAccent : null)
            : s.odometryOnly
                ? Colors.amber
                : Colors.greenAccent;
        // One label for TalkBack and VoiceOver: what the line is, then its text.
        return Semantics(
          label: 'Localization status: $status',
          excludeSemantics: true,
          child: Text(status, style: theme.textTheme.titleLarge?.copyWith(color: color)),
        );
      },
    );
  }
}

// The debug parts that change with every pose (10 Hz): map pose, top-down view, walk replay, layers.
class _LiveView extends StatelessWidget {
  const _LiveView({required this.session});
  final LocalizationSession session;

  @override
  Widget build(BuildContext context) {
    final s = session;
    final theme = Theme.of(context);
    String v3(List<double> v) => v.map((x) => x.toStringAsFixed(2)).join(', ');
    return ValueListenableBuilder<int>(
      valueListenable: s.live,
      builder: (context, _, _) {
        final pose = s.lastPose, align = s.confidentAlignment;
        final mapPose = align == null || pose == null ? null : align.inverse() * pose.worldFromCamera;
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(mapPose == null
              ? 'Map pose: -'
              : 'Map pose: ${v3(mapPose.t)} m · heading ${_heading(mapPose).toStringAsFixed(0)}°',
              style: const TextStyle(fontFamily: 'monospace', fontSize: 15)),
          const SizedBox(height: 8),
          TopDownView(model: s.view, revision: s.viewRevision, onSelectTime: (t) {
            s.view.playTime = t; // a selected walk point: the map around the walk height there
            s.replayMoved();
          }),
          WalkPlayer(model: s.view, onChanged: s.replayMoved),
          Text('Blue: path (AR odometry) · green: frames that agreed with the place · grey: map points · '
              'all within ±1 m of the phone height',
              style: theme.textTheme.bodySmall),
          if (s.view.floorPlan != null) ...[
            Text('Floor plan: white walls · green floor (yellow: passages) · orange rooms and stairs · '
                'violet objects · × hazards',
                style: theme.textTheme.bodySmall),
            Wrap(spacing: 6, children: [
              for (final l in FloorPlanLayer.values)
                FilterChip(
                  label: Text(l.label),
                  selected: s.view.layers.contains(l),
                  onSelected: (on) => s.toggleLayer(l, on),
                ),
            ]),
          ],
        ]);
      },
    );
  }

  // Compass-style heading of the camera's view direction in the map's horizontal plane (map x/z, degrees).
  static double _heading(Pose mapFromCamera) {
    final r = mapFromCamera.rotationMatrix;
    return (math.atan2(r[2], r[8]) * 180 / math.pi) % 360;
  }
}

// Which maps to search: nearby (GPS) or all, and the map picker. A different choice starts localization again
// with the new maps.
class _MapChoice extends StatelessWidget {
  const _MapChoice({required this.session});
  final LocalizationSession session;

  @override
  Widget build(BuildContext context) {
    final s = session;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(
          child: SegmentedButton<bool>(
            segments: const [ButtonSegment(value: true, label: Text('Nearby (GPS)')), ButtonSegment(value: false, label: Text('All maps'))],
            selected: {s.nearby},
            onSelectionChanged: s.loadingMaps ? null : (v) => s.setNearby(v.first),
          ),
        ),
        IconButton(onPressed: s.loadingMaps ? null : s.loadMaps, tooltip: 'Reload the maps', icon: const Icon(Icons.refresh)),
      ]),
      if (s.nearby && s.fix != null)
        Text('GPS ${s.fix!.latitude.toStringAsFixed(5)}, ${s.fix!.longitude.toStringAsFixed(5)} '
            '± ${s.fix!.accuracy.round()} m · radius ${s.config.mapRadiusMeters.round()} m'),
      if (s.loadingMaps) const LinearProgressIndicator(),
      if (!s.loadingMaps && s.maps.isEmpty)
        const Padding(padding: EdgeInsets.all(8), child: Text('No maps found. Try “All maps”: maps without a GPS placement are not found by location.')),
      if (s.maps.isNotEmpty) ...[
        const SizedBox(height: 8),
        MapPicker(maps: s.maps, selected: s.selected, enabled: !s.loadingMaps, onChanged: s.select),
        for (final m in s.maps.where((m) => s.selected.contains(m.id)))
          Padding(
            padding: const EdgeInsets.only(top: 4, left: 4),
            child: Text('${m.folder.isEmpty ? '' : '${m.folder} / '}${m.name} · ${MapPicker.created(m)}${m.active ? '' : ' · inactive'}',
                style: Theme.of(context).textTheme.bodySmall),
          ),
      ],
    ]);
  }
}

// Numbers for checking the localization (10 Hz).
class _Details extends StatelessWidget {
  const _Details({required this.session});
  final LocalizationSession session;

  @override
  Widget build(BuildContext context) {
    final s = session;
    String mapName(String id) => s.maps.where((m) => m.id == id).map((m) => m.name).firstOrNull ?? id.substring(0, 8);
    String age(DateTime? t) => t == null ? '-' : '${DateTime.now().difference(t).inSeconds} s ago';
    String v3(List<double> v) => v.map((x) => x.toStringAsFixed(2)).join(', ');
    return ValueListenableBuilder<int>(
      valueListenable: s.live,
      builder: (context, _, _) {
        final pose = s.lastPose, tr = s.tracked;
        final searching = tr?.mapId != null
            ? mapName(tr!.mapId!)
            : s.selected.length == 1
                ? 'searching ${mapName(s.selected.first)}'
                : 'searching ${s.selected.length} maps';
        final rows = <(String, String)>[
          ('Map', s.running ? searching : '-'),
          ('Tracking', '${pose?.tracking ?? '-'} · ${s.poses} poses · path ${s.view.pathLength.toStringAsFixed(1)} m'),
          ('Odometry', pose == null ? '-' : v3(pose.worldFromCamera.t)),
          ('Probability', tr == null ? '-' : '${(100 * tr.probability).toStringAsFixed(1)}% this is the right place'
              ' · ±${tr.sigmaM?.toStringAsFixed(2) ?? '-'} m · ${tr.fixes} fixes'),
          ('Places tracked', tr == null ? '-' : '${tr.hypotheses} · elsewhere ${(100 * tr.unknown).toStringAsFixed(0)}%'),
          ('Query rate', s.trackingMode ? 'tracking: every ${LocalizationSession.trackingIntervalSeconds.round()} s (odometry carries the pose)'
              : 'searching: every frame'),
          ('Frames', '${s.successes} agreed / ${s.attempts} sent'
              '${s.attempts > 0 ? ' (${(100 * s.successes / s.attempts).round()}%)' : ''} · ${s.inFlight ? 'request in flight' : 'idle'}'),
          ('Last frame', tr == null ? '-' : '${tr.frameCandidates} candidate poses · ${tr.frameAgreed ? 'one agreed' : 'none agreed'}'),
          ('Localization conf.', tr?.frameConfidence == null ? '-'
              : '${(100 * tr!.frameConfidence!).toStringAsFixed(0)}% · ${tr.frameInliers} inliers · ${tr.frameSource}'),
          ('Last request', '${s.lastOrientation ?? '-'} · ${s.lastBytes == null ? '-' : '${(s.lastBytes! / 1024).round()} KB'}'
              ' · ${s.lastLatencyMs ?? '-'} ms'),
          ('Last agreed', '${tr?.mapId == null ? '-' : mapName(tr!.mapId!)} · ${age(s.lastLocalizedAt)}'),
          ('Map points', s.view.mapPointCount > 0 ? '${s.view.mapPointCount} within ±1 m of the phone' : 'once localized'),
          ('Running', s.running ? age(s.startedAt).replaceAll(' ago', '') : 'stopped'),
        ];
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Table(columnWidths: const {0: IntrinsicColumnWidth()}, children: [
            for (final (k, v) in rows)
              TableRow(children: [
                Padding(padding: const EdgeInsets.only(right: 12, bottom: 3), child: Text(k, style: const TextStyle(color: Colors.white60))),
                Text(v),
              ]),
          ]),
          const SizedBox(height: 8),
          for (final line in s.log)
            Text(line, style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white70)),
        ]);
      },
    );
  }
}

// ------------------------------------------------------------------------------------------------ capture

class CaptureScreen extends StatefulWidget {
  const CaptureScreen(
      {super.key, required this.config, required this.api, required this.session, this.onOpenMap, this.sync, this.unmetered});
  final Config config;
  final PlaceframeApi api;
  final LocalizationSession session; // pauses while a capture is recorded: both need the AR session
  // "Open map" of a capture whose map is served: localize with that map (the app selects it and shows Localize).
  final void Function(String mapId)? onOpenMap;
  final CaptureSync? sync; // for the tests
  final Future<bool> Function()? unmetered; // for the tests (default: the phone's network, Wi-Fi only)

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

// The Capture tab (#718, #719, #728): record a capture, then it uploads by itself on Wi-Fi with the map-updater's
// upload API (as the web upload page); the server picks the map by the capture's GPS (the user's nearest map, else a
// new map), builds, publishes and serves it. Each capture shows two bars (upload, processing) that change by
// themselves: the screen asks for the status every second while it is shown. No map choice, no Create map step.
class _CaptureScreenState extends State<CaptureScreen> {
  final _name = TextEditingController();
  final _notes = TextEditingController();
  CaptureSession? _session;
  StreamSubscription<ArFrame>? _frames;
  StreamSubscription<Position>? _gps;
  Position? _fix;
  String _tracking = '-';
  DateTime? _startedAt;
  List<LocalCapture> _captures = [];
  String? _message;
  final Set<String> _busy = {}; // captures that upload now
  final Map<String, UploadProgress> _uploads = {}; // the uploads in progress, by capture id
  final Map<String, DateTime> _retryAt = {}; // an upload that failed starts again by itself after this time
  String? _pollError; // the last status request failed
  Timer? _ticker;
  // Live view while recording.
  CaptureTrack _track = CaptureTrack();
  StreamSubscription<ArPose>? _poseSub;
  Pose? _lastPose;
  String _trackingReason = '';
  late final CaptureSync _sync = widget.sync ?? CaptureSync(widget.api);

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _name.dispose();
    _notes.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    _captures = await LocalCapture.all();
    if (mounted) setState(() {});
  }

  Future<void> _record() async {
    if (!await cameraAllowed()) return setState(() => _message = 'Camera permission is needed');
    final session = await CaptureSession.start();
    await widget.session.suspend();
    try {
      await ArFrames.start(intervalSeconds: widget.config.captureIntervalSeconds);
    } catch (e) {
      await widget.session.resume();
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
    debugPrint('PF: capture started ${session.id}');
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
    await widget.session.resume();
    LocalCapture? saved;
    try {
      final tar = await session.finish(widget.config.captureIntervalSeconds);
      final name = _name.text.trim().isEmpty ? 'phone capture ${session.id}' : _name.text.trim();
      saved = LocalCapture({
        'id': session.id,
        'name': name,
        'recorded_at': _startedAt!.toUtc().toIso8601String(),
        'frames': session.frames,
        'tar': tar.path,
        'tar_bytes': await tar.length(),
        'has_location': await File('${session.dir.path}/location.json').exists(),
        'distance_m': _track.distance,
        'notes': _notes.text.trim(),
        'status': 'recorded',
      });
      await saved.save();
      await session.dir.delete(recursive: true); // the tar holds everything
      _notes.clear();
      _message = 'Recorded ${session.frames} frames';
    } catch (e) {
      _message = '$e';
      debugPrint('PF: capture ${session.id} not saved: $e');
    }
    await _reload();
    // The upload starts by itself (after the daily upload consent).
    final c = _captures.where((c) => c.id == saved?.id).firstOrNull;
    if (c != null) await _upload(c);
  }

  // Asks for the daily upload consent (Wi-Fi only), then uploads [c]. The poll starts it again by itself after an
  // interruption (no Wi-Fi, a network error, the app closed).
  Future<void> _upload(LocalCapture c) async {
    final gate = ConsentGate.instance;
    if (gate != null && !await gate.upload(context, wifiOnly: true)) return;
    c.json['upload_wanted'] = true;
    await c.save();
    await _send(c);
  }

  Future<void> _send(LocalCapture c) async {
    if (_busy.contains(c.id) || c.uploaded) return;
    if (!await (widget.unmetered ?? unmeteredNetwork)()) {
      if (c.status != 'waiting for Wi-Fi') {
        c.json['status'] = 'waiting for Wi-Fi';
        await c.save();
      }
      if (mounted) setState(() {});
      return;
    }
    final up = UploadProgress((c.json['tar_bytes'] as num?)?.toInt() ?? 0);
    setState(() {
      _busy.add(c.id);
      _uploads[c.id] = up;
    });
    var shownAt = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      c.json['status'] = 'uploading';
      await c.save();
      await CaptureUploader(widget.api).upload(File(c.json['tar'] as String), c.id,
          notes: c.notes,
          name: c.name,
          sha256: c.json['tar_sha256'] as String?,
          onStart: (id, sha) {
            c.json['upload_id'] = id;
            c.json['tar_sha256'] = sha;
            c.save();
          },
          onProgress: (sent, total) {
            up
              ..sentAtStart ??= sent
              ..sent = sent
              ..total = total;
            // The upload bar moves 5 times a second at most.
            final now = DateTime.now();
            if (mounted && (sent >= total || now.difference(shownAt) > const Duration(milliseconds: 200))) {
              shownAt = now;
              setState(() {});
            }
          });
      c.json['sent_complete'] = true; // the storage has all bytes; the server seals the upload in a few seconds
      c.json['up'] = {...?(c.json['up'] as Map<String, dynamic>?), 'state': 'verifying', 'offset': c.json['tar_bytes'], 'size': c.json['tar_bytes']};
      c.json['status'] = 'uploaded';
      _retryAt.remove(c.id);
    } catch (e) {
      c.json['status'] = 'upload failed: $e';
      _retryAt[c.id] = DateTime.now().add(const Duration(seconds: 30));
      debugPrint('PF: capture ${c.id}: upload failed: $e');
    } finally {
      await c.save();
      _busy.remove(c.id);
      _uploads.remove(c.id);
      if (mounted) setState(() {});
    }
  }

  // Every second while the Capture tab is shown (StatusPoller): the status of the uploaded captures, the uploads that
  // must start again, and the automatic delete of served captures when that setting is on.
  Future<void> _pollStatus() async {
    final now = DateTime.now();
    for (final c in _captures.where((c) =>
        c.json['upload_wanted'] == true && !c.uploaded && !_busy.contains(c.id) && !now.isBefore(_retryAt[c.id] ?? now))) {
      unawaited(_send(c));
    }
    try {
      final deleted = await _sync.poll(_captures, autoDelete: widget.config.autoDeleteServedCaptures, skip: _busy);
      _pollError = null;
      if (deleted.isNotEmpty) {
        _message = 'Deleted from the phone (map served): ${deleted.join(', ')}';
        await _reload();
      }
    } catch (e) {
      _pollError = 'Status not updated: $e';
    }
    if (mounted) setState(() {});
  }

  Future<void> _editNotes(LocalCapture c) async {
    final text = await showDialog<String>(context: context, builder: (_) => NotesDialog(initial: c.notes));
    if (text == null) return;
    await _sync.setNotes(c, text);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final s = _session;
    return StatusPoller(
        onTick: _pollStatus,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          // "Import from camera" is hidden until the cable transfer works (#719): showCameraImport.
          if (showCameraImport && ImportQueue.instance != null && s == null) ...[
            Semantics(
                label: 'Import from camera',
                hint: 'Copies recordings from an Insta360 camera and uploads them',
                button: true,
                excludeSemantics: true,
                onTap: () => openImportFromCamera(context, widget.session),
                child: FilledButton.icon(
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(88)),
                    icon: const Icon(Icons.camera_alt_outlined),
                    label: const Text('Import from camera'),
                    onPressed: () => openImportFromCamera(context, widget.session))),
            const SizedBox(height: 16),
          ],
          TextField(
              controller: _name, enabled: s == null, decoration: const InputDecoration(labelText: 'Capture name (optional)')),
          const SizedBox(height: 8),
          TextField(
            key: const Key('capture-notes'),
            controller: _notes,
            maxLength: 500,
            minLines: 1,
            maxLines: 3,
            decoration: const InputDecoration(
                labelText: 'Notes (optional)', hintText: 'For example: the place, the floor, what you walked'),
          ),
          Text('The map is chosen by the capture’s GPS: your nearest map, else a new map. Uploads use Wi-Fi only.',
              style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: s != null ? _stopRecording : _record,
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
              child: ClipRect(
                  child: CustomPaint(
                      painter: CaptureTopDown(_track, _lastPose, _track.path.length * 100000 + _track.landmarks.length))),
            ),
            const Text('Walk slowly; keep the phone steady and the scene textured.'),
          ],
          if (_message != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_message!)),
          const Divider(height: 32),
          Text('Captures on this device', style: Theme.of(context).textTheme.titleSmall),
          CheckboxListTile(
            key: const Key('auto-delete'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: widget.config.autoDeleteServedCaptures,
            onChanged: (v) => setState(() => widget.config.autoDeleteServedCaptures = v ?? false),
            title: const Text('Auto-delete after the map is served'),
            subtitle: const Text('Deletes a capture from this phone when its map is ready for localization.'),
          ),
          if (_pollError != null)
            Text(_pollError!, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Colors.orange)),
          for (final c in _captures) _card(context, c),
        ]));
  }

  Widget _card(BuildContext context, LocalCapture c) {
    final up = c.json['up'] as Map<String, dynamic>?;
    final mapId = (up?['map_id'] ?? c.json['map_id']) as String?;
    final served = isServed(up);
    final small = Theme.of(context).textTheme.bodySmall;
    return Card(
      key: Key('capture-${c.id}'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 4, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Expanded(child: Text(c.name, style: Theme.of(context).textTheme.titleMedium)),
            if (c.safeToDelete)
              const Padding(
                padding: EdgeInsets.only(left: 8),
                child: Chip(
                    key: Key('safe-to-delete'),
                    avatar: Icon(Icons.check_circle, color: Colors.green, size: 18),
                    label: Text('Safe to delete'),
                    visualDensity: VisualDensity.compact),
              ),
            PopupMenuButton<String>(
              onSelected: (a) async {
                if (a == 'upload') await _upload(c);
                if (a == 'notes') await _editNotes(c);
                if (a == 'open' && mapId != null) widget.onOpenMap?.call(mapId);
                if (a == 'delete') {
                  await CaptureSession.delete(c.id);
                  await _reload();
                }
              },
              itemBuilder: (_) => [
                if (!c.uploaded && !_busy.contains(c.id) && c.json['reconstruction_id'] == null && c.json['merge_job'] == null)
                  PopupMenuItem(value: 'upload', child: Text(c.json['upload_id'] != null ? 'Continue the upload' : 'Upload')),
                const PopupMenuItem(value: 'notes', child: Text('Notes…')),
                if (served && mapId != null && widget.onOpenMap != null) const PopupMenuItem(value: 'open', child: Text('Open map')),
                if (!_busy.contains(c.id)) const PopupMenuItem(value: 'delete', child: Text('Delete from device')),
              ],
            ),
          ]),
          Padding(
            padding: const EdgeInsets.only(right: 12, bottom: 8),
            child: Text(
                '${c.json['frames']} frames · ${((c.json['tar_bytes'] as num) / 1e6).toStringAsFixed(1)} MB'
                '${c.json['has_location'] == true ? ' · GPS' : ' · no GPS'}'
                '${c.notes.isNotEmpty ? '\nNotes: ${c.notes}' : ''}',
                style: small),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: CaptureProgressBars(state: captureProgress(c.json, _uploads[c.id])),
          ),
          if (served && mapId != null && widget.onOpenMap != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                  key: const Key('open-map'),
                  onPressed: () => widget.onOpenMap!(mapId),
                  icon: const Icon(Icons.map_outlined),
                  label: const Text('Open map')),
            ),
        ]),
      ),
    );
  }
}

// Notes of a capture, also after the capture and after the upload (they go to the upload record; the web upload page
// shows them).
class NotesDialog extends StatefulWidget {
  const NotesDialog({super.key, required this.initial});
  final String initial;

  @override
  State<NotesDialog> createState() => _NotesDialogState();
}

class _NotesDialogState extends State<NotesDialog> {
  late final _text = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Notes'),
        content: TextField(
            key: const Key('notes-field'),
            controller: _text,
            autofocus: true,
            maxLength: 500,
            minLines: 2,
            maxLines: 5,
            decoration: const InputDecoration(hintText: 'Your comments about this recording')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, _text.text), child: const Text('Save')),
        ],
      );
}

// ------------------------------------------------------------------------------------------------ settings

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.config, required this.auth, required this.onLogout, this.session});
  final Config config;
  final Auth auth;
  final LocalizationSession? session; // for Devices (#362): the app's voice and the maps in use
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
      // Paired devices and Pair a device (#362).
      if (widget.session != null) ...[
        FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(88)),
            icon: const Icon(Icons.devices_other),
            label: const Text('Linked Devices'),
            onPressed: () => Navigator.of(context)
                .push(MaterialPageRoute<void>(builder: (_) => DevicesScreen(env: DevicesEnv.of(widget.session!))))),
        const SizedBox(height: 12),
      ],
      // The recordings that upload to Placeframe in the background (lib/import_queue.dart).
      if (ImportQueue.instance != null && widget.session != null) ...[
        FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(88)),
            icon: const Icon(Icons.cloud_upload_outlined),
            label: const Text('Uploads'),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => UploadsScreen(env: uploadsEnv(widget.session!))))),
        const SizedBox(height: 12),
      ],
      // The consent confirmations (lib/consent.dart): Always accept can be turned off here.
      if (ConsentStore.instance != null) ...[
        ConsentSettings(
            store: ConsentStore.instance!,
            openLink: openLink,
            // The consent to the Insta360 SDK (#516): only in a build with the SDK.
            sdkConsent: ImportQueue.instance == null ? null : () => CameraImport(ImportQueue.instance!).sdkConsent(),
            withdrawSdk: ImportQueue.instance == null ? null : () => CameraImport(ImportQueue.instance!).setSdkConsent(false)),
        const SizedBox(height: 12),
      ],
      // Microphone first in Report an issue (#317): the microphone opens with the form, sent when the speech ends.
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        value: c.feedbackMicFirst,
        onChanged: (v) => setState(() => c.feedbackMicFirst = v),
        title: const Text('Microphone first in Report an issue'),
        subtitle: const Text('The microphone opens when the report form opens. The report is sent 5 seconds after '
            'you stop speaking; tap Edit or Cancel before that.'),
      ),
      // Verbose speech (lib/speech_level.dart): all the voice-over, for blind and low-vision users who want it.
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        value: c.verboseSpeech,
        onChanged: (v) => setState(() => c.verboseSpeech = v),
        title: const Text('Verbose speech'),
        subtitle: const Text('Off: the app says only what you need: directions, corrections, where you are, answers '
            'and errors. On: it also says each tracking change and how sure it is, "On route" while you walk, each work '
            'item step, and confirmations of buttons.'),
      ),
      // Voice understanding (#562, #566): how the microphone button understands free speech.
      const SizedBox(height: 8),
      Semantics(header: true, child: Text('Voice understanding', style: Theme.of(context).textTheme.titleMedium)),
      SegmentedButton<String>(
        segments: const [
          ButtonSegment(value: 'cloud', label: Text('Cloud'), tooltip: 'A cloud language model, through the Placeframe server'),
          ButtonSegment(value: 'off', label: Text('Fixed commands'), tooltip: 'Only the fixed commands, on the phone'),
        ],
        selected: {c.voiceUnderstanding == 'off' ? 'off' : 'cloud'},
        onSelectionChanged: (v) => setState(() => c.voiceUnderstanding = v.first),
      ),
      Text(
          c.voiceUnderstanding == 'off'
              ? 'The microphone button understands the fixed commands (say help). Nothing is sent.'
              : 'The microphone button understands free speech. Your spoken request goes as text, with the place names '
                  'of this map, to the Placeframe server and a cloud language model. Audio, images and your position '
                  'are not sent. Without a connection: the fixed commands. A language model on the phone is not '
                  'available yet.',
          style: Theme.of(context).textTheme.bodySmall),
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
          '${LocalizationSession.trackingIntervalSeconds.round()} s while the localizations agree, and every frame again after a '
          'disagreement, an odometry jump or a change to "Odometry only" (then one frame at once).',
          style: Theme.of(context).textTheme.bodySmall),
      const SizedBox(height: 16),
      // Help: report an issue (#126); the same as the top bar button.
      OutlinedButton.icon(
          icon: const Icon(Icons.feedback_outlined),
          label: const Text('Report an issue'),
          onPressed: () => openIssueReport(context, screenName: 'Settings')),
      const SizedBox(height: 8),
      // Barge-in (user 11-29): speak to interrupt the app's questions, suggestions and "Where am I?".
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        value: c.bargeIn,
        onChanged: (v) => setState(() => c.bargeIn = v),
        title: const Text('Interrupt the app by speaking'),
        subtitle: const Text('The microphone listens only while the app asks a question, gives suggestions or says '
            'where you are. Only the sound level is used, on the phone; nothing is recorded or sent. A small battery '
            'cost while it listens.'),
      ),

      OutlinedButton(
          onPressed: () async {
            await widget.auth.logout();
            widget.onLogout();
          },
          child: Text(widget.config.username.isEmpty ? 'Sign out' : 'Sign out (${widget.config.username})')),
    ]);
  }
}

// ECEF of a GPS fix (exposed for callers that query maps by position).
List<double> ecefOf(Position p) => ecefFromGeodetic(p.latitude, p.longitude, p.altitude);

// ------------------------------------------------------------------------------------- import from camera

// [state]: a new state of the Import screen; it cancels the screen's older texts (importCue in import_speech.dart).
void _sayImport(LocalizationSession session, String text, String key, {bool state = false}) {
  final sp = session.nav.speaker;
  sp.say(importCue(sp.now, text, key, state: state));
}

// The notification permission. Android shows its dialog only on Android 13 and newer, and not after the user
// refused two times; the app says "Android now asks ..." only when the dialog will come.
const _notificationsRefusedKey = 'notifications_refused_for_good';
Future<bool> _notificationDialogComes() async {
  final granted = await Permission.notification.isGranted;
  if (granted) return false;
  int? sdk;
  try {
    if (Platform.isAndroid) sdk = (await DeviceInfoPlugin().androidInfo).version.sdkInt;
  } catch (_) {}
  final prefs = await SharedPreferences.getInstance();
  return notificationDialogComes(granted: granted, sdk: sdk, refusedForGood: prefs.getBool(_notificationsRefusedKey) ?? false);
}

Future<void> _askNotifications() async {
  final status = await Permission.notification.request();
  final prefs = await SharedPreferences.getInstance();
  if (status.isPermanentlyDenied) {
    await prefs.setBool(_notificationsRefusedKey, true);
  } else if (prefs.containsKey(_notificationsRefusedKey)) {
    await prefs.remove(_notificationsRefusedKey);
  }
}

UploadsEnv uploadsEnv(LocalizationSession session) => UploadsEnv(
    queue: ImportQueue.instance!,
    say: (text, key) => _sayImport(session, text, key),
    server: () => session.config.mapperUrl,
    user: () => session.config.username,
    maps: () => _allMaps(session),
    debug: kDebugMode,
    askNotifications: _askNotifications);

// All maps of the user, newest first: the map list of Change… in Import status.
Future<List<MapInfo>> _allMaps(LocalizationSession session) async {
  final maps = await session.api.maps();
  maps.sort((a, b) => b.createdAt.compareTo(a.createdAt));
  return maps;
}

// Import status: the recordings with the state of each one (the button, and the voice command "import status").
void openImportStatus(BuildContext context, LocalizationSession session) {
  Sim.event({'ev': 'import', 'step': 'status_open'});
  Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => UploadsScreen(env: uploadsEnv(session))));
}

// The fake camera of the tests: its address, when the build names one (--dart-define=PF_FAKE_CAMERA=http://...).
const _fakeCameraUrl = String.fromEnvironment('PF_FAKE_CAMERA');

// Import from camera (the button on the Capture tab, and the voice command "import from camera").
// Import from camera is hidden (the button) and refused (the voice command) until the cable transfer works (#719).
// The emulator tests build with --dart-define=PF_CAMERA_IMPORT=true (tool/sim_test/run_all.py).
const showCameraImport = bool.fromEnvironment('PF_CAMERA_IMPORT');

void openImportFromCamera(BuildContext context, LocalizationSession session) {
  if (!showCameraImport) {
    return _sayImport(session, 'Import from camera is turned off for now, until the cable transfer is fixed.', 'import');
  }
  final queue = ImportQueue.instance;
  if (queue == null) return _sayImport(session, 'Import from camera is not available on this device.', 'import');
  Sim.event({'ev': 'import', 'step': 'open'});
  final sp = session.nav.speaker;
  Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => ImportScreen(
              env: ImportEnv(
            camera: CameraImport(queue),
            // Each needed text of the screen is its new state: it cancels the screen's older texts.
            say: (text, key) => _sayImport(session, text, key, state: key == 'import'),
            sayAndWait: (text, key) =>
                sp.sayAndWait(importCue(sp.now, text, key, state: key == 'import'), timeout: sayTimeout(text)),
            server: () => session.config.mapperUrl,
            user: () => session.config.username,
            notificationsNeeded: _notificationDialogComes,
            askNotifications: _askNotifications,
            openStatus: (context) => openImportStatus(context, session),
            confirmUpload: ConsentGate.instance == null
                ? null
                : (context, {required wifiOnly}) => ConsentGate.instance!.upload(context, wifiOnly: wifiOnly),
            contributeDefault: session.api.contributeDefault,
            confirmSdk: (context) => Insta360SdkConsent.ask(context,
                openLink: openLink, say: ConsentGate.instance?.say, ask: ConsentGate.instance?.ask),
            testCamera: Sim.enabled || _fakeCameraUrl.isNotEmpty,
            sourceOptions: {
              if (_fakeCameraUrl.isNotEmpty) 'fake': {'url': _fakeCameraUrl},
              // The emulator test of the cable source: Android's folder picker opens at the test's folder.
              if (Sim.enabled)
                'saf': {'initial_uri': 'content://com.android.externalstorage.documents/document/primary%3ADownload%2Fpf_camera'},
            },
          ))));
}
