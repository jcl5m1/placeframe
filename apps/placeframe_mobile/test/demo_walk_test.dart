// A simulated walker guided by the app's engine (task #84, the demo video): what the app would say, and when, to a
// walker who hears the directions and follows them, with one wrong turn. Skipped unless DEMO_WALK names a scenario:
//
//   DEMO_WALK=scenario.json DEMO_WALK_OUT=out.json flutter test test/demo_walk_test.dart
//
// SCENARIO (written by placeframe-insta360 research/spoken_directions/demo_video.py):
//   {"plan": floorplan.json path, "router": URL of POST .../maps/<map id>/route, "map_id",
//    "pois": [placeframe.pois/1 points], "heard": [the speech recognizer's phrases, best first],
//    "start": {"level", "p": [x, z], "heading": degrees (plan heading the walker faces)},
//    "walker": {"speed": m/s, "seed", "heading_noise_deg", "pause_s", "wrong_turn": n (the n-th "turn now", from 1;
//               0: none), "wrong_mode": "mirror" | "straight" | "back", "wrong_max_m"},
//    "noise": [[t, dx, dz], ...] (a recorded localization error, live - reference, added to the true position),
//    "durations": {cue text: seconds} (the voice's real speaking time; others: words / words_per_second + 0.3),
//    "words_per_second"}
// OUT: {"poi", "routes": [{"t", "reason", "polyline": [[x, z]], "length_m"}], "cues": [...], "walk": [[t, x, z,
//       heading, seen x, seen z, phase]], "summary"}
//
// The walker: stands until the first instruction ends, turns toward the route, walks at the set speed (pure pursuit
// 1.2 m ahead on the active route, with heading noise), stops for a moment at each "turn now". At the wrong turn it
// turns the other way (or goes straight on, or turns back the way it came), and walks until the app says it is off the route or the wrong way (or a
// wall or the edge of the plan's walkable area stops it); it stops, waits for the new instruction, and follows it.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/poi.dart';

void main() {
  final path = Platform.environment['DEMO_WALK'];
  test('demo walk', () async {
    final sc = jsonDecode(File(path!).readAsStringSync()) as Map<String, dynamic>;
    final out = await DemoWalk(sc).run();
    File(Platform.environment['DEMO_WALK_OUT'] ?? 'demo_walk_out.json').writeAsStringSync(jsonEncode(out));
    expect(out['summary']['arrived'], isTrue);
  }, skip: path == null ? 'set DEMO_WALK to a scenario file' : false, timeout: const Timeout(Duration(minutes: 5)));
}

enum Phase { listen, turning, walking, pause, wrong, stopped, arrived }

class DemoWalk {
  DemoWalk(this.sc)
      : planJson = jsonDecode(File(sc['plan'] as String).readAsStringSync()) as Map<String, dynamic>,
        walker = sc['walker'] as Map<String, dynamic>,
        rng = math.Random(((sc['walker'] as Map)['seed'] as num?)?.toInt() ?? 1);

  final Map<String, dynamic> sc, planJson, walker;
  final math.Random rng;
  final http = HttpClient();
  static const dt = 0.1;

  late final NavPlan plan = NavPlan.fromJson(planJson);
  late final GuidanceEngine engine = GuidanceEngine(plan);
  final speech = SpeechQueue();
  final recs = Map<Cue, Map<String, dynamic>>.identity();
  final cues = <Map<String, dynamic>>[];
  double _speechEnd = -1;

