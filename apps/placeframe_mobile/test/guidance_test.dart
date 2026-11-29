// Guidance engine (lib/guidance.dart): synthetic walks on a small plan, and a recorded walk on the lakehouse.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/geo.dart';
import 'package:placeframe_mobile/guidance.dart';

// Two levels. Level 0: a hallway (x 0..10, z -1..1) and a kitchen (x 9..14, z 1..7) with a doorway at (10, 1);
// a bathroom far away. Level 1 above, reached by stairs from (10, -1) to (10, -5) (the stairs run along -z).
// gravity_up is -y, as in the Placeframe maps: going +x then +z is a left turn.
Map<String, dynamic> planJson() => {
      'schema': 'placeframe.floorplan/1',
      'map_id': 'test',
      'frame': {'gravity_up': [0.0, -1.0, 0.0]},
      'levels': [
        {
          'index': 0, 'name': 'main', 'floor_height': -1.3, 'stairs': ['st'],
          'rooms': [
            {'id': 'L0_room_0', 'name': 'hallway', 'label': 'hallway', 'confidence': 0.8,
             'outer': [[-1, -1], [10, -1], [10, 1], [-1, 1]], 'center': [5, 0]},
            {'id': 'L0_room_1', 'name': 'kitchen', 'label': 'kitchen', 'confidence': 0.9,
             'outer': [[9, 1], [14, 1], [14, 7], [9, 7]], 'center': [11.5, 4], 'goal': [10, 6]},
            {'id': 'L0_room_2', 'name': 'bathroom', 'label': 'bathroom 1', 'confidence': 0.9,
             'outer': [[-10, -1], [-6, -1], [-6, 3], [-10, 3]], 'center': [-8, 1]},
          ],
          'room_links': [
            {'id': 'L0_link_0', 'rooms': ['L0_room_0', 'L0_room_1'], 'type': 'doorway', 'center': [9.5, 1.0], 'width_m': 0.9},
          ],
        },
        {
          'index': 1, 'name': 'upper', 'floor_height': 1.5, 'stairs': ['st'],
          'rooms': [
            {'id': 'L1_room_0', 'name': 'bathroom', 'label': 'bathroom 2', 'confidence': 0.9,
             'outer': [[8, -9], [12, -9], [12, -5], [8, -5]], 'center': [10, -7]},
          ],
          'room_links': [],
        },
      ],
      'stairs': [
        {'id': 'st', 'from_level': 0, 'to_level': 1, 'steps_estimate': 15, 'rise_m': 2.8,
         'bottom': [10, -1], 'top': [10, -5], 'footprint': [[9.5, -1], [10.5, -1], [10.5, -5], [9.5, -5]]},
      ],
    };

// The L route of route.py's schema: east along the hallway, a box on the right at 5 m, left at (10, 0) through the
// doorway into the kitchen.
Map<String, dynamic> lRoute() => {
      'schema': 'placeframe.route/1', 'style': 'direct', 'length_m': 16.0,
      'legs': [
        {'type': 'walk', 'level': 0, 'polyline': [[0, 0], [10, 0], [10, 6]], 'length_m': 16.0},
      ],
      'steps': [
        {'type': 'start', 'level': 0, 'p': [0, 0], 'room_id': 'L0_room_0'},
        {'type': 'walk', 'level': 0, 'from': [0, 0], 'to': [10, 0], 'distance_m': 10.0, 'heading_deg': 0.0,
         'turn_deg': null, 'turn': null, 'zone': 'passage', 'edge_side': null,
         'hazards': [{'type': 'low_obstacle', 'id': 'h1', 'label': 'box', 'distance_m': 0.4, 'side': 'right', 'at_m': 5.0}],
         'passes': [], 'landmarks': []},
        {'type': 'walk', 'level': 0, 'from': [10, 0], 'to': [10, 6], 'distance_m': 6.0, 'heading_deg': 90.0,
         'turn_deg': 90.0, 'turn': 'left', 'zone': 'open', 'edge_side': null, 'hazards': [], 'passes': [],
         'landmarks': [
           {'type': 'door', 'id': 'd1', 'width_m': 0.9, 'at_m': 1.0},
           {'type': 'enter_room', 'id': 'L0_room_1', 'name': 'kitchen', 'at_m': 1.2},
         ]},
        {'type': 'arrive', 'level': 0, 'p': [10, 6], 'room_id': 'L0_room_1', 'room_name': 'kitchen'},
      ],
      'goal': {'level': 0, 'p': [10, 6], 'room_id': 'L0_room_1', 'room_name': 'kitchen'},
    };

