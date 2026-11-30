import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

// A vector floor plan of a map (schema placeframe.floorplan/1, served by the map-updater at
// GET <mapper>/maps/<map id>/floorplan): per level, walls, walkable areas, rooms, objects, stairs, hazards and a
// walking graph. Every 2-D point is [x, z] of the map frame (OpenCV axes, y roughly down); a point of level k is the
// map point P on that level's floor, dot(gravityUp, P) = floorHeight. Unknown keys are ignored.
class FloorPlan {
  FloorPlan({required this.mapId, required this.name, required this.gravityUp, required this.levels,
      required this.stairs});

  factory FloorPlan.fromJson(Map<String, dynamic> j) {
    final up = _list(j['frame'] is Map ? (j['frame'] as Map)['gravity_up'] : null).map(_d).toList();
    return FloorPlan(
      mapId: (j['map_id'] as String?) ?? '',
      name: (j['name'] as String?) ?? '',
      gravityUp: up.length == 3 ? up : const [0.0, -1.0, 0.0],
      levels: [for (final (k, l) in _maps(j['levels']).indexed) FloorLevel.fromJson(l, k)]
        ..sort((a, b) => a.floorHeight.compareTo(b.floorHeight)),
      stairs: [for (final s in _maps(j['stairs'])) PlanStairs.fromJson(s)],
    );
  }

  final String mapId, name;
  final List<double> gravityUp; // unit vector in the map frame
  final List<FloorLevel> levels; // bottom first
  final List<PlanStairs> stairs;

  // Height of a map point along gravityUp: the same measure as a level's floorHeight.
  double heightOf(List<double> mapPoint) =>
      gravityUp[0] * mapPoint[0] + gravityUp[1] * mapPoint[1] + gravityUp[2] * mapPoint[2];

  // The map point (x, y, z) that the level's 2-D point [x, z] stands for: on the level's floor.
  List<double> mapPointOnLevel(FloorLevel level, double x, double z) =>
      [x, (level.floorHeight - gravityUp[0] * x - gravityUp[2] * z) / gravityUp[1], z];

  // The plan-to-display transform of a level: a level's floor is a plane, so a rigid display-from-map transform
  // (row-major rotation [r], translation [t]) takes its 2-D points to display x, z by one affine map.
  PlanAffine displayAffine(FloorLevel level, List<double> r, List<double> t) {
    final ux = gravityUp[0], uy = gravityUp[1], uz = gravityUp[2];
    final c0 = level.floorHeight / uy, cx = -ux / uy, cz = -uz / uy; // map y = c0 + cx x + cz z
    return PlanAffine(
      r[0] + r[1] * cx, r[2] + r[1] * cz, r[1] * c0 + t[0],
      r[6] + r[7] * cx, r[8] + r[7] * cz, r[7] * c0 + t[2],
    );
  }

  List<PlanStairs> stairsOf(FloorLevel level) => stairs.where((s) => level.stairIds.contains(s.id)).toList();
}

// display x = a x + b z + c, display z = d x + e z + f, for a level's 2-D point [x, z].
class PlanAffine {
  const PlanAffine(this.a, this.b, this.c, this.d, this.e, this.f);
  final double a, b, c, d, e, f;

  List<double> apply(double x, double z) => [a * x + b * z + c, d * x + e * z + f];

  // Then into the screen: centred on display (cx, cz) at [scale] pixels per metre, in a [size] canvas.
  Float64List screenMatrix(Size size, double scale, double cx, double cz) {
    final ox = size.width / 2 + scale * (c - cx), oy = size.height / 2 + scale * (f - cz);
    return Float64List.fromList([scale * a, scale * d, 0, 0, scale * b, scale * e, 0, 0, 0, 0, 1, 0, ox, oy, 0, 1]);
  }
}

class FloorLevel {
  FloorLevel({required this.index, required this.name, required this.floorHeight, required this.ceilingHeight,
      required this.cameraHeight, required this.walls, required this.openings, required this.walkable,
      required this.passages, required this.rooms, required this.objects, required this.hazards,
      required this.stairIds, required this.navEdges});

