// Offline replay of recorded phone walks through the guidance engine (task #43): what the app would say, and when.
//
//   dart run tool/guidance_replay.dart SCENARIO.json OUT.json
//
// SCENARIO (written by placeframe-insta360 research/spoken_directions/replay.py):
//   {"plan": floorplan.json path, "track": track path (research/spoken_directions/tracks.py), "router": URL of
//    POST .../maps/<map id>/route (the map-updater; the visualizer route needs no sign-in on the tailnet),
//    "trips": [{"name", "mode": "walked" | "follow", "t0", "t1", "goal": {"level", "p"} | {"room": id},
//               "style", "speed": m/s (follow)}]}
//
// walked: the recorded walk, as the phone tracked it (odometry + the server's alignments at the time they arrived).
//         The walker did not hear the directions, so where the walk leaves the route the engine re-routes; a
//         re-route is false when the smoothed reference position (tracks.py) was still on the route.
// follow: a walker who follows the planned route at a constant speed, with the recorded localization error
//         (live position - reference position) and the recorded fix timing added. Every re-route is false.
// Speech: one cue at a time, 2.5 words per second plus 0.3 s; priority 2 cuts a lower cue short.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:placeframe_mobile/geo.dart';
import 'package:placeframe_mobile/guidance.dart';

Future<void> main(List<String> args) async {
  final sc = jsonDecode(File(args[0]).readAsStringSync()) as Map<String, dynamic>;
  final planJson = jsonDecode(File(sc['plan'] as String).readAsStringSync()) as Map<String, dynamic>;
  final plan = NavPlan.fromJson(planJson);
  final track = jsonDecode(File(sc['track'] as String).readAsStringSync()) as Map<String, dynamic>;
  final router = Uri.parse(sc['router'] as String);
  final out = <Map<String, dynamic>>[];
  for (final trip in (sc['trips'] as List).cast<Map<String, dynamic>>()) {
    final r = await Replay(plan, track, router, trip).run();
    out.add(r);
    stderr.writeln('${trip['name']}: ${r['summary']}');
  }
  File(args[1]).writeAsStringSync(jsonEncode(out));
}

Pose _pose(Map<String, dynamic> j) => Pose([for (final v in j['q'] as List) (v as num).toDouble()],
    [for (final v in j['t'] as List) (v as num).toDouble()]);

class Replay {
  Replay(this.plan, this.track, this.router, this.trip);
  final NavPlan plan;
  final Map<String, dynamic> track;
  final Uri router;
  final Map<String, dynamic> trip;
  final http = HttpClient();

  final cues = <Map<String, dynamic>>[];
  final routes = <Map<String, dynamic>>[];
  final reroutes = <Map<String, dynamic>>[];
  final live = <List<double>>[], ref = <List<double>?>[];
  final speech = SpeechQueue();
  double Function()? progress;
  final recs = Map<Cue, Map<String, dynamic>>.identity();
  double _speechEnd = -1;
  final activeRoutes = <NavRoute>[];
  double? walkFrom; // follow: when the simulated walker starts
  double followLength = 0, followSpeed = 1;
  double sTrueAt(double t) => walkFrom == null || t < walkFrom! ? 0 : math.min(followLength, followSpeed * (t - walkFrom!));

  // The map-updater may be restarting: try again for up to a minute.
  Future<Map<String, dynamic>> route(Map<String, dynamic> start) async {
    for (var k = 0;; k++) {
      try {
        return await _route(start);
      } on SocketException {
        if (k >= 20) rethrow;
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }
  }

  Future<Map<String, dynamic>> _route(Map<String, dynamic> start) async {
    final req = await http.postUrl(router);
    req.headers.contentType = ContentType.json;
    // The route API needs a sign-in (task #132): the caller passes an agents' service account token.
    final token = Platform.environment['PF_ROUTER_TOKEN'];
    if (token != null && token.isNotEmpty) req.headers.set('Authorization', 'Bearer $token');
    req.write(jsonEncode({'start': start, 'goal': trip['goal'], 'style': trip['style'] ?? 'direct'}));
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode != 200) throw HttpException('route ${res.statusCode}: $body');
    return jsonDecode(body) as Map<String, dynamic>;
  }

