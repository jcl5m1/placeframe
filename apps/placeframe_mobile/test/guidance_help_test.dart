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
    final plan = NavPlan.fromJson(planJson()); // no walls: nothing ahead, so the stuck help (5 s) speaks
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
    final h = help.where((c) => c.key == 'stuck' || c.key == 'wall').toList();
    expect(h, isNotEmpty);
    expect(h.first.text, matches(RegExp(r'^(Obstacle|Wall) ahead\. ')));
    // The way is to the right (the doorway and the turn are at +x): "Step right" or "to 1-3 o'clock".
    expect(h.first.text, matches(RegExp(r"Step right|to [1-5] o'clock")));
    expect(h.length, lessThanOrEqualTo(3)); // at most one per 6 s over 12 s
  });

  test('facing a known wall while guiding: help at once, not when the route goes that way, at most every 6 s', () {
    final r = NavRoute.fromJson(lRoute(), plan);
    final e = GuidanceEngine(plan)..setRoute(r, 0);
    final w = Walk(e)..along(const [P2(0, 0), P2(5, 0)]);
    // At (5, 0) the user turns to the hallway wall (z = -1, 1 m away); the route goes on along +x.
    final c = stand(w, const P2(5, 0), [0, 0, -1], 1).where((c) => c.key == 'wall').toList();
    expect(c.single.text, "Wall ahead. Turn to 9 o'clock, then walk 5 metres.");
    expect(c.single.priority, 3);
    expect(stand(w, const P2(5, 0), [0, 0, -1], 5).where((c) => c.key == 'wall'), isEmpty); // within 6 s
    expect(stand(w, const P2(5, 0), [0, 0, -1], 2).where((c) => c.key == 'wall'), hasLength(1)); // again after 6 s
    // At the turn, facing the doorway that the route goes through: nothing.
    final e2 = GuidanceEngine(plan)..setRoute(r, 0);
    final w2 = Walk(e2)..along(const [P2(0, 0), P2(10, 0), P2(10, 0.4)]);
    expect(stand(w2, const P2(10, 0.4), [0, 0, 1], 8).where((c) => c.key == 'wall'), isEmpty);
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
        'You are in the hallway. Facing the doorway to the kitchen, 8 metres ahead. Main level. North.');
  });

  test('#288 change: a loss is not said when not guiding; a quiet re-localization after a pick-up', () {
    final e = GuidanceEngine(plan);
    final out = <Cue>[];
    void run(double t0, double t1, LocState Function(double t) loc, {bool tracking = true}) {
      for (var t = t0; t < t1; t += 0.2) {
        out.addAll(e.update(t, p3: [2, 0, 0], forward3: [1, 0, 0], level: 0, loc: loc(t)));
      }
    }
    LocState fixAt(double t, double at) =>
        LocState(known: true, tracking: true, errorM: 0.3, probability: 0.99, fixAge: t - at);
    const bad = LocState(known: true, tracking: true, errorM: 0.3, probability: 0.2, fixAge: 1);
    run(0, 5, (t) => fixAt(t, t));
    expect(out, isEmpty); // the first fix is quiet too (user issue 20261129-221521-456f7d)
    run(5, 30, (t) => bad);
    expect(e.certain, isFalse);
    expect(out, isEmpty); // not guiding: nothing about the loss
    // Camera tracking lost while not guiding, or while put down: nothing.
    run(30, 32, (t) => const LocState(known: true, tracking: false));
    e.paused = true;
    run(32, 40, (t) => const LocState(known: true, tracking: false));
    expect(out, isEmpty);
    // Picked up: re-localizes quietly; the old fix does not count.
    e.paused = false;
    e.relocalize(40, quiet: true);
    run(40, 45, (t) => fixAt(t, 39));
    expect(e.certain, isFalse);
    run(45, 50, (t) => fixAt(t, 45));
    expect(e.certain, isTrue);
    expect(out, isEmpty);
    // While guiding, put down: no "uncertain".
    e.setRoute(NavRoute.fromJson(lRoute(), plan), 50);
    run(50, 52, (t) => fixAt(t, 50));
    out.clear();
    e.paused = true;
    run(52, 60, (t) => bad);
    expect(out.where((c) => c.tag == locBad), isEmpty);
  });

  test('a state change cancels the cues that are no longer true; route instructions stay', () {
    final q = SpeechQueue();
    final lost = GuidanceEngine.bad(0, 'Still finding your position. Hold the phone up at chest height and turn slowly.');
    expect(q.offer(lost, 0), same(lost));
    final again = GuidanceEngine.bad(1, 'Position uncertain. Stop, and point the phone forward.', priority: 1);
    expect(q.offer(again, 1), isNull); // queued behind
    final turn = Cue(1.5, CueKind.turn, 'In 3 metres, turn left.', priority: 1, key: 'turn:10.0:pre');
    expect(q.offer(turn, 1.5), isNull);
    // Found: the loss being said is cut at once, the queued loss is dropped, the turn instruction is kept.
    final found = Cue(2, CueKind.position, 'Position found.', priority: 1, key: 'certain', tag: locGood,
        cancels: const {locBad});
    expect(q.offer(found, 2), same(found));
    expect(q.dropped, containsAll([lost, again]));
    expect(q.finished(3), same(turn));
    // And a new loss cancels a "Position found." that waits.
    final q2 = SpeechQueue();
    q2.offer(turn, 0);
    q2.offer(found, 0.5);
    final loss = GuidanceEngine.bad(1, 'Position uncertain.', priority: 1);
    q2.offer(loss, 1);
    expect(q2.dropped, contains(found));
    expect(q2.finished(2), same(loss));
  });

  test('not guiding, finding and losing the position is quiet; a 30 s old fix stays good (issues 205650, 221521)', () {
    final e = GuidanceEngine(plan);
    final out = <(double, Cue)>[];
    void run(double t0, double t1, LocState Function(double t) loc) {
      for (var t = t0; t < t1; t += 0.2) {
        for (final c in e.update(t, p3: [2, 0, 0], forward3: [1, 0, 0], level: 0, loc: loc(t))) {
          out.add((t, c));
        }
      }
    }
    LocState fix(double t, double at) => LocState(known: true, tracking: true, errorM: 0.3, probability: 0.99, fixAge: t - at);
    run(0, 1, (t) => fix(t, 0));
    expect(e.certain, isTrue);
    // Tracking mode: one query per 30 s. The position stays certain between the fixes.
    run(1, 95, (t) => fix(t, (t / 30).floor() * 30.0));
    expect(e.certain, isTrue);
    run(95, 140, (t) => const LocState(known: true, tracking: true, errorM: 0.3, probability: 0.3, fixAge: 1));
    expect(e.certain, isFalse);
    run(140, 150, (t) => fix(t, 140));
    expect(e.certain, isTrue);
    expect(out, isEmpty);
  });

  test('"Position found." never cuts an instruction: it waits for it', () {
    final q = SpeechQueue();
    final turn = Cue(0, CueKind.turn, 'In 3 metres, turn left.', priority: 1, key: 'turn:10.0:pre');
    expect(q.offer(turn, 0), same(turn));
    final found = Cue(0.5, CueKind.position, 'Position found.', priority: 1, key: 'certain');
    expect(q.offer(found, 0.5), isNull); // queued
    expect(q.finished(6.0), same(found)); // 5.5 s later: still said
  });

  test('"You are at X" only near the goal, not again until the user moved; walking away ends the directions', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    final w = Walk(e)..along(const [P2(0, 0), P2(10, 0), P2(10, 6.0)]);
    expect(e.state, GuidanceState.arrived);
    e.update(w.t, p3: [10, 0, 6], forward3: [1, 0, 0], level: 0, loc: good);
    expect(e.whereAmI(w.t).single.text, contains('You are at the kitchen.'));
    expect(e.whereAmI(w.t + 1).single.text, isNot(contains('You are at'))); // not repeated without moving
    // 2.5 m away (still in the kitchen): not "at" it.
    e.update(w.t + 2, p3: [12, 0, 4.5], forward3: [1, 0, 0], level: 0, loc: good);
    expect(e.whereAmI(w.t + 2).single.text, isNot(contains('You are at')));
    // Walked away: the directions are over.
    stand(w, const P2(2, 0), [1, 0, 0], 1);
    expect(e.route, isNull);
    expect(e.state, GuidanceState.idle);
    expect(e.whereAmI(w.t).single.text, isNot(contains('kitchen.')));
  });

  test('fast corrections: facing more than 60 degrees away, or more than 1 m off the route, for 1.5 s', () {
    final p = NavPlan.fromJson(planJson()); // no walls: the corrections, not the wall help
    final r = NavRoute.fromJson(longRoute(), p);
    final e = GuidanceEngine(p)..setRoute(r, 0);
    final w = Walk(e)..along(const [P2(0, 0), P2(6, 0)]);
    // Standing, facing 90 degrees off the route.
    final c = stand(w, const P2(6, 0), [0, 0, 1], 4).where((c) => c.key == 'facing').toList();
    expect(c, isNotEmpty);
    expect(c.first.text, "The route is at 3 o'clock.");
    // Walking 1.2 m beside the route.
    final w2 = Walk(GuidanceEngine(p)..setRoute(r, 0))..along(const [P2(0, 0), P2(3, 0), P2(4, 1.2), P2(12, 1.2)]);
    final bear = w2.cues.where((c) => c.$3.key == 'bear').toList();
    expect(bear, isNotEmpty);
    expect(bear.first.$3.text, contains('Bear to'));
    expect(bear.first.$1, lessThan(7)); // within about 2 s of being 1 m off (at 4 s)
  });

  test('one localized rule (#319): the status line and the spoken directions agree', () {
    // The rule as lib/localization.dart uses it for 'Localized' / 'Odometry only'.
    bool rule(double? age, double walked, bool missed) => LocalizationRule.localized(
        aligned: true, probability: 0.99, fixAge: age, walkedSinceFix: walked, lastFrameMissed: missed);
    expect(rule(5, 1, true), isTrue); // a fresh fix
    expect(rule(25, 0.5, false), isTrue); // a still phone queried every 30 s, the frames agree: still localized
    expect(rule(12, 1, true), isFalse); // 10 s or more and the last frame did not agree
    expect(rule(4, 3.5, false), isFalse); // more than 3 m walked since the fix
    expect(rule(null, 0, false), isFalse); // no map fix yet
    // The engine follows the host's decision exactly (after its 1.5-2 s debounce), whatever its own estimate says.
    final e = GuidanceEngine(plan);
    final states = <(double, double?, double, bool)>[
      for (var t = 0.0; t < 20; t += 0.2) (t, t, 0.5, false), // fresh enough: localized
      for (var t = 20.0; t < 40; t += 0.2) (t, 12, 1.0, true), // odometry only
      for (var t = 40.0; t < 60; t += 0.2) (t, 2, 0.2, false), // localized again
    ];
    for (final (t, age, walked, missed) in states) {
      final loc = LocState(known: true, tracking: true, errorM: 5, probability: 0.99, fixAge: age,
          localized: rule(age, walked, missed));
      e.update(t, p3: [2, 0, 0], forward3: [1, 0, 0], level: 0, loc: loc);
      if (t % 20 > 3) expect(e.certain, loc.localized, reason: 't=$t');
    }
  });

  test('odometry only (#319) while guiding: the directions go on and the arrival is said (walked_lakehouse 11-29)', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    // A fix at the start, then no new one: after 3 m of walking the host's rule says odometry only.
    final w = Walk(e)
      ..along(const [P2(0, 0), P2(10, 0), P2(10, 6.5)],
          loc: (t) => LocState(known: true, tracking: true, errorM: 0.3, probability: 0.99, fixAge: t,
              localized: t < 3));
    for (final c in w.cues) {
      printOnFailure('${c.$1.toStringAsFixed(1)} ${c.$2} ${c.$3.text}');
    }
    expect(e.certain, isFalse);
    expect(w.texts, contains("Turn to 9 o'clock. 6 metres to the kitchen."));
    expect(w.texts, contains('You have arrived at the kitchen.'));
    expect(e.state, GuidanceState.arrived);
    // The start still waits for a real fix.
    final e2 = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    final c2 = e2.update(0, p3: [0, 0, 0], forward3: [1, 0, 0], level: 0,
        loc: const LocState(known: true, tracking: true, probability: 0.99, fixAge: 20, localized: false));
    expect(c2, isEmpty);
  });

  test('guiding: "Tracking is back." only if the warning was said in the same activity (#288 work item)', () {
    final e = GuidanceEngine(plan);
    final out = <Cue>[];
    void run(double t0, double t1, bool ok) {
      for (var t = t0; t < t1; t += 0.2) {
        out.addAll(e.update(t, p3: [2, 0, 0], forward3: [1, 0, 0], level: 0,
            loc: ok ? good : const LocState(known: true, tracking: false)));
      }
    }
    e.setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    run(0, 2, true);
    out.clear();
    run(2, 40, false); // lost 38 s while guiding: the warning
    expect(out.map((c) => c.text), [GuidanceEngine.lostText]);
    e.stop(); // the user stops the directions: another activity
    run(40, 45, true);
    expect(out.map((c) => c.text), [GuidanceEngine.lostText]); // no "Tracking is back."
    // Idle: a long loss and the recovery are quiet.
    run(45, 100, false);
    run(100, 105, true);
    expect(out, hasLength(1));
  });

  test('a destination chosen by voice or tap: the start says the route length after "Starting directions"', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0, announced: true);
    final c = e.update(0, p3: [0, 0, 0], forward3: [1, 0, 0], level: 0, loc: good);
    expect(c.single.text, '16 metres to go. Straight ahead, walk 10 metres.');
  });
}