  factory FloorLevel.fromJson(Map<String, dynamic> j, int k) => FloorLevel(
        index: (j['index'] as num?)?.toInt() ?? k,
        name: (j['name'] as String?) ?? 'level ${k + 1}',
        floorHeight: _d(j['floor_height']),
        ceilingHeight: (j['ceiling_height_m'] as num?)?.toDouble(),
        cameraHeight: (j['camera_height_m'] as num?)?.toDouble(),
        walls: [for (final w in _maps(j['walls'])) _points(w['polyline'])],
        openings: [for (final o in _maps(j['openings'])) _point(o['center'])],
        walkable: [for (final w in _maps(j['walkable'])) PlanArea.fromJson(w)],
        passages: [for (final z in _maps(j['zones'])) if (z['type'] == 'passage') PlanArea.fromJson(z)],
        rooms: [for (final r in _maps(j['rooms'])) PlanRoom.fromJson(r)],
        objects: [for (final o in _maps(j['objects'])) PlanObject.fromJson(o)],
        hazards: [for (final h in _maps(j['hazards'])) PlanHazard.fromJson(h)],
        stairIds: _list(j['stairs']).whereType<String>().toSet(),
        navEdges: [for (final e in _maps(j['nav_graph'] is Map ? (j['nav_graph'] as Map)['edges'] : null)) _points(e['polyline'])],
      );

  final int index;
  final String name;
  final double floorHeight; // along the plan's gravityUp
  final double? ceilingHeight, cameraHeight; // metres above the floor
  final List<List<Offset>> walls; // polylines
  final List<Offset> openings;
  final List<PlanArea> walkable, passages;
  final List<PlanRoom> rooms;
  final List<PlanObject> objects;
  final List<PlanHazard> hazards;
  final Set<String> stairIds;
  final List<List<Offset>> navEdges;
}

class PlanArea {
  PlanArea(this.outer, this.holes);
  factory PlanArea.fromJson(Map<String, dynamic> j) =>
      PlanArea(_points(j['outer']), [for (final h in _list(j['holes'])) _points(h)]);
  final List<Offset> outer;
  final List<List<Offset>> holes;
}

class PlanRoom {
  PlanRoom(this.name, this.confidence, this.outer, this.center, {this.id = '', this.userName});
  factory PlanRoom.fromJson(Map<String, dynamic> j) => PlanRoom((j['name'] as String?) ?? 'room',
      (j['confidence'] as num?)?.toDouble() ?? 0, _points(j['outer']), _point(j['center']),
      id: (j['id'] as String?) ?? '', userName: j['label_source'] == 'user' ? j['label'] as String? : null);
  final String id, name;
  final double confidence;
  final List<Offset> outer;
  final Offset center;
  String? userName; // the name a user gave the room (task #344), shown instead of the plan's name
  // Shown with "?" when the name is a weak guess, as in the web viewer.
  String get label => userName ?? (confidence < 0.4 ? '$name?' : name);

  // A rename (task #344): the room of [id] in [plan] shows [name]. False when the plan has no such room.
  static bool rename(FloorPlan plan, String id, String name) {
    for (final l in plan.levels) {
      for (final r in l.rooms) {
        if (r.id == id) {
          r.userName = name;
          return true;
        }
      }
    }
    return false;
  }
}

class PlanObject {
  PlanObject(this.label, this.category, this.corners, this.center);
  factory PlanObject.fromJson(Map<String, dynamic> j) => PlanObject((j['label'] as String?) ?? '',
      (j['category'] as String?) ?? '', _points(j['corners']), _point(j['center']));
  final String label, category;
  final List<Offset> corners;
  final Offset center;
}

class PlanHazard {
  PlanHazard(this.type, this.center);
  factory PlanHazard.fromJson(Map<String, dynamic> j) => PlanHazard((j['type'] as String?) ?? '', _point(j['center']));
  final String type; // low_obstacle, floor_step, narrow_passage, stairs_up, stairs_down
  final Offset center;
  bool get isStairs => type.startsWith('stairs');
}

