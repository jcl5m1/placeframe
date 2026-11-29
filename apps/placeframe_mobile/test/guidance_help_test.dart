// Task #283 (user device-test notes 11-29): reassurance while walking the right way, help when stuck at a turn
// (the way around an obstacle, or the turn again), and "Where am I?" with the facing direction and what is ahead.
import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/geo.dart';
import 'package:placeframe_mobile/guidance.dart';

import 'guidance_test.dart' show planJson, lRoute, good, Walk;

// The test plan of guidance_test.dart with walls: the hallway (z -1..1) has a doorway to the kitchen at x 9..10.6,
// an end wall at x 10.8; the kitchen (x 9..14, z 1..7) has its walls and a sofa at x 12..13, z 5..6.
Map<String, dynamic> walledPlan() {
  final j = planJson();
  final l0 = (j['levels'] as List)[0] as Map<String, dynamic>;
  List<List<double>> w(double x0, double z0, double x1, double z1) => [[x0, z0], [x1, z1]];
  l0['walls'] = [
    for (final (i, p) in [
      w(-1, -1, 10.8, -1), w(-1, 1, 9, 1), w(10.6, 1, 14, 1), w(10.8, -1, 10.8, 1), w(-1, -1, -1, 1),
      w(9, 1, 9, 7), w(14, 1, 14, 7), w(9, 7, 14, 7),
    ].indexed)
      {'id': 'L0_wall_$i', 'polyline': p}
  ];
  l0['objects'] = [
    {'id': 'L0_obj_0', 'label': 'sofa', 'corners': [[12, 5], [13, 5], [13, 6], [12, 6]], 'bottom_m': 0.0, 'top_m': 0.8},
  ];
  return j;
}

// A long hallway walk: 30 m east, then left 6 m.
Map<String, dynamic> longRoute() => {
      'schema': 'placeframe.route/1', 'style': 'direct', 'length_m': 36.0,
      'legs': [
        {'type': 'walk', 'level': 0, 'polyline': [[0, 0], [30, 0], [30, 6]], 'length_m': 36.0},
      ],
      'steps': [
        {'type': 'walk', 'level': 0, 'from': [0, 0], 'to': [30, 0], 'distance_m': 30.0, 'turn': null,
         'hazards': [], 'landmarks': [], 'passes': []},
        {'type': 'walk', 'level': 0, 'from': [30, 0], 'to': [30, 6], 'distance_m': 6.0, 'turn': 'left',
         'turn_deg': 90.0, 'hazards': [], 'landmarks': [], 'passes': []},
      ],
      'goal': {'level': 0, 'p': [30, 6]},
    };

// Stands at q facing [forward] for [seconds] (5 poses per second).
List<Cue> stand(Walk w, P2 q, List<double> forward, double seconds) {
  final out = <Cue>[];
  for (var i = 0; i < seconds * 5; i++) {
    for (final c in w.engine.update(w.t, p3: [q.x, 0, q.z], forward3: forward, level: 0, loc: good)) {
      out.add(c);
      w.cues.add((w.t, q, c));
    }
    w.t += 0.2;
  }
  return out;
}