// Up the stairs: (6, 0) -> (10, -1) bottom, stairs to (10, -5) on level 1, then 3 m to the bathroom.
Map<String, dynamic> stairsRoute() => {
      'schema': 'placeframe.route/1', 'style': 'direct', 'length_m': 11.9,
      'legs': [
        {'type': 'walk', 'level': 0, 'polyline': [[6, -1], [10, -1]], 'length_m': 4.0},
        {'type': 'stairs', 'stairs_id': 'st', 'direction': 'up', 'from_level': 0, 'to_level': 1,
         'polyline': [[10, -1], [10, -5]], 'length_m': 4.9, 'steps_estimate': 15},
        {'type': 'walk', 'level': 1, 'polyline': [[10, -5], [10, -8]], 'length_m': 3.0},
      ],
      'steps': [
        {'type': 'start', 'level': 0, 'p': [6, -1]},
        {'type': 'walk', 'level': 0, 'from': [6, -1], 'to': [10, -1], 'distance_m': 4.0, 'turn': null,
         'hazards': [], 'landmarks': [], 'passes': []},
        {'type': 'stairs', 'stairs_id': 'st', 'direction': 'up', 'from_level': 0, 'to_level': 1,
         'to_level_name': 'upper', 'steps_estimate': 15, 'distance_m': 4.9, 'turn': 'right', 'turn_deg': -90},
        {'type': 'walk', 'level': 1, 'from': [10, -5], 'to': [10, -8], 'distance_m': 3.0, 'turn': 'straight',
         'turn_deg': 0, 'hazards': [], 'landmarks': [], 'passes': []},
        {'type': 'arrive', 'level': 1, 'p': [10, -8], 'room_id': 'L1_room_0', 'room_name': 'bathroom'},
      ],
      'goal': {'level': 1, 'p': [10, -8], 'room_id': 'L1_room_0', 'room_name': 'bathroom'},
    };

const good = LocState(known: true, tracking: true, errorM: 0.3, probability: 0.99, fixAge: 2);

class Walk {
  Walk(this.engine);
  final GuidanceEngine engine;
  final cues = <(double, P2, Cue)>[];
  double t = 0;

  // Walks the polyline at [speed] m/s, 5 poses per second, facing the walking direction. [offset]: added to each
  // position (localization error); [level]: level per position; [loc]: localization state per time.
  void along(List<P2> path, {double speed = 1.0, P2 Function(double t)? offset, int Function(P2 p)? level,
      LocState Function(double t)? loc, double startAt = 0}) {
    for (var i = 0; i + 1 < path.length; i++) {
      final a = path[i], b = path[i + 1];
      final n = math.max(1, (a.dist(b) / speed * 5).round());
      final d = b - a;
      final f = d * (1 / d.length);
      for (var k = 0; k < n; k++) {
        final p = a + d * (k / n);
        final o = offset?.call(t) ?? const P2(0, 0);
        final q = p + o;
        for (final c in engine.update(t, p3: [q.x, 0, q.z], forward3: [f.x, 0, f.z], level: level?.call(p) ?? 0,
            loc: loc?.call(t) ?? good)) {
          cues.add((t, p, c));
        }
        t += 0.2;
      }
    }
  }

  List<String> get texts => [for (final c in cues) c.$3.text];
  (double, P2, Cue)? first(bool Function(Cue c) f) => cues.where((c) => f(c.$3)).firstOrNull;
}

