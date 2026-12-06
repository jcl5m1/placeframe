import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'ar_frames.dart';
import 'geo.dart';
import 'guidance.dart';
import 'import_queue.dart';
import 'test_guide.dart';

// Simulated AR input for the emulator tests (tool/sim_test): replaces the native ARCore session, which an emulator
// does not have. Only in debug builds made with --dart-define=PF_SIM=true; release and normal debug builds never
// use it. One exception: the release smoke test (tool/sim_test, test release_smoke) makes a release build with
// PF_SIM=true and PF_SIM_RELEASE=true, to start the code that R8 changed. That APK is only for the emulator.
//
// When localization starts (by itself after sign-in, or with "Start localizing") the app gets a scenario from the
// test server (GET <server>/sim/scenario, see tool/sim_test/sim_server.py) and plays it in real time:
//   track   a recorded phone walk (placeframe-insta360 research/spoken_directions/tracks.py): the odometry poses
//           at 10 Hz (interpolated from the 5 Hz of the track) and a camera frame at each recorded frame time. The
//           frame's image is the text "PFSIM <frame index>"; the test server answers POST /localize/track for it
//           with the server's recorded answer, after the recorded latency. So the app's own query logic, network
//           code and guidance run as on the phone, on the logged queries. With "hold" (the trip start), the walk
//           pauses there (the user stands, the latest frame is sent again every 2 s) until a route is set.
//   follow  a walker who follows the planned route at [speed] m/s once a route is set (re-routes too), from a
//           start point; odometry = map frame, the test server answers every frame with an identity alignment.
// The tests read the app's "PF:EV {json}" log lines (Sim.event: navigate.dart, voice.dart, here).
class Sim {
  static const enabled = (kDebugMode || bool.fromEnvironment('PF_SIM_RELEASE')) && bool.fromEnvironment('PF_SIM');

  static String serverUrl = '';
  // Set by the localization session: the floor plan and the route being followed (follow mode).
  static NavPlan? Function()? plan;
  static NavRoute? Function()? route;
  // Set by the localization session: the app's speech queue (Speaker.say), for the test command 'cue'.
  static void Function(Cue c)? say;

  static final _frames = StreamController<ArFrame>.broadcast();
  static final _poses = StreamController<ArPose>.broadcast();
  static Stream<ArFrame> get frames => _frames.stream;
  static Stream<ArPose> get poses => _poses.stream;
  static _Player? _player;

  static Future<void> start() async {
    await stop();
    final r = await http.get(Uri.parse('$serverUrl/sim/scenario'));
    if (r.statusCode != 200) throw StateError('sim scenario: HTTP ${r.statusCode}');
    final sc = jsonDecode(r.body) as Map<String, dynamic>;
    event({'ev': 'sim_start', 'mode': sc['mode'], 'name': sc['name']});
    _player = _Player(sc)..start();
  }

  static Future<void> stop() async {
    _player?.stop();
    _player = null;
  }

  // Test commands (GET <server>/sim/command, every 0.3 s): the tests press the app's controls through the
  // accessibility tree, as TalkBack does (uiautomator cannot read a screen that redraws at 10 Hz).
  //   {"op": "tap", "label": "Choose destination"}   the first control whose label starts with it (then: contains)
  //   {"op": "tap", "label": "Start import", "scroll": true}   not found: scrolls the list one step for the next try
  //   {"op": "labels", "match": "stop"}                logs the labels of the screen that contain match (all without)
  //   {"op": "transfer", "method": "queue", "args": {}}  a method of the recording transfer channel
  //   {"op": "make_file", "name": "VID_x.insv", "size": 9437184}  a test recording in the app's private storage
  //   {"op": "cue", "kind": "warning", "priority": 2, "key": "ev:hazard:sim", "text": "..."}  a cue for the speech
  //                                                    queue, as the guidance engine gives it (the hazard order test)
  static Timer? _commands;
  static SemanticsHandle? _semantics;

  static void listen(String server) {
    serverUrl = server;
    _semantics ??= SemanticsBinding.instance.ensureSemantics();
    _commands ??= Timer.periodic(const Duration(milliseconds: 300), (_) => _poll());
  }