void main() {
  final plan = NavPlan.fromJson(walledPlan());

  test('reassurance: after 12 s of silence while on the route, not more often than every 20 s, not before a turn', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(longRoute(), plan), 0, goal: 'the kitchen');
    final w = Walk(e)..along(const [P2(0, 0), P2(30, 0), P2(30, 6.5)]);
    for (final c in w.cues) {
      printOnFailure('${c.$1.toStringAsFixed(1)} ${c.$2} ${c.$3.text}');
    }
    final r = w.cues.where((c) => c.$3.key == 'reassure').toList();
    expect(r, isNotEmpty);
    expect(r.first.$3.text, 'On route, 18 metres to the turn.');
    expect(r.first.$1, closeTo(12, 0.5)); // 12 s after the start instruction
    expect(r.first.$3.priority, 0); // never cuts an instruction
    for (var i = 1; i < r.length; i++) {
      expect(r[i].$1 - r[i - 1].$1, greaterThanOrEqualTo(20));
    }
    // Not when the turn warning is due (3 m + the lead), and not on the last leg to the goal.
    for (final c in r) {
      expect(30 - c.$2.x, greaterThan(6));
    }
    expect(e.state, GuidanceState.arrived);
  });

  test('reassurance: not while walking the wrong way or standing', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(longRoute(), plan), 0);
    final w = Walk(e)..along(const [P2(0, 0), P2(8, 0), P2(2, 0)]);
    stand(w, const P2(2, 0), [1, 0, 0], 15);
    expect(w.cues.where((c) => c.$3.key == 'reassure' && c.$1 > 9), isEmpty);
  });

  test('stuck at a turn without an obstacle: the turn again, with its clock direction', () {
    final r = NavRoute.fromJson(lRoute(), plan);
    final e = GuidanceEngine(plan)..setRoute(r, 0);
    final w = Walk(e)..along(const [P2(0, 0), P2(9.6, 0)]);
    final help = stand(w, const P2(9.6, 0), [1, 0, 0], 10).where((c) => c.key == 'stuck').toList();
    for (final c in w.cues) {
      printOnFailure('${c.$1.toStringAsFixed(1)} ${c.$2} ${c.$3.text}');
    }
    expect(help.single.text, "The turn is here. Turn left, to 9 o'clock. Then walk 6 metres.");
    expect(help.single.priority, 3);
    // Before the turn: how far to walk first.
    final e2 = GuidanceEngine(plan)..setRoute(r, 0);
    final w2 = Walk(e2)..along(const [P2(0, 0), P2(7.5, 0)]);
    final h2 = stand(w2, const P2(7.5, 0), [1, 0, 0], 10).where((c) => c.key == 'stuck').toList();
    expect(h2.single.text, 'Not yet. Walk 3 metres, straight ahead. Then turn left.');
  });

  test('stuck at a turn after turning too soon into the wall: the way around it', () {
    final r = NavRoute.fromJson(lRoute(), plan);
    final e = GuidanceEngine(plan)..setRoute(r, 0);
    final w = Walk(e)..along(const [P2(0, 0), P2(8.5, 0), P2(8.5, 0.5)]);
    // Turned left 1.5 m too soon: facing the hallway wall at z = 1, half a metre ahead; back and forth.
    final help = <Cue>[];
    for (var i = 0; i < 3; i++) {
      help.addAll(stand(w, const P2(8.5, 0.5), [0, 0, 1], 2));
      help.addAll(stand(w, const P2(8.4, 0.3), [0, 0, 1], 2));
    }
    for (final c in w.cues) {
      printOnFailure('${c.$1.toStringAsFixed(1)} ${c.$2} ${c.$3.text}');
    }
    final h = help.where((c) => c.key == 'stuck').toList();
    expect(h, isNotEmpty);
    expect(h.first.text, startsWith('Obstacle ahead. '));
    // The way is to the right (the doorway and the turn are at +x): "Step right" or "to 1-3 o'clock".
    expect(h.first.text, matches(RegExp(r"Step right|to [1-5] o'clock")));
    expect(h.length, lessThanOrEqualTo(2)); // not repeated within 12 s
  });

  test('the way around a box on the route side: a step to the side, then forward', () {
    final j = walledPlan();
    ((j['levels'] as List)[0] as Map<String, dynamic>)['objects'] = [
      {'id': 'box', 'label': 'box', 'corners': [[8.9, -0.4], [9.6, -0.4], [9.6, 0.25], [8.9, 0.25]], 'bottom_m': 0.0,
       'top_m': 0.5},
    ];
    final p = NavPlan.fromJson(j);
    // The route goes beside the box (0.4 m at its left); the user stands right behind it, facing it.
    final route = lRoute()
      ..['legs'] = [
        {'type': 'walk', 'level': 0, 'polyline': [[0, 0], [8.5, 0], [8.8, 0.6], [10, 0.6], [10, 6]], 'length_m': 16.0}
      ];
    final r = NavRoute.fromJson(route, p);
    final e = GuidanceEngine(p)..setRoute(r, 0);
    Walk(e).along(const [P2(0, -0.1), P2(8.4, -0.1)]);
    final i = r.turns.indexWhere((x) => x.word != 'jog');
    final text = e.helpText(r, i < 0 ? 0 : i);
    expect(text, startsWith('Obstacle ahead. '));
    expect(text, matches(RegExp(r"Step left|to (9|10|11) o'clock")));
  });

  test('where am I: the facing direction and what is ahead', () {
    final e = GuidanceEngine(plan);
    String where(P2 q, List<double> f) {
      e.update(0, p3: [q.x, 0, q.z], forward3: f, level: 0, loc: good);
      return e.whereAmI(0).single.text;
    }

    expect(where(const P2(2, 0), [1, 0, 0]), 'You are in the hallway. Facing the doorway to the kitchen, 8 metres ahead. Main level.');
    expect(where(const P2(8, 0), [0, 0, 1]), 'You are in the hallway. Facing a wall, 1 metre ahead. Main level.');
    expect(where(const P2(12, 3), [0, 0, 1]), 'You are in the kitchen. Facing the sofa, 2 metres ahead. Main level.');
    expect(where(const P2(10, 3), [0, 0, -1]), 'You are in the kitchen. Facing the doorway to the hallway, 2 metres ahead. Main level.');
    // Nothing near ahead: the nearest opening or wall, with its clock direction.
    expect(where(const P2(-8, 1), [1, 0, 0]), 'You are in bathroom 1. Nothing near ahead. Main level.');
    expect(where(const P2(3, 0), [0, 0, -1]), 'You are in the hallway. Facing a wall, 1 metre ahead. Main level.');
    expect(where(const P2(5, 0), [-1, 0, 0]),
        "You are in the hallway. Nothing near ahead. The doorway to the kitchen is at 6 o'clock, 5 metres. Main level.");
    expect(where(const P2(1.5, 0), [-1, 0, 0]), 'You are in the hallway. Facing a wall, 3 metres ahead. Main level.');
    // Behind the wall: the room ahead, not the wall at its back.
    expect(where(const P2(-4, 0), [-1, 0, 0]), 'You are outside the mapped rooms. Facing bathroom 1, 2 metres ahead. Main level.');
    expect(where(const P2(-3, 0), [0, 0, 1]),
        "You are outside the mapped rooms. Nothing near ahead. The nearest wall is at 3 o'clock, 2 metres. Main level.");
    // The camera points at the floor: the facing is not known.
    expect(where(const P2(2, 0), [0, 1, 0]), contains('To hear what is ahead, point the phone forward.'));
  });

  test('where am I on a map placed on the globe: the compass direction', () {
    // At latitude 0, longitude 0; map +x is north, map +z is west (gravity_up -y is the local up).
    final c = Compass(const Pose([0.5, -0.5, 0.5, 0.5], [6378137, 0, 0]), const [0, -1, 0]);
    expect(c.bearing(0), closeTo(0, 1e-6));
    expect(c.name(90), 'west');
    expect(c.name(-90), 'east');
    expect(c.name(45), 'north-west');
    expect(Compass.fromMap({'position_x': 0, 'position_y': 0, 'position_z': 0}, const [0, -1, 0]), isNull);
    expect(Compass.fromMap({'position_x': 6378137.0, 'rotation_x': 0.5, 'rotation_y': -0.5, 'rotation_z': 0.5,
        'rotation_w': 0.5}, const [0, -1, 0])!.name(180), 'south');
    final e = GuidanceEngine(plan)..compass = c;
    e.update(0, p3: [2, 0, 0], forward3: [1, 0, 0], level: 0, loc: good);
    expect(e.whereAmI(0).single.text,
        'You are in the hallway. Facing north, the doorway to the kitchen, 8 metres ahead. Main level.');
  });

  test('tracking must not fail silently (task #288): position lost said when not guiding; picked up: found again', () {
    final e = GuidanceEngine(plan);
    final out = <Cue>[];
    void run(double t0, double t1, LocState Function(double t) loc) {
      for (var t = t0; t < t1; t += 0.2) {
        out.addAll(e.update(t, p3: [2, 0, 0], forward3: [1, 0, 0], level: 0, loc: loc(t)));
      }
    }
    LocState fixAt(double t, double at) =>
        LocState(known: true, tracking: true, errorM: 0.3, probability: 0.99, fixAge: t - at);
    run(0, 5, (t) => fixAt(t, t));
    expect(e.certain, isTrue);
    run(5, 20, (t) => const LocState(known: true, tracking: true, errorM: 0.3, probability: 0.2, fixAge: 1));
    expect(out.where((c) => c.key == 'lost').single.text, startsWith('Position lost.'));
    expect(out.where((c) => c.key == 'lost').single.t, closeTo(13, 0.5)); // 2 s to flip, then 6 s
    run(20, 25, (t) => fixAt(t, t));
    expect(out.last.text, 'Position found.');
    // Picked up: the old fix does not count; a new one does, and is said.
    out.clear();
    e.relocalize(25);
    run(25, 30, (t) => fixAt(t, 24));
    expect(e.certain, isFalse);
    expect(out, isEmpty);
    run(30, 33, (t) => fixAt(t, 30));
    expect(e.certain, isTrue);
    expect(out.single.text, 'Position found.');
    // Put down: the lost position is not said.
    out.clear();
    e.paused = true;
    run(33, 50, (t) => const LocState(known: true, tracking: true, errorM: 0.3, probability: 0.2, fixAge: 1));
    expect(e.certain, isFalse);
    expect(out.where((c) => c.key == 'lost'), isEmpty);
  });

  test('a destination chosen by voice or tap: the start says the route length after "Starting directions"', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0, announced: true);
    final c = e.update(0, p3: [0, 0, 0], forward3: [1, 0, 0], level: 0, loc: good);
    expect(c.single.text, '16 metres to go. Straight ahead, walk 10 metres.');
  });
}