  Future<Map<String, dynamic>> run() async {
    final mapId = sc['map_id'] as String;
    final storage = MemoryPoiStorage()..data['pois/$mapId'] = jsonEncode({'pois': sc['pois']});
    final store = PoiStore(mapId, client: null, storage: storage, autoRetry: false);
    await store.ready;
    final heard = [for (final h in sc['heard'] as List) h as String];
    final poi = store.match(heard);
    if (poi == null) throw StateError('no point of interest matches $heard');

    final start = sc['start'] as Map<String, dynamic>;
    final level = (start['level'] as num).toInt();
    final walkable = _walkable(level);
    final walls = _walls(level);
    var x = ((start['p'] as List)[0] as num).toDouble(), z = ((start['p'] as List)[1] as num).toDouble();
    var h = (start['heading'] as num).toDouble();
    final speed = (walker['speed'] as num?)?.toDouble() ?? 1.0;
    final noiseDeg = (walker['heading_noise_deg'] as num?)?.toDouble() ?? 4.0;
    final pauseS = (walker['pause_s'] as num?)?.toDouble() ?? 0.6;
    final wrongAt = (walker['wrong_turn'] as num?)?.toInt() ?? 0;
    final wrongMode = (walker['wrong_mode'] as String?) ?? 'mirror';
    final wrongMax = (walker['wrong_max_m'] as num?)?.toDouble() ?? 6.0;
    final noise = [for (final n in (sc['noise'] as List? ?? const [])) [for (final v in n as List) (v as num).toDouble()]];
    final routes = <Map<String, dynamic>>[];
    final walk = <List<Object>>[];

    var phase = Phase.listen;
    double? listenUntil, pauseUntil, wrongHeading;
    var wander = 0.0, nowTurns = 0, wrongWalked = 0.0;
    var arrivedAt = -1.0, t = 0.0;
    double? settledAt;
    var waitingFor = 'start'; // the cue key the walker waits for before it moves
    final loc = const LocState(known: true, tracking: true, errorM: 0.3, probability: 0.95, fixAge: 1.0);

    Future<void> plan0(String reason) async {
      final at = engine.position ?? P2(x, z);
      final json = await _route({'level': engine.level ?? level, 'p': [at.x, at.z]}, poi.routeGoal);
      engine.setRoute(NavRoute.fromJson(json, plan), t, reason: reason, goal: poi.name);
      routes.add({
        't': t, 'reason': reason, 'length_m': json['length_m'],
        'polyline': [for (final l in (json['legs'] as List).cast<Map<String, dynamic>>()) ...(l['polyline'] as List)],
      });
    }

    double? pendingReroute;
    for (var i = 0; i < 3000; i++) {
      t = i * dt;
      final (ex, ez) = _noiseAt(noise, t);
      final y = (plan.level(level).floorHeight + 1.3 - plan.up[0] * x - plan.up[2] * z) / plan.up[1];
      final hr = h * math.pi / 180;
      final got = engine.update(t, p3: [x + ex, y, z + ez], forward3: [math.cos(hr), 0, math.sin(hr)], level: level, loc: loc);
      if (i == 0) await plan0('start');
      final rq = engine.takeReroute();
      if (rq != null) pendingReroute = t + 0.5;
      if (pendingReroute != null && t >= pendingReroute && engine.state == GuidanceState.rerouting) {
        pendingReroute = null;
        await plan0('reroute');
        waitingFor = 'start';
      }
      _advance(t);
      for (final c in got) {
        final rec = <String, dynamic>{'t': c.t, 'kind': c.kind.name, 'key': c.key, 'text': c.text, 'priority': c.priority,
          'haptic': c.haptic.name, 'status': 'dropped', 'pos': [x, z], 'heading': h};
        recs[c] = rec;
        cues.add(rec);
        _speak(c);
        if (c.key == 'arrive') arrivedAt = t;
        // The walker reacts to what it hears (at the time the cue is said).
        if (c.key == 'start' && waitingFor == 'start') {
          phase = Phase.listen;
          listenUntil = (rec['end'] as double?) ?? t + _duration(c.text);
          waitingFor = '';
        } else if (c.key.endsWith(':now') && phase == Phase.walking) {
          nowTurns++;
          if (nowTurns == wrongAt) {
            final r = engine.route!;
            final tp = r.turns.where((x) => 'turn:${x.s}:now' == c.key).firstOrNull;
            final before = r.headingAt(math.max(0, (tp?.s ?? engine.s) - 0.3));
            final after = r.headingAt((tp?.s ?? engine.s) + 0.3);
            wrongHeading = wrongMode == 'straight' ? before : before - wrap180(after - before);
            phase = Phase.wrong;
            wrongWalked = 0;
          } else {
            phase = Phase.pause;
            pauseUntil = t + pauseS;
          }
        } else if ((c.kind == CueKind.offRoute || c.key == 'facing') && phase != Phase.arrived) {
          phase = Phase.stopped; // "Stop." / "Wrong way, turn around": stop, then follow the next instruction
          if (c.key == 'off') waitingFor = 'start';
          if (c.key == 'wrong' || c.key == 'facing') {
            phase = Phase.listen;
            listenUntil = (rec['end'] as double?) ?? t + _duration(c.text);
          }
        } else if (c.key == 'arrive') {
          phase = Phase.arrived;
        }
      }

      // The walker moves.
      final r = engine.route;
      double? want;
      if (r != null && engine.state == GuidanceState.guiding) {
        final pr = r.project(level, P2(x, z), lo: engine.s - 3, hi: engine.s + 6);
        final target = r.pointAt(math.min(r.length, (pr?.s ?? engine.s) + 1.2));
        want = headingOf(P2(x, z), target);
      }
      var step = 0.0;
      switch (phase) {
        case Phase.listen:
          if (listenUntil != null && t >= listenUntil + 0.4) phase = Phase.turning;
        case Phase.turning:
          if (want == null) break;
          h = _turnToward(h, want, 120 * dt);
          if (wrap180(want - h).abs() < 8) phase = Phase.walking;
        case Phase.pause:
          if (t >= pauseUntil!) phase = Phase.walking;
          if (want != null) h = _turnToward(h, want, 90 * dt);
        case Phase.walking:
          if (want == null) break;
          wander = (wander * 0.9 + (rng.nextDouble() * 2 - 1) * noiseDeg).clamp(-2 * noiseDeg, 2 * noiseDeg);
          final err = wrap180(want - h);
          h = _turnToward(h, want + wander, 150 * dt);
          step = err.abs() > 50 ? 0 : speed * dt * (err.abs() > 25 ? 0.5 : 1);
        case Phase.wrong:
          if (wrongMode == 'back' && r != null) {
            // Back along the route, the way it came.
            final pr = r.project(level, P2(x, z), lo: engine.s - 6, hi: engine.s + 3);
            wrongHeading = headingOf(P2(x, z), r.pointAt(math.max(0, (pr?.s ?? engine.s) - 1.2)));
          }
          h = _turnToward(h, wrongHeading! + wander * 0.5, 120 * dt);
          if (wrap180(wrongHeading - h).abs() < 20 && wrongWalked < wrongMax) step = speed * dt;
        case Phase.stopped:
          if (waitingFor.isEmpty && engine.state == GuidanceState.guiding) phase = Phase.turning;
        case Phase.arrived:
          // The last steps to the point (the app may say "arrived" up to 3 m before a point inside the goal room).
          final goal = P2(poi.x, poi.z);
          if (P2(x, z).dist(goal) > 0.5 && r != null) {
            final pr = r.project(level, P2(x, z), lo: engine.s - 1, hi: r.length);
            final want2 = headingOf(P2(x, z), r.pointAt(math.min(r.length, (pr?.s ?? engine.s) + 0.8)));
            h = _turnToward(h, want2, 90 * dt);
            if (wrap180(want2 - h).abs() < 30) step = 0.6 * dt;
          } else {
            settledAt ??= t;
          }
      }
      if (step > 0) {
        final nx = x + step * math.cos(h * math.pi / 180), nz = z + step * math.sin(h * math.pi / 180);
        final inside = walkable.isEmpty || walkable.any((poly) => pointInPolygon(poly, P2(nx, nz)));
        // Walls stop the walker only off the route (the plan's walls are approximate; the route keeps clear of them).
        if (inside && (phase != Phase.wrong || !walls.any((w) => _crosses(P2(x, z), P2(nx, nz), w.$1, w.$2)))) {
          x = nx;
          z = nz;
          if (phase == Phase.wrong) wrongWalked += step;
        }
      }
      walk.add([t, x, z, wrap180(h), x + ex, z + ez, phase.name]);
      if (settledAt != null && t - settledAt > 2.5) break;
    }
    http.close();
    _advance(double.infinity);
    return {
      'poi': poi.toJson(),
      'heard': heard,
      'routes': routes,
      'cues': cues,
      'walk': walk,
      'summary': {
        'arrived': arrivedAt >= 0,
        'arrived_at': arrivedAt,
        'arrive_cue_from_poi_m': cues.where((c) => c['key'] == 'arrive').map((c) {
          final p = c['pos'] as List;
          return P2(p[0] as double, p[1] as double).dist(P2(poi.x, poi.z));
        }).firstOrNull,
        'cues': cues.length,
        'spoken': cues.where((c) => c['status'] != 'dropped').length,
        'reroutes': routes.length - 1,
      },
    };
  }