  static bool _polling = false;
  static Future<void> _poll() async {
    if (_polling || serverUrl.isEmpty) return;
    _polling = true;
    try {
      final r = await http.get(Uri.parse('$serverUrl/sim/command')).timeout(const Duration(seconds: 5));
      if (r.statusCode == 200 && r.body.isNotEmpty) _run(jsonDecode(r.body) as Map<String, dynamic>);
    } catch (_) {
    } finally {
      _polling = false;
    }
  }

  static List<(SemanticsOwner, SemanticsNode)> _nodes() {
    final out = <(SemanticsOwner, SemanticsNode)>[];
    for (final view in RendererBinding.instance.renderViews) {
      final owner = view.owner?.semanticsOwner, root = owner?.rootSemanticsNode;
      if (owner == null || root == null) continue;
      void visit(SemanticsNode n) {
        if (n.isInvisible) return;
        out.add((owner, n));
        n.visitChildren((c) {
          visit(c);
          return true;
        });
      }
      visit(root);
    }
    return out;
  }

  // A semantics node's rectangle on the screen: its rect through the transforms of it and its parents (the root
  // transform scales logical pixels to screen pixels).
  static Rect _screenRect(SemanticsNode node) {
    var r = node.rect;
    for (SemanticsNode? n = node; n != null; n = n.parent) {
      final m = n.transform;
      if (m != null) r = MatrixUtils.transformRect(m, r);
    }
    return r;
  }

  static void _run(Map<String, dynamic> cmd) {
    final nodes = _nodes();
    String label(SemanticsNode n) => n.getSemanticsData().label.replaceAll('\n', ' ');
    switch (cmd['op']) {
      case 'labels':
        // 'match': only the labels that contain it (a whole screen can be longer than a logcat line).
        final match = (cmd['match'] as String?)?.toLowerCase() ?? '';
        event({'ev': 'labels', 'id': cmd['id'], 'labels': [
          for (final (_, n) in nodes)
            if (label(n).isNotEmpty && label(n).toLowerCase().contains(match))
              {'label': label(n), 'tap': n.getSemanticsData().hasAction(SemanticsAction.tap)}
        ]});
      case 'transfer':
        // A method of the recording transfer channel by name (enqueue, queue, pause, settings ...), with the answer
        // as an event: the tests add a file to the upload queue and read the queue this way.
        final q = ImportQueue.instance;
        if (q == null) {
          event({'ev': 'transfer', 'id': cmd['id'], 'method': cmd['method'], 'error': 'no queue'});
          break;
        }
        q.raw(cmd['method'] as String, (cmd['args'] as Map?)?.cast<String, dynamic>()).then(
            (v) => event({'ev': 'transfer', 'id': cmd['id'], 'method': cmd['method'], 'result': v}),
            onError: (Object e) => event({'ev': 'transfer', 'id': cmd['id'], 'method': cmd['method'], 'error': '$e'}));
      case 'make_file':
        // A release build has no run-as, so the test cannot put a file into the app's storage: the app makes it.
        // The bytes are a fixed pattern (byte i = (i * 31 + 7) mod 256, "ftyp" at 4), so the test knows the SHA-256.
        _makeFile(cmd['name'] as String, (cmd['size'] as num).toInt()).then(
            (path) => event({'ev': 'make_file', 'id': cmd['id'], 'path': path}),
            onError: (Object e) => event({'ev': 'make_file', 'id': cmd['id'], 'error': '$e'}));
      case 'cue':
        final say = Sim.say;
        event({'ev': 'sim_cue', 'id': cmd['id'], 'ok': say != null});
        say?.call(Cue(0, CueKind.values.byName(cmd['kind'] as String? ?? 'warning'), cmd['text'] as String,
            priority: (cmd['priority'] as num?)?.toInt() ?? 2, key: cmd['key'] as String? ?? 'ev:hazard:sim',
            haptic: Haptic.warning));
      case 'tap':
        final want = (cmd['label'] as String).toLowerCase();
        final taps = [for (final e in nodes) if (e.$2.getSemanticsData().hasAction(SemanticsAction.tap)) e];
        final hit = taps.where((e) => label(e.$2).toLowerCase().startsWith(want)).firstOrNull ??
            taps.where((e) => label(e.$2).toLowerCase().contains(want)).firstOrNull;
        // 'xy': the centre of the tapped control in screen pixels (the demo video marks the tap there).
        final c = hit == null ? null : _screenRect(hit.$2).center;
        // 'scroll': true and no such control: the list scrolls one step (as TalkBack's scroll gesture), so the next
        // try of the same tap can find a control that the list did not build yet. At the end of the list the
        // direction changes.
        var scrolled = false;
        if (hit == null && cmd['scroll'] == true) {
            bool can(SemanticsNode n, SemanticsAction a) => n.getSemanticsData().hasAction(a);
            final lists = [for (final e in nodes) if (can(e.$2, SemanticsAction.scrollUp) || can(e.$2, SemanticsAction.scrollDown)) e];
            if (lists.isNotEmpty) {
              final (owner, node) = lists.first;
              if (!can(node, SemanticsAction.scrollUp)) _scrollBack = true;
              if (!can(node, SemanticsAction.scrollDown)) _scrollBack = false;
              owner.performAction(node.id, _scrollBack ? SemanticsAction.scrollDown : SemanticsAction.scrollUp);
              scrolled = true;
            }
        }
        event({'ev': 'tap', 'id': cmd['id'], 'want': cmd['label'], 'label': hit == null ? null : label(hit.$2),
            if (c != null) 'xy': [c.dx, c.dy], if (scrolled) 'scrolled': true});
        if (hit != null) hit.$1.performAction(hit.$2.id, SemanticsAction.tap);
    }
  }