void main() {
  final plan = NavPlan.fromJson(planJson());

  test('clock face: 12 ahead, 3 right, 9 left, 6 behind', () {
    expect(clockHour(0), 12);
    expect(clockHour(-90), 3);
    expect(clockHour(90), 9);
    expect(clockHour(180), 6);
    expect(clockHour(-30), 1);
    expect(clockHour(-165), 6);
    expect(metres(0.4), '1 metre');
    expect(metres(4.6), '5 metres');
    expect(metres(23), '25 metres');
  });

  test('left and right follow gravity_up (y down in the Placeframe maps)', () {
    expect(plan.turn(0, 90), greaterThan(0)); // +x then +z: left
    final flipped = NavPlan.fromJson(planJson()..['frame'] = {'gravity_up': [0.0, 1.0, 0.0]});
    expect(flipped.turn(0, 90), lessThan(0));
  });

  test('route steps become turns and events at their distance along the route', () {
    final r = NavRoute.fromJson(lRoute(), plan);
    expect(r.length, closeTo(16, 1e-9));
    expect(r.turns.single.s, closeTo(10, 1e-6));
    expect(r.turns.single.word, 'left');
    final hazard = r.events.firstWhere((e) => e.kind == 'hazard');
    expect(hazard.s, closeTo(5, 1e-6));
    expect(hazard.text, 'Box on your right in {d}.');
    // The door and the room behind it are one cue.
    expect(r.events.where((e) => e.kind == 'door').single.text, 'Door in {d}, into the kitchen.');
    expect(r.events.where((e) => e.kind == 'room'), isEmpty);
    expect(r.goalRoom?.name, 'kitchen');
  });

  test('a walk on the route: start, hazard, turn warning, turn, door, arrival; no re-route', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    final w = Walk(e)..along(const [P2(0, 0), P2(10, 0), P2(10, 6.5)]);
    final texts = w.texts;
    for (final c in w.cues) {
      printOnFailure('${c.$1.toStringAsFixed(1)} ${c.$2} ${c.$3.text}');
    }
    expect(texts.first, 'To the kitchen, 16 metres. Straight ahead, walk 10 metres.');
    final box = w.first((c) => c.text.startsWith('Box on your right'))!;
    expect(box.$2.x, inInclusiveRange(1.0, 3.0)); // 2-4 m before the box at x = 5
    final pre = w.first((c) => c.text.startsWith('In ') && c.text.endsWith('turn left.'))!;
    expect(pre.$2.x, inInclusiveRange(4.5, 7.0)); // 3-5.5 m before the turn (2.5 s at 1 m/s, plus the turn cue)
    final now = w.first((c) => c.key.endsWith(':now'))!;
    expect(now.$3.text, "Turn to 9 o'clock. 6 metres to the kitchen.");
    expect(now.$3.haptic, Haptic.turn);
    expect(now.$3.priority, 3);
    expect(now.$2.x, inInclusiveRange(8.5, 9.0)); // 1-1.5 m before the turn
    expect(texts, contains('Door in 4 metres, into the kitchen.'));
    final arrive = w.first((c) => c.kind == CueKind.arrive)!;
    expect(arrive.$3.text, 'You have arrived at the kitchen.');
    expect(arrive.$3.haptic, Haptic.arrive);
    expect(e.state, GuidanceState.arrived);
    expect(e.takeReroute(), isNull);
    expect(texts.where((t) => t.contains('off the route')), isEmpty);
  });

  test('a goal that route.py moved to another room: the cues say so (task #88)', () {
    // The kitchen goal (11.5, 4) is not reachable; route.py ends the route in the hallway at (8, 0).
    final j = {
      'schema': 'placeframe.route/1', 'style': 'direct', 'length_m': 8.0,
      'legs': [
        {'type': 'walk', 'level': 0, 'polyline': [[0, 0], [8, 0]], 'length_m': 8.0},
      ],
      'steps': [
        {'type': 'start', 'level': 0, 'p': [0, 0], 'room_id': 'L0_room_0'},
        {'type': 'walk', 'level': 0, 'from': [0, 0], 'to': [8, 0], 'distance_m': 8.0, 'heading_deg': 0.0,
         'turn_deg': null, 'turn': null, 'zone': 'passage', 'edge_side': null, 'hazards': [], 'passes': [],
         'landmarks': []},
        {'type': 'arrive', 'level': 0, 'p': [8, 0], 'room_id': 'L0_room_0', 'room_name': 'hallway'},
      ],
      'goal': {'level': 0, 'requested': [11.5, 4], 'p': [8, 0], 'snapped_m': 5.3, 'room_id': 'L0_room_0',
               'room_name': 'hallway', 'requested_room_id': 'L0_room_1', 'moved_to_connected_part': true},
    };
    final r = NavRoute.fromJson(j, plan);
    expect(r.goalMoved, isTrue);
    final e = GuidanceEngine(plan)..setRoute(r, 0);
    expect(e.goalName, 'the kitchen'); // the requested room, not the hallway where the route ends
    final w = Walk(e)..along(const [P2(0, 0), P2(8.2, 0)]);
    for (final c in w.cues) {
      printOnFailure('${c.$1.toStringAsFixed(1)} ${c.$2} ${c.$3.text}');
    }
    expect(w.texts.first, startsWith('There is no walkable way to the kitchen on the plan. '
        'To the nearest point to the kitchen, in the hallway, 8 metres.'));
    final arrive = w.first((c) => c.kind == CueKind.arrive && c.key == 'arrive')!;
    expect(arrive.$3.text, startsWith('You have arrived at the nearest point to the kitchen, in the hallway. '
        "The kitchen is at "));
    expect(arrive.$3.text, endsWith('with no walkable way on the plan.'));
    expect(w.texts.where((t) => t.contains('arrived at the kitchen')), isEmpty);
  });

  test('the clock direction is relative to where the user faces', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    // Standing at the start, facing +z (the route goes +x, which is then on the right: 3 o'clock).
    final c = e.update(0, p3: [0, 0, 0], forward3: [0, 0, 1], level: 0, loc: good);
    expect(c.single.text, "To the kitchen, 16 metres. Turn to 3 o'clock, walk 10 metres.");
  });

  test('localization noise of 0.6 m does not cause a re-route', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    final w = Walk(e)
      ..along(const [P2(0, 0), P2(10, 0), P2(10, 6.5)],
          offset: (t) => P2(0.3 * math.sin(t * 1.7), 0.6 * math.sin(t * 2.3)));
    expect(e.reroutes, 0);
    expect(w.texts.where((t) => t.contains('off the route')), isEmpty);
    expect(e.state, GuidanceState.arrived);
  });

  test('leaving the route: one re-route request, then the new route is announced', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    final w = Walk(e)..along(const [P2(0, 0), P2(10, 0), P2(14, 0)]); // walks past the turn
    final off = w.first((c) => c.kind == CueKind.offRoute && c.text.contains('off the route'))!;
    expect(off.$2.x, inInclusiveRange(11.4, 14.0)); // 1.5 m off, for 2 s
    expect(off.$3.haptic, Haptic.alert);
    final rq = e.takeReroute()!;
    expect(rq.at.x, greaterThan(11.4));
    expect(e.takeReroute(), isNull);
    expect(e.state, GuidanceState.rerouting);
    // The host plans again from here; the engine announces the new route.
    final back = lRoute()
      ..['legs'] = [
        {'type': 'walk', 'level': 0, 'polyline': [[14, 0], [10, 0.2], [10, 6]], 'length_m': 9.8}
      ]
      ..['steps'] = []
      ..['length_m'] = 9.8;
    e.setRoute(NavRoute.fromJson(back, plan), w.t, reason: 'reroute');
    final c = e.update(w.t, p3: [14, 0, 0], forward3: [1, 0, 0], level: 0, loc: good);
    expect(c.single.text, startsWith('New route, 10 metres. Turn to 6 o\'clock'));
  });

  test('walking the wrong way: "wrong way, turn around"', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    final w = Walk(e)..along(const [P2(0, 0), P2(6, 0), P2(1, 0)]);
    final wrong = w.first((c) => c.text.startsWith('Wrong way'))!;
    expect(wrong.$3.text, "Wrong way. Turn around, to 6 o'clock.");
  });

  test('a short loss while guiding (11 s) is silent; no turn instructions or re-routes until it is certain again', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    final w = Walk(e);
    // Certain for 3 s, then no fix: the error estimate grows past 1.5 m; certain again at 14 s.
    LocState loc(double t) => t < 3 || t > 14
        ? good
        : LocState(known: true, tracking: true, errorM: 0.3 + 0.3 * (t - 3), probability: 0.99, fixAge: t);
    w.along(const [P2(0, 0), P2(10, 0), P2(10, 6.5)], loc: loc, offset: (t) => t > 6 && t < 14 ? const P2(0, 2.5) : const P2(0, 0));
    for (final c in w.cues) {
      printOnFailure('${c.$1.toStringAsFixed(1)} ${c.$2} ${c.$3.text}');
    }
    expect(w.cues.where((c) => c.$3.kind == CueKind.position), isEmpty); // user issue 20261129-221521-456f7d
    expect(w.cues.where((c) => c.$1 > 9.5 && c.$1 < 15.5 && c.$3.kind == CueKind.turn), isEmpty); // uncertain from 9 s
    expect(e.reroutes, 0);
    expect(e.state, GuidanceState.arrived);
  });

  test('a loss of more than 30 s while guiding: one warning, then "Tracking is back." once', () {
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    final out = <(double, Cue)>[];
    void run(double t0, double t1, LocState Function(double t) loc) {
      for (var t = t0; t < t1; t += 0.2) {
        for (final c in e.update(t, p3: [2, 0, 0], forward3: [1, 0, 0], level: 0, loc: loc(t))) {
          out.add((t, c));
        }
      }
    }
    run(0, 2, (t) => good);
    out.clear();
    run(2, 40, (t) => const LocState(known: true, tracking: false));
    final warn = out.where((c) => c.$2.key == 'lost').toList();
    expect(warn.single.$2.text, GuidanceEngine.lostText);
    expect(warn.single.$1, closeTo(32, 0.3));
    run(40, 45, (t) => good);
    final back = out.where((c) => c.$2.text == 'Tracking is back.').toList();
    expect(back, hasLength(1));
    expect(back.single.$2.cancels, contains(locBad)); // cuts the warning if it is still playing
    out.clear();
    run(45, 50, (t) => const LocState(known: true, tracking: false)); // short: silent
    run(50, 55, (t) => good);
    expect(out.where((c) => c.$2.kind == CueKind.position), isEmpty);
  });

  test('stairs: early warning, "stairs up now" before the first step, the level reached', () {
    final r = NavRoute.fromJson(stairsRoute(), plan);
    expect(r.stairsPieces.single.up, isTrue);
    final e = GuidanceEngine(plan)..setRoute(r, 0);
    final w = Walk(e)
      ..along(const [P2(6, -1), P2(10, -1), P2(10, -5), P2(10, -8.5)], speed: 0.8,
          level: (p) => p.z < -3 ? 1 : 0);
    expect(w.texts.first, 'To the bathroom, 12 metres, stairs up. Straight ahead. 4 metres to the stairs up, 15 steps.');
    final now = w.first((c) => c.text.startsWith('Stairs up now'))!;
    expect(now.$3.text, 'Stairs up now, 15 steps. Hold the handrail.');
    expect(now.$3.priority, 4);
    expect(now.$2.x, inInclusiveRange(8.0, 9.0)); // 1-2 m before the first step
    final top = w.first((c) => c.text.startsWith('Top of the stairs'))!;
    expect(top.$3.text, startsWith('Top of the stairs, upper level.'));
    expect(top.$2.z, lessThan(-3.5));
    expect(e.state, GuidanceState.arrived);
  });

  test('where am I: rooms, doorways, outside; and the next instruction', () {
    expect(plan.roomAt(0, const P2(12, 4)).text, 'You are in the kitchen.');
    // In the doorway: the room the user is in comes first.
    expect(plan.roomAt(0, const P2(9.5, 1.1)).text, 'You are in the doorway between the kitchen and the hallway.');
    expect(plan.roomAt(0, const P2(9.5, 0.9)).text, 'You are in the doorway between the hallway and the kitchen.');
    expect(plan.roomAt(0, const P2(-8, 1)).text, 'You are in bathroom 1.');
    expect(plan.roomAt(0, const P2(10, -3)).text, 'You are at the stairs that go up to the upper level.');
    expect(plan.roomAt(0, const P2(30, 30)).text, 'You are outside the mapped rooms.');
    final e = GuidanceEngine(plan)..setRoute(NavRoute.fromJson(lRoute(), plan), 0);
    e.update(0, p3: [2, 0, 0], forward3: [1, 0, 0], level: 0, loc: good);
    expect(e.whereAmI(0.2).single.text,
        "You are in the hallway. Facing the doorway to the kitchen, 8 metres ahead. Main level. "
        "Walk 8 metres, straight ahead. Then turn left.");
  });

  test('spoken room names: synonyms, numbers, the nearest first', () {
    final near = plan.findRooms('restroom', level: 0, at: const P2(9, -1));
    expect(near.map((t) => t.room.label), ['bathroom 2', 'bathroom 1']); // up the stairs is nearer than 17 m away
    expect(plan.findRooms('the loo', level: 0, at: const P2(-5, 0)).first.room.label, 'bathroom 1');
    expect(plan.findRooms('bathroom 2').single.room.id, 'L1_room_0');
    expect(plan.findRooms('kitchenette').single.room.name, 'kitchen');
    expect(plan.findRooms('garage'), isEmpty);
    final list = plan.destinations(level: 0, at: const P2(0, 0));
    expect(list.first.room.name, 'hallway');
  });

  test('speech queue: urgent cues cut, room names wait for silence, stale cues are dropped', () {
    final q = SpeechQueue();
    Cue c(double t, int p, String text, {String key = '', double? at, CueKind kind = CueKind.info}) =>
        Cue(t, kind, text, priority: p, key: key, routeS: at);
    expect(q.offer(c(0, 1, 'a'), 0)?.text, 'a');
    expect(q.offer(c(0.1, 0, 'room'), 0.1), isNull); // dropped: something is being said
    expect(q.offer(c(0.2, 1, 'b'), 0.2), isNull); // queued
    expect(q.offer(c(0.3, 3, 'turn now'), 0.3)?.text, 'turn now'); // cuts "a"
    expect(q.offer(c(0.4, 4, 'stairs now'), 0.4)?.text, 'stairs now'); // cuts the turn
    expect(q.finished(1.0)?.text, 'b');
    expect(q.offer(c(5, 1, 'door', at: 10), 5), isNull);
    expect(q.finished(6, progress: 10.5), isNull); // the door was passed
    expect(q.dropped.map((x) => x.text), containsAll(['room', 'door']));
  });

  test('recorded lakehouse walk: the session follows the phone, arrives, no false re-route', () {
    final fx = jsonDecode(File('test/fixtures/guidance_lakehouse_walk.json').readAsStringSync()) as Map<String, dynamic>;
    final lake = NavPlan.fromJson(
        jsonDecode(File('test/fixtures/floorplan_lakehouse_rooms.json').readAsStringSync()) as Map<String, dynamic>);
    final track = fx['track'] as Map<String, dynamic>;
    Pose pose(Map<String, dynamic> j) => Pose([for (final v in j['q'] as List) (v as num).toDouble()],
        [for (final v in j['t'] as List) (v as num).toDouble()]);
    for (final trip in (fx['trips'] as List).cast<Map<String, dynamic>>()) {
      final session = GuidanceSession(lake);
      final resps = (track['responses'] as List).cast<Map<String, dynamic>>();
      var ri = 0;
      final cues = <Cue>[];
      final t0 = (trip['route_at'] as num).toDouble(), t1 = (trip['t1'] as num).toDouble();
      var routed = false;
      for (final p in (track['poses'] as List).cast<Map<String, dynamic>>()) {
        final t = (p['t'] as num).toDouble();
        if (t > t1 + 20) break;
        while (ri < resps.length && (resps[ri]['avail'] as num) <= t) {
          final r = resps[ri++];
          session.onResponse((r['t'] as num).toDouble(),
              probability: (r['probability'] as num).toDouble(), sigmaM: (r['sigma_m'] as num?)?.toDouble(),
              frameAgreed: r['frame_agreed'] == true,
              odomFromMap: r['align'] == null ? null : pose(r['align'] as Map<String, dynamic>));
        }
        if (!routed && t >= t0) {
          session.engine.setRoute(NavRoute.fromJson(trip['route'] as Map<String, dynamic>, lake), t,
              goal: trip['goal_name'] as String);
          routed = true;
        }
        final out = session.onPose(t, pose(p['odom'] as Map<String, dynamic>));
        if (routed) cues.addAll(out);
        if (session.engine.state == GuidanceState.arrived) break;
      }
      final texts = cues.map((c) => c.text).toList();
      expect(texts.first, startsWith('To ${trip['goal_name']},'), reason: trip['name'] as String);
      expect(session.engine.state, GuidanceState.arrived, reason: '${trip['name']}: $texts');
      expect(session.engine.reroutes, 0, reason: trip['name'] as String);
      expect(texts.where((t) => t.contains('uncertain')), isEmpty);
    }
  });
}