  List<List<P2>> _walkable(int level) {
    final lv = (planJson['levels'] as List).cast<Map<String, dynamic>>().firstWhere((l) => l['index'] == level);
    return [
      for (final w in (lv['walkable'] as List? ?? const []).cast<Map<String, dynamic>>())
        [for (final p in w['outer'] as List) P2.json(p)]
    ];
  }

  List<(P2, P2)> _walls(int level) {
    final lv = (planJson['levels'] as List).cast<Map<String, dynamic>>().firstWhere((l) => l['index'] == level);
    return [
      for (final w in (lv['walls'] as List? ?? const []).cast<Map<String, dynamic>>())
        for (var i = 0; i + 1 < (w['polyline'] as List).length; i++)
          (P2.json((w['polyline'] as List)[i]), P2.json((w['polyline'] as List)[i + 1]))
    ];
  }

  // The step a-b crosses the wall c-d (or comes within 0.15 m of it).
  bool _crosses(P2 a, P2 b, P2 c, P2 d) {
    double side(P2 p, P2 q, P2 r) => (r.x - p.x) * (q.z - p.z) - (q.x - p.x) * (r.z - p.z);
    if (side(c, d, a) * side(c, d, b) < 0 && side(a, b, c) * side(a, b, d) < 0) return true;
    final e = d - c, l2 = e.dot(e);
    final t = l2 == 0 ? 0.0 : ((b - c).dot(e) / l2).clamp(0.0, 1.0);
    return b.dist(c + e * t) < 0.15 && a.dist(c + e * t) >= b.dist(c + e * t);
  }