  // Speech model (SpeechQueue, as in the app): 2.5 words per second plus 0.3 s per cue.
  double get wordsPerSecond => (trip['words_per_second'] as num?)?.toDouble() ?? 2.5;
  double duration(Cue c) => c.text.split(' ').length / wordsPerSecond + 0.3;

  void _start(Cue c, double t) {
    final rec = recs[c]!;
    rec['status'] = 'spoken';
    rec['start'] = t;
    rec['end'] = t + duration(c);
    _speechEnd = t + duration(c);
  }

  void advance(double t) {
    while (speech.speaking != null && _speechEnd <= t) {
      final end = _speechEnd;
      final next = speech.finished(end, progress: progress?.call());
      if (next != null) _start(next, end);
    }
  }

  void speak(Cue c, Map<String, dynamic> rec) {
    recs[c] = rec;
    advance(c.t);
    final before = speech.speaking;
    final now = speech.offer(c, c.t, progress: progress?.call());
    if (now == null) return;
    if (before != null && !identical(before, now)) {
      recs[before]!['status'] = 'cut';
      recs[before]!['end'] = c.t;
    }
    _start(now, c.t);
  }

  Future<Map<String, dynamic>> run() async {
    final poses = (track['poses'] as List).cast<Map<String, dynamic>>();
    final resps = (track['responses'] as List).cast<Map<String, dynamic>>();
    final refs = (track['reference'] as List);
    final t0 = (trip['t0'] as num).toDouble(), t1 = (trip['t1'] as num).toDouble();
    final follow = trip['mode'] == 'follow';
    final session = GuidanceSession(plan);
    // The engine under test: in "walked" mode the session's own; in "follow" mode a second engine fed with the
    // simulated walker's position plus the recorded error.
    final engine = follow ? GuidanceEngine(plan) : session.engine;
    progress = () => engine.s;
    var ri = 0;
    NavRoute? active;
    double? routeAt, pendingAt;
    Map<String, dynamic>? routeJson;
    String? failure;
    var arrivedAt = -1.0;
    double? followS0;
    NavRoute? followRoute;
    final speed = (trip['speed'] as num?)?.toDouble() ?? 1.0;
    var lastLevelFollow = 0;

    for (var i = 0; i < poses.length; i++) {
      final p = poses[i];
      final tRec = (p['t'] as num).toDouble();
      // follow mode: the recorded error and fix timing cycle through the track.
      while (ri < resps.length && (resps[ri]['avail'] as num).toDouble() <= tRec) {
        final r = resps[ri++];
        // "drop_fixes": [a, b] seconds after t0: the server's answers in that time are lost (no network).
        final rt = (r['t'] as num).toDouble() - t0, drop = trip['drop_fixes'] as List?;
        if (drop != null && rt >= (drop[0] as num) && rt <= (drop[1] as num)) continue;
        session.onResponse((r['t'] as num).toDouble(),
            probability: (r['probability'] as num).toDouble(), sigmaM: (r['sigma_m'] as num?)?.toDouble(),
            frameAgreed: r['frame_agreed'] == true, odomFromMap: r['align'] == null ? null : _pose(r['align'] as Map<String, dynamic>));
      }
      final sessionCues = session.onPose(tRec, _pose(p['odom'] as Map<String, dynamic>));
      if (tRec < t0) continue;
      if (!follow && tRec > t1 + 20) break;
      final rp = refs[i] == null ? null : [for (final v in refs[i] as List) (v as num).toDouble()];
      final mp = session.mapPosition;
      final lvl = mp == null ? null : session.levelOf(mp);
      final loc = session.loc(tRec, true);
      double t = tRec;
      List<Cue> got;
      List<double>? livePos;
      int? liveLevel;
      List<double>? refPos;
      int? refLevel;
      if (!follow) {
        got = sessionCues;
        livePos = mp;
        liveLevel = lvl;
        refPos = rp;
        refLevel = rp == null ? null : session.levelOf(rp);
        if (active == null && mp != null && engine.certain && loc.known) {
          try {
            routeJson = await route({'level': lvl, 'p': [mp[0], mp[2]]});
            active = NavRoute.fromJson(routeJson, plan);
            activeRoutes.add(active);
            routeAt = t;
            engine.setRoute(active, t, goal: trip['goal_name'] as String?);
            routes.add({'t': t, 'reason': 'start', 'route': _slim(routeJson)});
          } on HttpException catch (e) {
            failure = '$e';
            break;
          }
        }
      } else {
        // follow: start the route once the recorded session is certain, from the reference position.
        if (followRoute == null) {
          if (rp == null || mp == null || !session.engine.certain) continue;
          try {
            routeJson = await route({'level': session.levelOf(rp), 'p': [rp[0], rp[2]]});
          } on HttpException catch (e) {
            failure = '$e';
            break;
          }
          followRoute = active = NavRoute.fromJson(routeJson, plan);
          followLength = active.length;
          followSpeed = speed;
          activeRoutes.add(active);
          followS0 = t;
          walkFrom = null; // the walker starts when the first instruction has been said
          routeAt = t;
          engine.setRoute(active, t, goal: trip['goal_name'] as String?);
          routes.add({'t': t, 'reason': 'start', 'route': _slim(routeJson)});
        }
        final fr = followRoute;
        final sTrue = sTrueAt(t);
        final truth = fr.pointAt(sTrue);
        final pc = fr.pieceAt(sTrue);
        lastLevelFollow = pc.kind == PieceKind.stairs
            ? (sTrue - pc.s0 > (pc.s1 - pc.s0) / 2 ? pc.toLevel : pc.levels.firstWhere((l) => l != pc.toLevel))
            : pc.levels.first;
        // Recorded error at this time: live - reference (both known), else none.
        var ex = 0.0, ez = 0.0;
        if (mp != null && rp != null) {
          ex = mp[0] - rp[0];
          ez = mp[2] - rp[2];
        }
        final known = mp != null;
        final h = fr.headingAt(sTrue) * math.pi / 180;
        final y = (plan.level(lastLevelFollow).floorHeight - plan.up[0] * truth.x - plan.up[2] * truth.z) / plan.up[1];
        livePos = known ? [truth.x + ex, y, truth.z + ez] : null;
        liveLevel = lastLevelFollow;
        refPos = [truth.x, y, truth.z];
        refLevel = lastLevelFollow;
        got = engine.update(t,
            p3: livePos, forward3: [math.cos(h), 0, math.sin(h)], level: known ? lastLevelFollow : null, loc: loc);
        if (t - followS0! > fr.length / speed + 40) break;
      }
      // Re-routing: the host asks the map-updater for a new route (0.5 s later in this replay).
      final rq = engine.takeReroute();
      if (rq != null) {
        final rr = _refLateral(active, refPos, refLevel);
        reroutes.add({'t': t, 'live': [rq.at.x, rq.at.z, rq.level], 'ref_lateral': rr, 'reason': rq.reason,
            'false': follow || (rr != null && rr <= 1.0)});
        pendingAt = t + 0.5;
      }
      if (pendingAt != null && t >= pendingAt && engine.state == GuidanceState.rerouting) {
        pendingAt = null;
        final pos = engine.position!;
        try {
          routeJson = await route({'level': engine.level, 'p': [pos.x, pos.z]});
          active = NavRoute.fromJson(routeJson, plan);
          activeRoutes.add(active);
          routeAt = t;
          engine.setRoute(active, t, reason: 'reroute');
          routes.add({'t': t, 'reason': 'reroute', 'route': _slim(routeJson)});
        } on HttpException catch (e) {
          got = [...got, ...engine.rerouteFailed(t, '$e')];
        }
      }
      advance(t); // speech that ended since the last pose (the app's TTS calls back when an utterance ends)
      if (livePos != null) live.add([t, livePos[0], livePos[2], (liveLevel ?? -1).toDouble()]);
      ref.add(refPos == null ? null : [t, refPos[0], refPos[2], (refLevel ?? -1).toDouble()]);
      for (final c in got) {
        final rec = <String, dynamic>{
          't': c.t, 'kind': c.kind.name, 'key': c.key, 'text': c.text, 'haptic': c.haptic.name, 'priority': c.priority,
          'live': livePos == null ? null : [livePos[0], livePos[2], liveLevel],
          'ref': refPos == null ? null : [refPos[0], refPos[2], refLevel],
          's': engine.s, 'lateral': engine.lateral, 'route_s': c.routeS, 'route': activeRoutes.length - 1,
          'status': 'dropped',
        };
        speak(c, rec);
        if (follow && walkFrom == null && c.key == 'start') walkFrom = (rec['end'] as double?) ?? t;
        cues.add(rec);
        if (c.kind == CueKind.arrive && c.key == 'arrive') arrivedAt = t;
      }
      if (arrivedAt >= 0 && t - arrivedAt > 2) break;
    }
    http.close();
    advance(double.infinity);
    _timing(follow, speed);
    final goal = trip['goal'] as Map<String, dynamic>;
    final lastRef = ref.lastWhere((r) => r != null, orElse: () => null);
    return {
      'trip': trip,
      'routes': routes,
      'cues': cues,
      'reroutes': reroutes,
      'live': live,
      'ref': ref.whereType<List<double>>().toList(),
      'route_at': routeAt,
      'failure': failure,
      'summary': {
        'cues': cues.length,
        'reroutes': reroutes.length,
        'false_reroutes': reroutes.where((r) => r['false'] == true).length,
        'arrived': arrivedAt >= 0,
        'arrived_at': arrivedAt,
        'uncertain': cues.where((c) => c['kind'] == 'position' && (c['text'] as String).contains('uncertain')).length,
        'goal_distance_at_end': goal['p'] == null || lastRef == null
            ? null
            : math.sqrt(math.pow(lastRef[1] - (goal['p'] as List)[0], 2) + math.pow(lastRef[2] - (goal['p'] as List)[1], 2)),
        'failure': failure,
      },
    };
  }