  static bool _scrollBack = false; // the 'tap' command with 'scroll': the list is at its end, the next steps go back

  // One structured line for the tests: "PF:EV {json}" (logcat tag flutter).
  // Also tells the test guide (#236), which moves to the next step when the app does what the step asks.
  static Future<String> _makeFile(String name, int size) async {
    // Android's no-backup folder is next to the files folder: <app data>/no_backup/imports (Transfers.importsDir).
    final files = await getApplicationSupportDirectory();
    final dir = Directory('${files.parent.path}/no_backup/imports');
    await dir.create(recursive: true);
    final bytes = Uint8List(size);
    for (var i = 0; i < size; i++) {
      bytes[i] = (i * 31 + 7) & 0xff;
    }
    bytes.setRange(4, 8, ascii.encode('ftyp'));
    final f = File('${dir.path}/$name');
    await f.writeAsBytes(bytes, flush: true);
    return f.path;
  }

  static void event(Map<String, dynamic> e) {
    debugPrint('PF:EV ${jsonEncode(e)}');
    TestGuide.instance.observe(e);
  }
}

Pose _pose(Map<String, dynamic> j) =>
    Pose([for (final v in j['q'] as List) (v as num).toDouble()], [for (final v in j['t'] as List) (v as num).toDouble()]);

// Linear position, normalized-linear rotation between two poses.
Pose _lerp(Pose a, Pose b, double k) {
  var bq = b.q;
  final dot = a.q[0] * bq[0] + a.q[1] * bq[1] + a.q[2] * bq[2] + a.q[3] * bq[3];
  if (dot < 0) bq = [for (final v in bq) -v];
  final q = [for (var i = 0; i < 4; i++) a.q[i] + (bq[i] - a.q[i]) * k];
  final n = math.sqrt(q.fold(0.0, (s, v) => s + v * v));
  return Pose([for (final v in q) v / n], [for (var i = 0; i < 3; i++) a.t[i] + (b.t[i] - a.t[i]) * k]);
}

// A camera (OpenCV axes: x right, y down, z forward) at [p] looking along [forward] (horizontal), [up] the map's up.
Pose cameraLooking(List<double> p, List<double> forward, List<double> up) {
  final z = forward, y = [-up[0], -up[1], -up[2]];
  final x = [y[1] * z[2] - y[2] * z[1], y[2] * z[0] - y[0] * z[2], y[0] * z[1] - y[1] * z[0]];
  // Rotation matrix with columns x, y, z -> quaternion.
  final m00 = x[0], m01 = y[0], m02 = z[0], m10 = x[1], m11 = y[1], m12 = z[1], m20 = x[2], m21 = y[2], m22 = z[2];
  final tr = m00 + m11 + m22;
  List<double> q;
  if (tr > 0) {
    final s = math.sqrt(tr + 1) * 2;
    q = [(m21 - m12) / s, (m02 - m20) / s, (m10 - m01) / s, s / 4];
  } else if (m00 > m11 && m00 > m22) {
    final s = math.sqrt(1 + m00 - m11 - m22) * 2;
    q = [s / 4, (m01 + m10) / s, (m02 + m20) / s, (m21 - m12) / s];
  } else if (m11 > m22) {
    final s = math.sqrt(1 + m11 - m00 - m22) * 2;
    q = [(m01 + m10) / s, s / 4, (m12 + m21) / s, (m02 - m20) / s];
  } else {
    final s = math.sqrt(1 + m22 - m00 - m11) * 2;
    q = [(m02 + m20) / s, (m12 + m21) / s, s / 4, (m10 - m01) / s];
  }
  return Pose(q, List.of(p));
}

