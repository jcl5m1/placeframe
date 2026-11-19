import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/floorplan.dart';
import 'package:placeframe_mobile/geo.dart';

// Fixtures: the plans the map-updater serves for Fairhills Ct (3 levels) and the lakehouse (1 level).
FloorPlan _fixture(String name) => FloorPlan.fromJson(
    jsonDecode(File('test/fixtures/floorplan_$name.json').readAsStringSync()) as Map<String, dynamic>);

List<double> _apply(Pose p, List<double> v) {
  final r = p.rotationMatrix, t = p.t;
  return [
    r[0] * v[0] + r[1] * v[1] + r[2] * v[2] + t[0],
    r[3] * v[0] + r[4] * v[1] + r[5] * v[2] + t[1],
    r[6] * v[0] + r[7] * v[1] + r[8] * v[2] + t[2],
  ];
}

Pose _rotation(List<double> axis, double angle, List<double> t) {
  final n = math.sqrt(axis.fold(0.0, (s, a) => s + a * a)), s = math.sin(angle / 2);
  return Pose([axis[0] / n * s, axis[1] / n * s, axis[2] / n * s, math.cos(angle / 2)], t);
}

void main() {
  group('parsing', () {
    test('Fairhills Ct: three levels, bottom first, with their contents', () {
      final plan = _fixture('fairhills');
      expect(plan.name, 'Fairhills Ct');
      expect(plan.levels.map((l) => l.name), ['basement', 'main', 'upper']);
      expect(plan.levels.map((l) => l.walls.length), [41, 60, 49]);
      final main = plan.levels[1];
      expect(main.rooms, hasLength(14));
      expect(main.objects, hasLength(109));
      expect(main.hazards, hasLength(16));
      expect(main.openings, hasLength(3));
      expect(main.walkable, isNotEmpty);
      expect(main.passages, isNotEmpty);
      expect(main.navEdges, isNotEmpty);
      expect(main.rooms.first.name, 'living room');
      expect(main.objects.first.corners, hasLength(4));
      expect(plan.stairsOf(main).map((s) => s.id), unorderedEquals(['stairs_0_1', 'stairs_1_2']));
      expect(plan.stairsOf(plan.levels[0]).map((s) => s.id), ['stairs_0_1']);
      expect(plan.gravityUp[1], closeTo(-1, 0.01)); // map y points roughly down
    });

    test('lakehouse: one level', () {
      final plan = _fixture('lakehouse');
      expect(plan.levels, hasLength(1));
      expect(plan.levels.single.walls, hasLength(141));
      expect(plan.stairs, isEmpty);
    });

    test('missing and unknown keys are tolerated', () {
      final plan = FloorPlan.fromJson({
        'schema': 'placeframe.floorplan/1',
        'future_key': {'x': 1},
        'levels': [
          {'floor_height': 1.0, 'walls': [{'polyline': [[0, 0], [1, 0]]}], 'new_layer': []},
          {'floor_height': -2.0},
        ],
      });
      expect(plan.gravityUp, [0.0, -1.0, 0.0]);
      expect(plan.levels.map((l) => l.floorHeight), [-2.0, 1.0]); // sorted bottom first
      expect(plan.levels[1].walls.single, [Offset.zero, const Offset(1, 0)]);
      expect(plan.levels[0].rooms, isEmpty);
      expect(FloorPlan.fromJson({}).levels, isEmpty);
    });

    test('room labels mark weak names', () {
      expect(PlanRoom('kitchen', 0.3, const [], Offset.zero).label, 'kitchen?');
      expect(PlanRoom('kitchen', 0.7, const [], Offset.zero).label, 'kitchen');
    });
  });

  group('level choice', () {
    const floors = [-4.18, -1.63, 1.29]; // Fairhills Ct
    const hold = 1.4;

    test('the level whose floor range holds the phone floor', () {
      for (final (k, f) in floors.indexed) {
        expect(LevelChooser().chooseByHeight(floors, f + hold), k);
      }
      expect(LevelChooser().chooseByHeight(floors, -20), 0); // below the lowest level: the lowest
      expect(LevelChooser().chooseByHeight(floors, 20), 2);
      expect(LevelChooser().chooseByHeight([], 0), isNull);
    });

    test('on stairs the level changes only past the midpoint plus the hysteresis', () {
      final c = LevelChooser(holdingHeight: hold, hysteresis: 0.35);
      final mid = (floors[0] + floors[1]) / 2;
      expect(c.chooseByHeight(floors, floors[0] + hold), 0);
      // Going up: still the basement just past the midpoint.
      expect(c.chooseByHeight(floors, mid + 0.3 + hold), 0);
      expect(c.chooseByHeight(floors, mid + 0.4 + hold), 1);
      // Back down a little (noise, or a step back): stays on the main level.
      expect(c.chooseByHeight(floors, mid - 0.3 + hold), 1);
      expect(c.chooseByHeight(floors, mid - 0.4 + hold), 0);
      // A jump of two levels switches at once.
      expect(c.chooseByHeight(floors, floors[2] + hold), 2);
    });

    test('from the phone map position, along gravity up', () {
      final plan = _fixture('fairhills'), main = plan.levels[1];
      final onFloor = plan.mapPointOnLevel(main, -3, 5);
      final up = plan.gravityUp;
      final phone = [for (var i = 0; i < 3; i++) onFloor[i] + up[i] * 1.5];
      expect(LevelChooser().choose(plan, phone), 1);
      final c = LevelChooser()..current = 2;
      expect(c.choose(plan, phone), 1);
    });
  });

  group('coordinate transform', () {
    final plan = _fixture('fairhills');

    test('a level point lies on the level floor', () {
      for (final level in plan.levels) {
        final p = plan.mapPointOnLevel(level, 1.5, -2.0);
        expect(plan.heightOf(p), closeTo(level.floorHeight, 1e-9));
        expect([p[0], p[2]], [1.5, -2.0]);
      }
    });

    test('the plan affine equals the 3-D display transform of the floor point', () {
      final displayFromMap = _rotation([0.3, 1, -0.2], 2.1, [0.4, -1.2, 3.3]);
      final r = displayFromMap.rotationMatrix;
      for (final level in plan.levels) {
        final affine = plan.displayAffine(level, r, displayFromMap.t);
        for (final (x, z) in [(0.0, 0.0), (-7.5, 4.0), (2.0, 12.0)]) {
          final d = _apply(displayFromMap, plan.mapPointOnLevel(level, x, z));
          final a = affine.apply(x, z);
          expect(a[0], closeTo(d[0], 1e-9));
          expect(a[1], closeTo(d[2], 1e-9));
        }
      }
    });

    test('the screen matrix centres the view on the display point', () {
      const affine = PlanAffine(0.8, -0.6, 1, 0.6, 0.8, -2);
      final m = affine.screenMatrix(const Size(400, 300), 20, 3, 4);
      final d = affine.apply(5, 6);
      final sx = m[0] * 5 + m[4] * 6 + m[12], sy = m[1] * 5 + m[5] * 6 + m[13];
      expect(sx, closeTo(200 + 20 * (d[0] - 3), 1e-9));
      expect(sy, closeTo(150 + 20 * (d[1] - 4), 1e-9));
    });
  });
}