  // For cues about a point on the route (turns, warnings): how far ahead of the walker that point was when the
  // cue started and ended (walked: the reference position projected on the route; follow: the simulated walker).
  void _timing(bool follow, double speed) {
    for (final c in cues) {
      final at = c['route_s'] as double?;
      if (at == null || c['start'] == null) continue;
      for (final k in ['start', 'end']) {
        final tt = c[k] as double;
        double? sTrue;
        if (follow) {
          sTrue = sTrueAt(tt);
        } else {
          final rp = ref.whereType<List<double>>().where((r) => (r[0] - tt).abs() < 0.15).firstOrNull;
          if (rp == null) continue;
          final s0 = c['s'] as double;
          sTrue = activeRoutes[c['route'] as int].project(rp[3].round(), P2(rp[1], rp[2]), lo: s0 - 5, hi: s0 + 15)?.s;
        }
        if (sTrue != null) c['ahead_at_$k'] = at - sTrue;
      }
    }
  }

  double? _refLateral(NavRoute? r, List<double>? p, int? k) {
    if (r == null || p == null || k == null) return null;
    return r.project(k, P2(p[0], p[2]))?.lateral;
  }

  Map<String, dynamic> _slim(Map<String, dynamic> r) => {
        'length_m': r['length_m'],
        'style': r['style'],
        'legs': [
          for (final l in (r['legs'] as List).cast<Map<String, dynamic>>())
            {'type': l['type'], 'level': l['level'], 'from_level': l['from_level'], 'to_level': l['to_level'], 'polyline': l['polyline']}
        ],
        'goal': r['goal'],
        'steps': r['steps'],
      };
}