class _Player {
  _Player(this.sc);
  final Map<String, dynamic> sc;
  Timer? _timer;
  final _clock = Stopwatch();
  late final double _t0, _tEnd, _speed;
  int _nextFrame = 0;
  // track mode
  List<(double, Pose)> _poses = const [];
  List<double> _frameTimes = const [];
  double? _hold; // recorded time to wait at until a route is set
  double _heldFor = 0, _lastHoldFrame = -1e9;
  double? _lastTick;
  bool _holding = false;
  // follow mode
  NavRoute? _route;
  double _routeAt = 0, _s = 0;
  late List<double> _here; // map position (camera)
  late List<double> _forward;
  double _lastFrameAt = -1e9;

  bool get follow => sc['mode'] == 'follow';

  void start() {
    _speed = (sc['speed'] as num?)?.toDouble() ?? 1.0;
    if (follow) {
      _t0 = 0;
      _tEnd = (sc['duration_s'] as num?)?.toDouble() ?? 240;
      final st = sc['start'] as Map<String, dynamic>;
      final p = st['p'] as List, k = (st['level'] as num).toInt();
      final h = ((st['heading_deg'] as num?) ?? 0) * math.pi / 180;
      _forward = [math.cos(h), 0, math.sin(h)];
      _here = _at(P2((p[0] as num).toDouble(), (p[1] as num).toDouble()), _floor(k));
    } else {
      _poses = [
        for (final p in (sc['poses'] as List).cast<Map<String, dynamic>>())
          ((p['t'] as num).toDouble(), _pose(p['odom'] as Map<String, dynamic>))
      ];
      _frameTimes = [for (final r in (sc['frames'] as List)) (r as num).toDouble()];
      _t0 = (sc['t0'] as num?)?.toDouble() ?? _poses.first.$1;
      _tEnd = math.min((sc['t1'] as num?)?.toDouble() ?? _poses.last.$1, _poses.last.$1);
      _hold = (sc['hold'] as num?)?.toDouble();
      while (_nextFrame < _frameTimes.length && _frameTimes[_nextFrame] < _t0) {
        _nextFrame++;
      }
    }
    _clock.start();
    _timer = Timer.periodic(const Duration(milliseconds: 100), (_) => _tick());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  double _floor(int k) {
    final plan = Sim.plan?.call();
    if (plan == null) return ((sc['floor_heights'] as List?)?[k] as num?)?.toDouble() ?? 0;
    return plan.level(k).floorHeight;
  }

  List<double> get _up {
    final plan = Sim.plan?.call();
    return plan?.up ?? [for (final v in (sc['up'] as List? ?? const [0, -1, 0])) (v as num).toDouble()];
  }

  // The camera at plan point q, 1.3 m (holding height) above a floor at height [floor] along up.
  List<double> _at(P2 q, double floor) {
    final up = _up, h = floor + 1.3;
    return [q.x, (h - up[0] * q.x - up[2] * q.z) / up[1], q.z];
  }

  void _tick() {
    final t = _t0 + _clock.elapsedMicroseconds / 1e6 * _speed;
    if (follow) {
      if (t > _tEnd) {
        Sim.event({'ev': 'sim_end', 't': t});
        return stop();
      }
      final pose = _followPose(t);
      if (t - _lastFrameAt >= 0.5) {
        _lastFrameAt = t;
        _emitFrame(pose, t, 'PFSIM follow');
      }
      Sim._poses.add(ArPose(pose, t, 'normal'));
      return;
    }
    // track: the AR clock (t) runs on; the recorded time (tr) stops at the hold point until a route is set.
    final dt = _lastTick == null ? 0.0 : t - _lastTick!;
    _lastTick = t;
    final hold = _hold;
    if (hold != null && t - _heldFor >= hold) {
      if (Sim.route?.call() == null) {
        if (!_holding) Sim.event({'ev': 'sim_hold', 't': t});
        _holding = true;
        _heldFor += dt;
        if (t - _lastHoldFrame >= 2.0 && _nextFrame > 0) {
          _lastHoldFrame = t;
          _emitFrame(_trackPose(hold), t, 'PFSIM ${_nextFrame - 1}');
        }
      } else {
        _hold = null;
        Sim.event({'ev': 'sim_resume', 't': t, 'held_s': _heldFor});
      }
    }
    final tr = t - _heldFor;
    if (tr > _tEnd) {
      Sim.event({'ev': 'sim_end', 't': t});
      return stop();
    }
    while (_nextFrame < _frameTimes.length && _frameTimes[_nextFrame] <= tr) {
      final ft = _frameTimes[_nextFrame];
      _emitFrame(_trackPose(ft), ft + _heldFor, 'PFSIM $_nextFrame');
      _nextFrame++;
    }
    Sim._poses.add(ArPose(_trackPose(tr), t, 'normal'));
  }

  void _emitFrame(Pose pose, double t, String tag) {
    Sim._frames.add(ArFrame(Uint8List.fromList(utf8.encode(tag)), 640, 480, 500, 500, 320, 240, pose, t, 'normal'));
  }

  Pose _trackPose(double t) {
    var lo = 0, hi = _poses.length - 1;
    if (t <= _poses.first.$1) return _poses.first.$2;
    if (t >= _poses.last.$1) return _poses.last.$2;
    while (hi - lo > 1) {
      final m = (lo + hi) >> 1;
      if (_poses[m].$1 <= t) {
        lo = m;
      } else {
        hi = m;
      }
    }
    final a = _poses[lo], b = _poses[hi];
    return _lerp(a.$2, b.$2, (t - a.$1) / math.max(1e-6, b.$1 - a.$1));
  }

  Pose _followPose(double t) {
    final r = Sim.route?.call(), plan = Sim.plan?.call();
    if (r != null && !identical(r, _route)) {
      _route = r; // a new route (start or re-route) starts where the walker is
      _routeAt = t;
      _s = 0;
      Sim.event({'ev': 'sim_follow_route', 't': t, 'length_m': r.length});
    }
    final route = _route;
    final delay = (sc['start_delay_s'] as num?)?.toDouble() ?? 4.0;
    if (route != null && plan != null && route.points.length >= 2 && t - _routeAt >= delay) {
      final walk = (sc['walk_speed'] as num?)?.toDouble() ?? 1.0;
      _s = math.min(route.length, (t - _routeAt - delay) * walk);
      final q = route.pointAt(_s);
      final pc = route.pieceAt(_s);
      double floor;
      if (pc.kind == PieceKind.stairs) {
        final from = pc.levels.firstWhere((l) => l != pc.toLevel, orElse: () => pc.toLevel);
        final k = ((_s - pc.s0) / math.max(1e-6, pc.s1 - pc.s0)).clamp(0.0, 1.0);
        floor = _floor(from) + (_floor(pc.toLevel) - _floor(from)) * k;
      } else {
        floor = _floor(pc.levels.first);
      }
      _here = _at(q, floor);
      if (_s < route.length - 0.05) {
        final ahead = route.pointAt(math.min(route.length, _s + 0.5));
        final d = ahead - q;
        if (d.length > 1e-3) _forward = _horizontal([d.x, 0, d.z]);
      }
    }
    return cameraLooking(_here, _horizontal(_forward), _up);
  }

  // [v] without its component along up, unit length.
  List<double> _horizontal(List<double> v) {
    final up = _up;
    final d = v[0] * up[0] + v[1] * up[1] + v[2] * up[2];
    final h = [v[0] - d * up[0], v[1] - d * up[1], v[2] - d * up[2]];
    final n = math.sqrt(h[0] * h[0] + h[1] * h[1] + h[2] * h[2]);
    return [h[0] / n, h[1] / n, h[2] / n];
  }
}