class PlanStairs {
  PlanStairs(this.id, this.fromLevel, this.toLevel, this.footprint);
  factory PlanStairs.fromJson(Map<String, dynamic> j) => PlanStairs((j['id'] as String?) ?? '',
      (j['from_level'] as num?)?.toInt() ?? 0, (j['to_level'] as num?)?.toInt() ?? 0, _points(j['footprint']));
  final String id;
  final int fromLevel, toLevel;
  final List<Offset> footprint; // at the lower floor
}

// Picks the level the phone is on from its height in the map. The phone's floor is estimated as its height minus a
// typical holding height; level k owns the floor heights between the midpoints to the levels below and above it.
// On stairs the estimate passes those midpoints slowly and with noise, so the current level is kept until the
// estimate is [hysteresis] past the midpoint.
class LevelChooser {
  LevelChooser({this.holdingHeight = 1.4, this.hysteresis = 0.35});

  final double holdingHeight, hysteresis;
  int? current;

  int? choose(FloorPlan plan, List<double> phoneMapPosition) =>
      chooseByHeight(plan.levels.map((l) => l.floorHeight).toList(), plan.heightOf(phoneMapPosition));

  // [floors]: floor heights, bottom first. [phoneHeight]: the phone's height along the same axis.
  int? chooseByHeight(List<double> floors, double phoneHeight) {
    if (floors.isEmpty) return current = null;
    final floor = phoneHeight - holdingHeight;
    double below(int k) => k == 0 ? double.negativeInfinity : (floors[k - 1] + floors[k]) / 2;
    double above(int k) => k == floors.length - 1 ? double.infinity : (floors[k] + floors[k + 1]) / 2;
    final c = current;
    if (c != null && c < floors.length && floor >= below(c) - hysteresis && floor < above(c) + hysteresis) return c;
    return current = Iterable<int>.generate(floors.length).firstWhere((k) => floor < above(k));
  }

  void reset() => current = null;
}

enum FloorPlanLayer {
  walkable('Walkable'),
  walls('Walls'),
  rooms('Rooms'),
  objects('Objects'),
  objectNames('Object names'),
  stairs('Stairs, hazards'),
  graph('Walking graph'),
  slices('Map points');

  const FloorPlanLayer(this.label);
  final String label;

  static const defaults = {walkable, walls, rooms, objects, stairs, slices};
}

// The paths of one level in plan coordinates, built once and transformed to the screen on each paint.
class LevelPaths {
  LevelPaths(FloorPlan plan, this.level)
      : walkable = _areas(level.walkable),
        passages = _areas(level.passages),
        walls = _lines(level.walls, false),
        rooms = _lines([for (final r in level.rooms) r.outer], true),
        objects = _lines([for (final o in level.objects) o.corners], true),
        stairs = _lines([for (final s in plan.stairsOf(level)) s.footprint], true),
        graph = _lines(level.navEdges, false);

  final FloorLevel level;
  final Path walkable, passages, walls, rooms, objects, stairs, graph;

  static Path _areas(List<PlanArea> areas) {
    final p = Path()..fillType = PathFillType.evenOdd;
    for (final a in areas) {
      for (final ring in [a.outer, ...a.holes]) {
        if (ring.length >= 3) p.addPolygon(ring, true);
      }
    }
    return p;
  }

  static Path _lines(List<List<Offset>> lines, bool close) {
    final p = Path();
    for (final l in lines) {
      if (l.length >= 2) p.addPolygon(l, close);
    }
    return p;
  }
}