  (double, double) _noiseAt(List<List<double>> noise, double t) {
    if (noise.isEmpty) return (0, 0);
    final n = noise.lastWhere((n) => n[0] <= t, orElse: () => noise.first);
    return (n[1], n[2]);
  }

  double _turnToward(double h, double want, double maxStep) {
    final d = wrap180(want - h);
    return h + d.clamp(-maxStep, maxStep);
  }

  Future<Map<String, dynamic>> _route(Map<String, dynamic> start, Map<String, dynamic> goal) async {
    final req = await http.postUrl(Uri.parse(sc['router'] as String));
    req.headers.contentType = ContentType.json;
    // The route API needs a sign-in (task #132): demo_video.py passes an agents' service account token.
    final token = Platform.environment['PF_ROUTER_TOKEN'];
    if (token != null && token.isNotEmpty) req.headers.set('Authorization', 'Bearer $token');
    req.write(jsonEncode({'start': start, 'goal': goal, 'style': 'direct'}));
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode != 200) throw HttpException('route ${res.statusCode}: $body');
    return jsonDecode(body) as Map<String, dynamic>;
  }

  // Speech, as in tool/guidance_replay.dart: one cue at a time; a more urgent cue cuts the one being said.
  double _duration(String text) {
    final d = (sc['durations'] as Map?)?[text];
    if (d != null) return (d as num).toDouble() + 0.3;
    return text.split(' ').length / ((sc['words_per_second'] as num?)?.toDouble() ?? 2.5) + 0.3;
  }

  void _start(Cue c, double t) {
    final rec = recs[c]!;
    rec['status'] = 'spoken';
    rec['start'] = t;
    rec['end'] = t + _duration(c.text);
    _speechEnd = t + _duration(c.text);
  }

  void _advance(double t) {
    while (speech.speaking != null && _speechEnd <= t) {
      final end = _speechEnd;
      final next = speech.finished(end, progress: engine.s);
      if (next != null) _start(next, end);
    }
  }

  void _speak(Cue c) {
    _advance(c.t);
    final before = speech.speaking;
    final now = speech.offer(c, c.t, progress: engine.s);
    if (now == null) return;
    if (before != null && !identical(before, now)) {
      recs[before]!['status'] = 'cut';
      recs[before]!['end'] = c.t;
    }
    _start(now, c.t);
  }
}