// Draws a level as the web viewer does: walkable floor green (passages under 1.6 m yellow), rooms outlined in
// orange with their names, objects as violet boxes, stairs as orange footprints, hazards as crosses (orange: stairs,
// red: others), walls white with openings as blue squares, the walking graph light blue.
void paintFloorPlan(Canvas canvas, Size size, LevelPaths paths, PlanAffine affine, double scale, double cx, double cz,
    Set<FloorPlanLayer> layers, {String? fontFamily}) {
  final m = affine.screenMatrix(size, scale, cx, cz);
  Offset s(Offset p) => Offset(m[0] * p.dx + m[4] * p.dy + m[12], m[1] * p.dx + m[5] * p.dy + m[13]);
  Paint stroke(Color c, double w) => Paint()
    ..color = c
    ..style = PaintingStyle.stroke
    ..strokeWidth = w;
  Paint fill(Color c) => Paint()..color = c;
  final level = paths.level;
  bool on(FloorPlanLayer l) => layers.contains(l);

  if (on(FloorPlanLayer.walkable)) {
    canvas.drawPath(paths.walkable.transform(m), fill(const Color(0x1A5EC962)));
    canvas.drawPath(paths.passages.transform(m), fill(const Color(0x38E8C547)));
  }
  if (on(FloorPlanLayer.rooms)) canvas.drawPath(paths.rooms.transform(m), stroke(const Color(0xE6FFA050), 1.2));
  if (on(FloorPlanLayer.stairs)) {
    final st = paths.stairs.transform(m);
    canvas.drawPath(st, fill(const Color(0x73FDAE61)));
    canvas.drawPath(st, stroke(const Color(0xF2E66101), 1.5));
  }
  if (on(FloorPlanLayer.graph)) canvas.drawPath(paths.graph.transform(m), stroke(const Color(0xD94CC2FF), 1.2));
  if (on(FloorPlanLayer.objects)) {
    final ob = paths.objects.transform(m);
    canvas.drawPath(ob, fill(const Color(0x2EC8AAFF)));
    canvas.drawPath(ob, stroke(const Color(0xE6C8AAFF), 1));
    if (on(FloorPlanLayer.objectNames)) {
      for (final o in level.objects) {
        _label(canvas, s(o.center), o.label, const Color(0xFFD9C8FF), 8, fontFamily);
      }
    }
  }
  if (on(FloorPlanLayer.walls)) {
    canvas.drawPath(paths.walls.transform(m), stroke(const Color(0xF2FFFFFF), 2.5)..strokeCap = StrokeCap.butt);
    for (final o in level.openings) {
      canvas.drawRect(Rect.fromCenter(center: s(o), width: 5, height: 5), fill(const Color(0xFF4CC2FF)));
    }
  }
  if (on(FloorPlanLayer.stairs)) {
    for (final h in level.hazards) {
      final c = s(h.center), p = stroke(h.isStairs ? const Color(0xFFFF9A3C) : const Color(0xFFFF4D4D), 2);
      canvas.drawLine(c + const Offset(-4, -4), c + const Offset(4, 4), p);
      canvas.drawLine(c + const Offset(4, -4), c + const Offset(-4, 4), p);
    }
  }
  if (on(FloorPlanLayer.rooms)) {
    for (final r in level.rooms) {
      _label(canvas, s(r.center), r.label, const Color(0xFFFFB070), 11, fontFamily);
    }
  }
}

void _label(Canvas canvas, Offset at, String text, Color color, double px, String? fontFamily) {
  TextPainter painter(Paint? foreground, Color? c) => TextPainter(
      text: TextSpan(text: text, style: TextStyle(fontSize: px, fontFamily: fontFamily, foreground: foreground, color: c)),
      textDirection: TextDirection.ltr)
    ..layout();
  final halo = painter(Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 3
    ..color = const Color(0xD90F1115), null);
  final o = at - Offset(halo.width / 2, halo.height / 2);
  halo.paint(canvas, o);
  painter(null, color).paint(canvas, o);
}

double _d(Object? v) => (v as num?)?.toDouble() ?? 0;
List<Object?> _list(Object? v) => v is List ? v : const [];
Iterable<Map<String, dynamic>> _maps(Object? v) => _list(v).whereType<Map<String, dynamic>>();
Offset _point(Object? v) {
  final p = _list(v);
  return p.length >= 2 ? Offset(_d(p[0]), _d(p[1])) : Offset.zero;
}

List<Offset> _points(Object? v) => [for (final p in _list(v)) _point(p)];
