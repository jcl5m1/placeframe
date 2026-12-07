// Spoken walking directions for blind and low-vision users (task #43).
//
// The map-updater plans the route (POST <mapper>/maps/<map id>/route, schema placeframe.route/1: a polyline per
// level and turn-by-turn steps with doors, room changes, hazards and stairs). This file turns that route and the
// phone's tracked pose into short spoken instructions, on the phone:
//   GuidanceSession  the pose in the map from the AR odometry and the server's latest alignment (as the Localize
//                    screen does), the level, and how certain the position is
//   GuidanceEngine   progress along the route, and the cues: start, turns with clock-face directions ("turn to
//                    2 o'clock, then walk 5 metres"), warnings ahead of stairs and hazards, doors and room changes,
//                    arrival, off-route detection (asks the host for a new route), "position uncertain"
//   NavPlan          the parts of the floor plan (placeframe.floorplan/1) that the directions need: rooms, room
//                    links, stairs; "where am I" (roomAt) and spoken room names to rooms (findRooms), as
//                    floorplan/rooms_query.py of placeframe-insta360
//
// Pure Dart (no Flutter), so the same code runs in the app, in the unit tests and in the offline replay of recorded
// walks (tool/guidance_replay.dart). 2-D points are [x, z] of the map frame (OpenCV axes); see floorplan.dart.
import 'dart:math' as math;

import 'geo.dart';

// ------------------------------------------------------------------------------------------------ geometry

class P2 {
  const P2(this.x, this.z);
  factory P2.json(Object? v) {
    final l = v is List ? v : const [0, 0];
    return P2((l[0] as num).toDouble(), (l[1] as num).toDouble());
  }
  final double x, z;
  P2 operator -(P2 o) => P2(x - o.x, z - o.z);
  P2 operator +(P2 o) => P2(x + o.x, z + o.z);
  P2 operator *(double k) => P2(x * k, z * k);
  double dot(P2 o) => x * o.x + z * o.z;
  double get length => math.sqrt(x * x + z * z);
  double dist(P2 o) => (this - o).length;
  @override
  String toString() => '[${x.toStringAsFixed(2)}, ${z.toStringAsFixed(2)}]';
}

// Heading in the plan, degrees from +x towards +z (as floorplan/route.py heading_of).
double headingOf(P2 a, P2 b) => math.atan2(b.z - a.z, b.x - a.x) * 180 / math.pi;
double wrap180(double d) => (d + 180) % 360 - 180;

bool pointInPolygon(List<P2> poly, P2 q) {
  var inside = false;
  for (var i = 0, j = poly.length - 1; i < poly.length; j = i++) {
    final a = poly[i], b = poly[j];
    if ((a.z > q.z) != (b.z > q.z) && q.x < (b.x - a.x) * (q.z - a.z) / (b.z - a.z) + a.x) inside = !inside;
  }
  return inside;
}

double distToSegment(P2 q, P2 a, P2 b) {
  final d = b - a, l2 = d.dot(d);
  final t = l2 == 0 ? 0.0 : ((q - a).dot(d) / l2).clamp(0.0, 1.0);
  return q.dist(a + d * t);
}

// Signed area test: which side of a->b the point c is on.
double _cross(P2 a, P2 b, P2 c) => (b.x - a.x) * (c.z - a.z) - (b.z - a.z) * (c.x - a.x);

bool segmentsCross(P2 a, P2 b, P2 c, P2 d) {
  final d1 = _cross(c, d, a), d2 = _cross(c, d, b), d3 = _cross(a, b, c), d4 = _cross(a, b, d);
  return (d1 > 0) != (d2 > 0) && (d3 > 0) != (d4 > 0);
}

double segmentDist(P2 a, P2 b, P2 c, P2 d) {
  if (segmentsCross(a, b, c, d)) return 0;
  return [distToSegment(a, c, d), distToSegment(b, c, d), distToSegment(c, a, b), distToSegment(d, a, b)]
      .reduce(math.min);
}

// Distance along the ray q + t*dir (dir a unit vector) to the segment c-d, or null when the ray misses it.
double? rayHit(P2 q, P2 dir, P2 c, P2 d) {
  final e = d - c;
  final den = dir.x * e.z - dir.z * e.x;
  if (den.abs() < 1e-9) return null;
  final w = c - q;
  final t = (w.x * e.z - w.z * e.x) / den, u = (w.x * dir.z - w.z * dir.x) / den;
  return t >= 0 && u >= 0 && u <= 1 ? t : null;
}

P2 unitOf(double headingDeg) => P2(math.cos(headingDeg * math.pi / 180), math.sin(headingDeg * math.pi / 180));

double distToPolygon(List<P2> poly, P2 q) {
  var best = double.infinity;
  for (var i = 0; i < poly.length; i++) {
    best = math.min(best, distToSegment(q, poly[i], poly[(i + 1) % poly.length]));
  }
  return best;
}

List<P2> _pts(Object? v) => [for (final p in (v is List ? v : const [])) P2.json(p)];
Iterable<Map<String, dynamic>> _maps(Object? v) => (v is List ? v : const []).whereType<Map<String, dynamic>>();
double? _num(Object? v) => (v as num?)?.toDouble();
List<(P2, P2)> _segments(List<P2> line) => [for (var i = 1; i < line.length; i++) (line[i - 1], line[i])];

// ------------------------------------------------------------------------------------------------ floor plan

class NavRoom {
  NavRoom(Map<String, dynamic> j, this.level)
      : id = j['id'] as String,
        name = (j['name'] as String?) ?? 'room',
        label = (j['label'] as String?) ?? (j['name'] as String?) ?? 'room',
        userNamed = j['label_source'] == 'user',
        confidence = _num(j['confidence']) ?? 0,
        outer = _pts(j['outer']),
        holes = [for (final h in (j['holes'] as List? ?? const [])) _pts(h)],
        center = P2.json(j['center']),
        goal = j['goal'] == null ? null : P2.json(j['goal']),
        alternatives = {
          for (final a in _maps(j['alternatives'])) a['name'] as String: _num(a['score']) ?? 0,
        },
        areas = [for (final a in _maps(j['areas'])) (name: a['name'] as String, outer: _pts(a['outer']))];
  final String id, name; // name: the room type (kitchen, bedroom); it stays when a user renames the room
  String label; // the spoken name ("bedroom 2"); a user's name after a rename (task #344)
  bool userNamed; // the label is a user's name (label_source "user"): certain, and said as the user wrote it
  final int level;
  final double confidence;
  final List<P2> outer;
  final List<List<P2>> holes;
  final P2 center;
  final P2? goal;
  final Map<String, double> alternatives;
  final List<({String name, List<P2> outer})> areas;

  bool contains(P2 q) => pointInPolygon(outer, q) && !holes.any((h) => pointInPolygon(h, q));

  // "the kitchen"; a numbered label ("bedroom 2") takes no article (rooms_query._say). A user's name with its own
  // article or an owner stays as written ("my office", "Anna's room").
  String get spoken {
    if (userNamed && RegExp(r"^(the|my|our|your|a|an|his|her|their)\b|'s\b", caseSensitive: false).hasMatch(label)) {
      return label;
    }
    return label != name && RegExp(r'\d$').hasMatch(label) ? label : 'the $label';
  }

  // The name is a weak guess of the floor plan (shown with "?", said as "name not certain").
  bool get unsure => !userNamed && confidence < 0.4;
  // Without the number: "the living room" for any of the five living-room pieces of an open plan.
  String get spokenName => name == 'room' ? 'a room' : 'the $name';
}

class NavLevel {
  NavLevel(Map<String, dynamic> j, int k)
      : index = (j['index'] as num?)?.toInt() ?? k,
        name = (j['name'] as String?) ?? 'level ${k + 1}',
        floorHeight = _num(j['floor_height']) ?? 0,
        rooms = [for (final r in _maps(j['rooms'])) NavRoom(r, (j['index'] as num?)?.toInt() ?? k)],
        links = [
          for (final l in _maps(j['room_links']))
            if (l['type'] == 'doorway')
              (rooms: [for (final r in (l['rooms'] as List)) r as String], center: P2.json(l['center']),
               width: _num(l['width_m']) ?? 0.9)
        ],
        stairIds = {for (final s in (j['stairs'] as List? ?? const [])) s as String},
        walls = [for (final w in _maps(j['walls'])) ..._segments(_pts(w['polyline']))],
        openings = [
          for (final o in _maps(j['openings']))
            (center: P2.json(o['center']), door: o['type'] == 'door', width: _num(o['width_m']) ?? 0.8)
        ],
        // Things a walking person runs into: from the floor (or a table top) up to above the knee; not lamps or
        // shelves high on a wall.
        objects = [
          for (final o in _maps(j['objects']))
            if (_pts(o['corners']).length >= 3 && (_num(o['top_m']) ?? 1) >= 0.2 && (_num(o['bottom_m']) ?? 0) < 1.5)
              (id: o['id'] as String? ?? '', label: (o['label'] as String?) ?? 'object', corners: _pts(o['corners']))
        ],
        hazards = [
          for (final h in _maps(j['hazards']))
            if (h['type'] == 'low_obstacle' && h['center'] != null)
              (id: h['id'] as String? ?? '', label: (h['label'] as String?) ?? 'object', center: P2.json(h['center']),
               objectId: h['object_id'] as String?)
        ],
        walkable = [
          for (final w in _maps(j['walkable']))
            (outer: _pts(w['outer']), holes: [for (final h in (w['holes'] as List? ?? const [])) _pts(h)])
        ];
  final int index;
  final String name;
  final double floorHeight;
  final List<NavRoom> rooms;
  final List<({List<String> rooms, P2 center, double width})> links;
  final Set<String> stairIds;
  // The #42 floor plan's geometry, for "what is ahead" and the way around an obstacle (task #283).
  final List<(P2, P2)> walls; // wall segments
  final List<({P2 center, bool door, double width})> openings;
  final List<({String id, String label, List<P2> corners})> objects;
  final List<({String id, String label, P2 center, String? objectId})> hazards;
  final List<({List<P2> outer, List<List<P2>> holes})> walkable;

  // On the walkable floor (#42); true when the level has no walkable areas (nothing to say otherwise).
  bool walkableAt(P2 q) =>
      walkable.isEmpty || walkable.any((w) => pointInPolygon(w.outer, q) && !w.holes.any((h) => pointInPolygon(h, q)));
}

class NavStairs {
  NavStairs(Map<String, dynamic> j)
      : id = j['id'] as String,
        fromLevel = (j['from_level'] as num).toInt(),
        toLevel = (j['to_level'] as num).toInt(),
        footprint = _pts(j['footprint']),
        bottom = P2.json(j['bottom']),
        top = P2.json(j['top']),
        steps = (j['steps_estimate'] as num?)?.toInt();
  final String id;
  final int fromLevel, toLevel;
  final List<P2> footprint;
  final P2 bottom, top;
  final int? steps;
}

// Where the user is (floorplan/rooms_query.py room_at).
class RoomPlace {
  RoomPlace(this.level, this.status, this.text, {this.room, this.rooms = const []});
  final int level;
  final String status; // in, doorway, stairs, edge, outside
  final String text;
  final NavRoom? room;
  final List<NavRoom> rooms;
}

// A room that a spoken name can mean, with the point to walk to (floorplan/rooms_query.py find_rooms).
class RoomTarget {
  RoomTarget(this.room, this.goal, this.match, this.distance, this.areaName);
  final NavRoom room;
  final P2 goal;
  final String match; // label, name, area, possible
  final double? distance; // estimate (straight line, plus stairs), metres
  final String? areaName;
  String get spoken => areaName != null ? 'the $areaName area' : room.spoken;
}

class NavPlan {
  NavPlan._(this.mapId, this.up, this.levels, this.stairs);

  factory NavPlan.fromJson(Map<String, dynamic> j) {
    final frame = j['frame'] is Map ? j['frame'] as Map : const {};
    final up = [for (final v in (frame['gravity_up'] as List? ?? const [0, -1, 0])) (v as num).toDouble()];
    final levels = [for (final (k, l) in _maps(j['levels']).indexed) NavLevel(l, k)]
      ..sort((a, b) => a.index.compareTo(b.index));
    return NavPlan._((j['map_id'] as String?) ?? '', up, levels, [for (final s in _maps(j['stairs'])) NavStairs(s)]);
  }

  final String mapId;
  final List<double> up; // gravity_up, unit vector in the map frame
  final List<NavLevel> levels;
  final List<NavStairs> stairs;

  // Sign that makes a positive 2-D cross product (x then z) a left turn seen from above (route.py Planner.hand).
  double get hand => up[1] < 0 ? 1.0 : -1.0;
  double heightOf(List<double> p) => up[0] * p[0] + up[1] * p[1] + up[2] * p[2];
  NavLevel level(int k) => levels.firstWhere((l) => l.index == k, orElse: () => levels.first);
  String levelName(int k) => level(k).name;

  NavRoom? roomById(String? id) {
    for (final l in levels) {
      for (final r in l.rooms) {
        if (r.id == id) return r;
      }
    }
    return null;
  }

  // Signed turn from heading h0 to h1 in degrees, positive = left (route.py Planner.turn).
  double turn(double h0, double h1) => wrap180(h1 - h0) * hand;

  // "you are in the kitchen" (rooms_query.room_at): stairs, doorway, room (open-plan area), edge, outside.
  RoomPlace roomAt(int k, P2 q) {
    final lv = level(k);
    NavRoom? here;
    for (final r in lv.rooms) {
      if (r.contains(q)) {
        here = r;
        break;
      }
    }
    for (final s in stairs) {
      if (lv.stairIds.contains(s.id) && s.footprint.length >= 3 && pointInPolygon(s.footprint, q)) {
        final other = s.fromLevel == k ? s.toLevel : s.fromLevel;
        return RoomPlace(k, 'stairs',
            'You are at the stairs that go ${other > k ? 'up' : 'down'} to the ${levelName(other)} level.',
            room: here);
      }
    }
    ({List<String> rooms, P2 center, double width})? best;
    var bestD = double.infinity;
    for (final l in lv.links) {
      final d = q.dist(l.center);
      if (d <= l.width / 2 + 0.35 && d < bestD) {
        best = l;
        bestD = d;
      }
    }
    if (best != null) {
      var a = roomById(best.rooms[0]), b = roomById(best.rooms[1]);
      if (a != null && b != null) {
        if (here != null && here.id == b.id) (a, b) = (b, a);
        return RoomPlace(k, 'doorway', 'You are in the doorway between ${a.spoken} and ${b.spoken}.',
            room: here ?? a, rooms: [a, b]);
      }
    }
    if (here != null) {
      for (final ar in here.areas) {
        if (ar.name != here.name && pointInPolygon(ar.outer, q)) {
          return RoomPlace(k, 'in', 'You are in the ${ar.name.replaceAll(' room', '')} area of ${here.spoken}.',
              room: here, rooms: [here]);
        }
      }
      return RoomPlace(k, 'in', here.name == 'room' ? 'You are in a room.' : 'You are in ${here.spoken}.',
          room: here, rooms: [here]);
    }
    NavRoom? near;
    var nearD = double.infinity;
    for (final r in lv.rooms) {
      final d = distToPolygon(r.outer, q);
      if (d < nearD) {
        near = r;
        nearD = d;
      }
    }
    if (near != null && nearD <= 1.0) {
      return RoomPlace(k, 'edge', 'You are at the edge of ${near.spoken}.', room: near, rooms: [near]);
    }
    return RoomPlace(k, 'outside', 'You are outside the mapped rooms.');
  }

  // Walking estimate between two level points: straight lines, through stairs between levels (each flight adds
  // 6 m), as rooms_query._distance.
  double distance(int k0, P2 q0, int k1, P2 q1) {
    if (k0 == k1) return q0.dist(q1);
    final best = <String, double>{};
    final todo = <(double, int, P2)>[(0, k0, q0)];
    var out = double.infinity;
    while (todo.isNotEmpty) {
      todo.sort((a, b) => a.$1.compareTo(b.$1));
      final (d, k, q) = todo.removeAt(0);
      if (k == k1) {
        out = math.min(out, d + q.dist(q1));
        continue;
      }
      for (final s in stairs) {
        for (final (a, pa, b, pb) in [(s.fromLevel, s.bottom, s.toLevel, s.top), (s.toLevel, s.top, s.fromLevel, s.bottom)]) {
          if (a != k) continue;
          final d2 = d + q.dist(pa) + 6.0, key = '$b:${pb.x},${pb.z}';
          if (d2 < (best[key] ?? double.infinity)) {
            best[key] = d2;
            todo.add((d2, b, pb));
          }
        }
      }
    }
    return out;
  }

  // Spoken room name -> rooms, nearest first when the position is known (rooms_query.find_rooms): "bathroom",
  // "the restroom", "bedroom 2", "kitchen", "nearest toilet".
  List<RoomTarget> findRooms(String query, {int? level, P2? at, bool includePossible = true}) {
    final rooms = [for (final l in levels) ...l.rooms];
    final vocab = {
      for (final r in rooms) ...[r.name, ...r.alternatives.keys, ...r.areas.map((a) => a.name)]
    };
    final q = query.toLowerCase().trim();
    final hits = <RoomTarget>[];
    final plain = q.replaceFirst(RegExp(r'^(the|my) '), '');
    for (final r in rooms) {
      final l = r.label.toLowerCase();
      if ((r.label != r.name || r.userNamed) && (l == plain || l == q)) hits.add(RoomTarget(r, r.goal ?? r.center, 'label', null, null));
    }
    if (hits.isEmpty) {
      final names = canonicalRoomNames(q, vocab);
      for (final r in rooms) {
        final area = r.areas.where((a) => names.contains(a.name)).firstOrNull;
        if (names.contains(r.name)) {
          hits.add(RoomTarget(r, r.goal ?? r.center, 'name', null, null));
        } else if (area != null) {
          hits.add(RoomTarget(r, _centroidInside(area.outer), 'area', null, area.name));
        } else if (includePossible && r.alternatives.entries.any((e) => names.contains(e.key) && e.value >= 0.25)) {
          hits.add(RoomTarget(r, r.goal ?? r.center, 'possible', null, null));
        }
      }
    }
    final out = [
      for (final h in hits)
        RoomTarget(h.room, h.goal, h.match, at == null || level == null ? null : distance(level, at, h.room.level, h.goal),
            h.areaName)
    ];
    // The room named as said comes before a synonym ("kitchenette" is the kitchenette, not the kitchen).
    final said = plain.replaceAll(RegExp(r'\s+\d+$'), '');
    int rank(RoomTarget t) => t.match == 'possible' ? 2 : t.room.name == said || t.areaName == said ? 0 : 1;
    out.sort((a, b) {
      final r = rank(a).compareTo(rank(b));
      if (r != 0) return r;
      if (a.distance != null && b.distance != null) return a.distance!.compareTo(b.distance!);
      return b.room.confidence.compareTo(a.room.confidence);
    });
    return out;
  }

  // Every room as a destination for the list on screen: rooms with a name, nearest first.
  List<RoomTarget> destinations({int? level, P2? at}) {
    final out = [
      for (final l in levels)
        for (final r in l.rooms)
          if (r.name != 'room' || r.userNamed)
            RoomTarget(r, r.goal ?? r.center, 'label', at == null || level == null ? null : distance(level, at, r.level, r.goal ?? r.center), null)
    ];
    out.sort((a, b) => (a.distance ?? a.room.level.toDouble()).compareTo(b.distance ?? b.room.level.toDouble()));
    return out;
  }

  static P2 _centroidInside(List<P2> poly) {
    var c = const P2(0, 0);
    for (final p in poly) {
      c = c + p * (1 / poly.length);
    }
    if (pointInPolygon(poly, c)) return c;
    P2? best;
    for (var i = 0; i < poly.length; i++) {
      final m = (poly[i] + poly[(i + 1) % poly.length]) * 0.49 + c * 0.02;
      if (pointInPolygon(poly, m) && (best == null || m.dist(c) < best.dist(c))) best = m;
    }
    return best ?? poly.first;
  }
}

// Words a user may say for a room -> the plan's room names (floorplan/common.py ROOM_SYNONYMS).
const roomSynonyms = {
  'bathroom': ['bath', 'toilet', 'restroom', 'washroom', 'loo', 'wc', 'lavatory', 'powder room', 'shower room', 'shower',
      'bathrooms', 'toilets', 'restrooms'],
  'restroom': ['bathroom', 'toilet', 'toilets', 'restrooms', 'washroom', 'loo', 'wc', 'lavatory', 'mens room',
      'ladies room'],
  'living room': ['family room', 'lounge', 'sitting room', 'den', 'tv room', 'living area'],
  'bedroom': ['bed room', 'bed', 'master bedroom', 'main bedroom', 'guest room', 'bedrooms', 'sleeping room'],
  'kitchen': ['kitchenette', 'cooking area'],
  'kitchenette': ['kitchen', 'break room', 'pantry'],
  'office': ['study', 'home office', 'workroom'],
  'foyer': ['entrance', 'entry', 'entrance hall', 'front door', 'front hall', 'hall'],
  'lobby': ['entrance', 'reception', 'foyer', 'front desk'],
  'hallway': ['corridor', 'hall', 'passage'],
  'stair hall': ['stairs', 'staircase', 'stairway', 'landing'],
  'laundry room': ['laundry', 'utility'],
  'gym': ['exercise room', 'fitness room', 'workout room'],
  'meeting room': ['conference room', 'breakout room', 'board room'],
  'closet': ['storage', 'pantry', 'wardrobe'],
  'dining room': ['dining area', 'dining'],
};

// Plan names that a spoken room name can mean: itself, its synonyms, a singular form (rooms_query.canonical).
Set<String> canonicalRoomNames(String name, Set<String> vocab) {
  var s = name.toLowerCase().replaceAll(RegExp(r'[^a-z ]'), '').trim();
  s = s.replaceFirst(RegExp(r'^(take me to |go to |guide me to |where is |find )'), '');
  s = s.replaceFirst(RegExp(r'^(the|a|an|my|nearest|closest) '), '');
  s = s.replaceFirst(RegExp(r'^(nearest|closest) '), '');
  s = s.replaceAll(RegExp(r'\s+\d+$'), '').trim();
  final out = <String>{};
  for (final c in {s, s.endsWith('s') ? s.substring(0, s.length - 1) : s, s.endsWith('es') ? s.substring(0, s.length - 2) : s}) {
    if (vocab.contains(c)) out.add(c);
    roomSynonyms.forEach((plan, words) {
      if (words.contains(c) && vocab.contains(plan)) out.add(plan);
    });
  }
  return out;
}

// ------------------------------------------------------------------------------------------------ route

enum PieceKind { walk, stairs }

class RoutePiece {
  RoutePiece(this.kind, this.levels, this.s0, this.s1, {this.stairs, this.up = true, this.toLevel = 0, this.steps});
  final PieceKind kind;
  final Set<int> levels; // a stairs piece belongs to both of its levels
  final double s0, s1;
  final String? stairs;
  final bool up;
  final int toLevel;
  final int? steps;
}

class RoutePoint {
  RoutePoint(this.p, this.s, this.piece);
  final P2 p;
  final double s; // distance along the route, metres
  final int piece;
}

class TurnPoint {
  TurnPoint(this.s, this.word, this.deg, this.after, this.edgeSide, this.level, {double? aim}) : aim = aim ?? s + 2.0;
  final double s;
  final double aim; // the clock direction points to the route at this distance (past a group of close turns)
  final String word; // turn word of route.py: slight left, left, sharp left, turn around, ...
  final double deg; // signed, left positive
  final double after; // metres to walk after the turn (to the next turn or the end)
  final String? edgeSide; // style "edges": the room edge to follow
  final int level;
}

class RouteEvent {
  RouteEvent(this.s, this.kind, this.id, {this.text = '', this.short = '', this.label, this.side, this.warnM = 3,
      this.priority = 2});
  final double s;
  final String kind; // door, room, hazard, stairs, stairs_now, stairs_end
  final String id;
  final String text; // what to say, with {d} for the distance
  final String short; // the same, without the distance, to add to a turn instruction
  final int priority;
  final String? label, side;
  final double warnM; // say it this far ahead
}

class Projection {
  Projection(this.s, this.lateral, this.point, this.segment);
  final double s, lateral;
  final P2 point;
  final int segment;
}

class NavRoute {
  static const lowObstacleNearM = 0.7;

  NavRoute._(this.json, this.style, this.points, this.pieces, this.turns, this.events, this.goalLevel, this.goal,
      this.goalRoom, {this.requestedRoom, this.requestedGoal, this.goalMoved = false});

  // A placeframe.route/1 document (floorplan/route.py) on [plan].
  factory NavRoute.fromJson(Map<String, dynamic> j, NavPlan plan) {
    final points = <RoutePoint>[];
    final pieces = <RoutePiece>[];
    var s = 0.0;
    for (final leg in _maps(j['legs'])) {
      final poly = _pts(leg['polyline']);
      if (poly.isEmpty) continue;
      final k = pieces.length, s0 = s;
      for (var i = 0; i < poly.length; i++) {
        if (i > 0) s += poly[i].dist(poly[i - 1]);
        points.add(RoutePoint(poly[i], s, k));
      }
      if (leg['type'] == 'stairs') {
        final from = (leg['from_level'] as num).toInt(), to = (leg['to_level'] as num).toInt();
        pieces.add(RoutePiece(PieceKind.stairs, {from, to}, s0, s,
            stairs: leg['stairs_id'] as String?, up: leg['direction'] == 'up', toLevel: to,
            steps: (leg['steps_estimate'] as num?)?.toInt()));
      } else {
        pieces.add(RoutePiece(PieceKind.walk, {(leg['level'] as num).toInt()}, s0, s));
      }
    }
    final goal = j['goal'] as Map<String, dynamic>? ?? const {};
    final goalRoom = plan.roomById(goal['room_id'] as String?);
    // route.py moves a goal that is not on the walkable area to the nearest reachable point (task #88): then the
    // route ends in another room, or more than 1 m from the requested point, and the cues must say so.
    final requestedRoom = plan.roomById(goal['requested_room_id'] as String?);
    final moved = goal['moved_to_connected_part'] == true ||
        (requestedRoom != null && goalRoom != null && requestedRoom.id != goalRoom.id);
    final out = NavRoute._(j, (j['style'] as String?) ?? 'direct', points, pieces, [], [], (goal['level'] as num?)?.toInt() ?? 0,
        goal['p'] == null ? (points.isEmpty ? const P2(0, 0) : points.last.p) : P2.json(goal['p']), goalRoom,
        requestedRoom: requestedRoom, requestedGoal: goal['requested'] == null ? null : P2.json(goal['requested']),
        goalMoved: moved);
    out._steps(plan);
    return out;
  }

  final Map<String, dynamic> json;
  final String style;
  final List<RoutePoint> points;
  final List<RoutePiece> pieces;
  final List<TurnPoint> turns;
  final List<RouteEvent> events;
  final int goalLevel;
  final P2 goal;
  final NavRoom? goalRoom;
  // The room and point that were asked for, when route.py moved the goal (goalMoved).
  final NavRoom? requestedRoom;
  final P2? requestedGoal;
  final bool goalMoved;

  double get length => points.isEmpty ? 0 : points.last.s;
  // Walking length (stairs along their slope), as route.py gives it; the 2-D length without it.
  double get totalM => _num(json['length_m']) ?? length;
  Iterable<RoutePiece> get stairsPieces => pieces.where((p) => p.kind == PieceKind.stairs);

  // The walk steps of route.py -> turn points and events at their distance along this polyline.
  void _steps(NavPlan plan) {
    final routeStairs = {for (final p in stairsPieces) p.stairs};
    final seen = <String>{};
    var sPrev = 0.0;
    var pieceIdx = 0;
    final steps = _maps(json['steps']).toList();
    for (var i = 0; i < steps.length; i++) {
      final st = steps[i];
      if (st['type'] == 'stairs') {
        while (pieceIdx < pieces.length && pieces[pieceIdx].kind != PieceKind.stairs) {
          pieceIdx++;
        }
        if (pieceIdx >= pieces.length) continue;
        final pc = pieces[pieceIdx++];
        sPrev = pc.s1;
        final n = pc.steps, way = pc.up ? 'up' : 'down', lvl = plan.levelName(pc.toLevel);
        final count = n == null ? '' : ' $n steps.';
        events.add(RouteEvent(pc.s0, 'stairs', pc.stairs ?? 'stairs',
            text: 'Stairs $way in {d}.$count', warnM: 4.5));
        events.add(RouteEvent(pc.s0, 'stairs_now', pc.stairs ?? 'stairs',
            text: 'Stairs $way now${n == null ? '' : ', $n steps'}. Hold the handrail.',
            warnM: 1.0));
        events.add(RouteEvent(pc.s1, 'stairs_end', pc.stairs ?? 'stairs',
            text: '${pc.up ? 'Top' : 'Bottom'} of the stairs, $lvl level.', warnM: 0.3));
        continue;
      }
      if (st['type'] != 'walk') continue;
      final level = (st['level'] as num).toInt();
      final from = P2.json(st['from']);
      final s0 = _sOf(level, from, sPrev);
      sPrev = s0;
      final word = st['turn'] as String?;
      final after = (st['distance_m'] as num?)?.toDouble() ?? 0;
      if (word != null && word != 'straight' && !(i > 0 && steps[i - 1]['type'] == 'stairs' && word.startsWith('slight'))) {
        turns.add(TurnPoint(s0, word, _num(st['turn_deg']) ?? 0, after, st['edge_side'] as String?, level));
      }
      for (final lm in _maps(st['landmarks'])) {
        final id = lm['id'] as String;
        if (!seen.add(id)) continue;
        final s = s0 + (_num(lm['at_m']) ?? 0);
        if (lm['type'] == 'enter_room') {
          final r = plan.roomById(id);
          final say = r?.spokenName ?? 'the ${lm['name']}';
          events.add(RouteEvent(s, 'room', id, label: say, text: 'You are in $say.', warnM: 0.2));
        } else {
          events.add(RouteEvent(s, 'door', id, text: '${lm['type'] == 'door' ? 'Door' : 'Doorway'} in {d}.', warnM: 2.0));
        }
      }
      for (final h in _maps(st['hazards'])) {
        final id = h['id'] as String, type = h['type'] as String? ?? '';
        if (type.startsWith('stairs') && routeStairs.contains(h['stairs_id'])) continue;
        // The route keeps 0.25 m from obstacles: name a low obstacle only when its centre is close to the route.
        if (type == 'low_obstacle' && (_num(h['distance_m']) ?? 0) > lowObstacleNearM) continue;
        // Stairs going up beside the route are no fall risk (a cane finds the first step): only when close.
        if (type == 'stairs_up' && (_num(h['distance_m']) ?? 0) > 0.5) continue;
        if (!seen.add(id)) continue;
        final side = h['side'] as String?;
        final where = side == null || side == 'ahead' ? 'ahead' : 'on your $side';
        final label = (h['label'] as String?) ?? 'object';
        final short = switch (type) {
          'low_obstacle' => '${_cap(label)} $where',
          'floor_step' => 'Caution, a step in the floor $where',
          'narrow_passage' => 'Narrow passage',
          'stairs_down' => 'Caution, stairs going down $where',
          'stairs_up' => 'Stairs going up $where',
          _ => 'Caution, $type $where',
        };
        events.add(RouteEvent(s0 + (_num(h['at_m']) ?? 0), 'hazard', id,
            text: '$short in {d}.', short: '$short.',
            label: type == 'narrow_passage' ? 'narrow' : label, side: side,
            warnM: type == 'stairs_down' ? 4.0 : 3.0, priority: type == 'narrow_passage' ? 1 : 2));
      }
    }
    events.sort((a, b) => a.s.compareTo(b.s));
    // Two doors or openings less than 1.5 m apart (a door in an opening): one cue. Two narrow-passage hazards less
    // than 3 m apart: one cue.
    for (var i = events.length - 1; i > 0; i--) {
      final e = events[i];
      final gap = e.kind == 'door' ? 1.5 : e.kind == 'hazard' && e.label == 'narrow' ? 3.0 : -1.0;
      if (events.sublist(0, i).any((o) => o.kind == e.kind && o.label == e.label && e.s - o.s < gap)) events.removeAt(i);
    }
    // A door and the room behind it: one cue ("Doorway in 2 metres, into the kitchen."), and no room cue.
    for (var i = 0; i < events.length; i++) {
      final e = events[i];
      if (e.kind != 'door') continue;
      final room = events.where((r) => r.kind == 'room' && r.s - e.s < 2.0 && r.s - e.s > -1.0).firstOrNull;
      if (room != null) {
        events[i] = RouteEvent(e.s, 'door', e.id, text: '${e.text.substring(0, e.text.length - 1)}, into ${room.label}.',
            warnM: e.warnM);
        events.remove(room);
      }
    }
    turns.sort((a, b) => a.s.compareTo(b.s));
    _groupTurns(plan);
  }

  // Turns less than 2 m apart (a jog through a door, a corner cut in two) are one instruction: the turn word of the
  // net change of direction, and a clock direction that points past the group. A group with no net turn
  // ("bear right, after 1 metre bear left") becomes "bear to 1 o'clock" (word "jog"), or nothing when it moves
  // the route sideways by less than 0.3 m.
  void _groupTurns(NavPlan plan) {
    final out = <TurnPoint>[];
    var i = 0;
    while (i < turns.length) {
      var j = i;
      while (j + 1 < turns.length && turns[j + 1].s - turns[j].s < 2.0) {
        j++;
      }
      final a = turns[i], b = turns[j];
      if (i == j) {
        out.add(a);
        i++;
        continue;
      }
      final before = headingAt(math.max(0, a.s - 0.3)), after = headingAt(b.s + 0.05);
      final net = plan.turn(before, after);
      final next = j + 1 < turns.length ? turns[j + 1].s : length;
      final aim = math.min(length, b.s + 1.5);
      var word = _word(net);
      if (word == 'straight') {
        final side = (pointAt(aim) - pointAt(a.s));
        final dir = P2(math.cos(before * math.pi / 180), math.sin(before * math.pi / 180));
        final lateral = (side.x * dir.z - side.z * dir.x).abs();
        if (lateral < 0.3) {
          i = j + 1;
          continue;
        }
        word = 'jog';
      }
      out.add(TurnPoint(a.s, word, net, next - a.s, b.edgeSide ?? a.edgeSide, a.level, aim: aim));
      i = j + 1;
    }
    turns
      ..clear()
      ..addAll(out);
  }

  static String _word(double t) {
    final a = t.abs(), side = t > 0 ? 'left' : 'right';
    if (a < 20) return 'straight';
    if (a < 45) return 'slight $side';
    if (a < 135) return side;
    if (a < 165) return 'sharp $side';
    return 'turn around';
  }

  // Distance along the route of a step's start: the first close projection on that level after sPrev.
  double _sOf(int level, P2 q, double sPrev) {
    Projection? best;
    for (var i = 0; i + 1 < points.length; i++) {
      final a = points[i], b = points[i + 1];
      if (a.piece != b.piece || !pieces[a.piece].levels.contains(level) || b.s < sPrev - 1e-6) continue;
      final pr = _projectSeg(i, q);
      if (pr.s < sPrev - 1e-6) continue;
      if (best == null || pr.lateral < best.lateral - 1e-6) best = pr;
      if (best.lateral < 0.35 && pr.s > best.s + 2) break;
    }
    return best?.s ?? sPrev;
  }

  Projection _projectSeg(int i, P2 q) {
    final a = points[i], b = points[i + 1];
    final d = b.p - a.p, l2 = d.dot(d);
    final t = l2 == 0 ? 0.0 : ((q - a.p).dot(d) / l2).clamp(0.0, 1.0);
    final p = a.p + d * t;
    return Projection(a.s + (b.s - a.s) * t, q.dist(p), p, i);
  }

  // Nearest route point to q on the user's level with s in [lo, hi].
  Projection? project(int level, P2 q,
      {double lo = double.negativeInfinity, double hi = double.infinity, bool walkOnly = false}) {
    Projection? best;
    for (var i = 0; i + 1 < points.length; i++) {
      final a = points[i], b = points[i + 1];
      if (a.piece != b.piece || !pieces[a.piece].levels.contains(level) || b.s < lo || a.s > hi) continue;
      if (walkOnly && pieces[a.piece].kind == PieceKind.stairs) continue;
      var pr = _projectSeg(i, q);
      if (pr.s < lo || pr.s > hi) {
        final s = pr.s.clamp(math.max(lo, a.s), math.min(hi, b.s)).toDouble();
        final p = pointAt(s);
        pr = Projection(s, q.dist(p), p, i);
      }
      if (best == null || pr.lateral < best.lateral) best = pr;
    }
    return best;
  }

  P2 pointAt(double s) {
    if (points.isEmpty) return const P2(0, 0);
    for (var i = 0; i + 1 < points.length; i++) {
      final a = points[i], b = points[i + 1];
      if (s <= b.s || i + 2 == points.length) {
        final L = b.s - a.s;
        final t = L <= 0 ? 0.0 : ((s - a.s) / L).clamp(0.0, 1.0);
        return a.p + (b.p - a.p) * t;
      }
    }
    return points.last.p;
  }

  // Direction of the route at s (of the segment that starts at or before s; at a vertex: the next segment).
  double headingAt(double s) {
    for (var i = 0; i + 1 < points.length; i++) {
      final a = points[i], b = points[i + 1];
      if (b.s > s + 1e-6 && b.s > a.s + 1e-6) return headingOf(a.p, b.p);
    }
    return points.length >= 2 ? headingOf(points[points.length - 2].p, points.last.p) : 0;
  }

  RoutePiece pieceAt(double s) =>
      pieces.firstWhere((p) => s >= p.s0 - 1e-6 && s <= p.s1 + 1e-6, orElse: () => pieces.last);
}

// ------------------------------------------------------------------------------------------------ cues

enum CueKind { route, turn, warning, door, room, arrive, offRoute, position, info }

enum Haptic { none, tick, turn, warning, arrive, alert }

// State tags of cues (user feedback 11-29, #283): a cue about a state that is no longer true is cancelled, queued or
// being said, by the cue of the new state.
const locBad = 'loc:bad', locGood = 'loc:good';

class Cue {
  Cue(this.t, this.kind, this.text,
      {this.haptic = Haptic.none, this.priority = 1, this.key = '', this.routeS, this.tag, this.cancels = const {},
      this.keep = false});
  // True: the speech queue never drops this cue because it waited too long. For a text that the user must hear to
  // know what to do (the Import screen's steps). Such a cue leaves the queue only when a newer cue cancels its tag.
  final bool keep;
  // The state this cue is about (locBad: position lost, uncertain, searching; locGood: found), and the tags it makes
  // untrue: those cues are dropped from the queue, and cut when being said, so this cue is said at once.
  final String? tag;
  final Set<String> cancels;
  final double t;
  final double? routeS; // where along the route the turn or event is (for the replay's timing check)
  final CueKind kind;
  final String text;
  final Haptic haptic;
  // 2 or more: interrupts a lower cue being said (stairs now 4; turns, answers 3; hazards, arrival 2); 1: queued; 0:
  // may be dropped when late. A hazard (kind warning) comes before every cue that is not a hazard, whatever its
  // priority. Import texts (keys 'import' and 'import:*') are priority 1 and below every other cue of priority 1
  // (SpeechQueue).
  final int priority;
  final String key;
  @override
  String toString() => '${t.toStringAsFixed(1)} [${kind.name}] $text';
}

class GuidanceConfig {
  const GuidanceConfig({
    this.turnWarnM = 3.0,
    this.turnNowM = 1.2,
    this.leadSeconds = 2.5,
    this.arriveM = 1.0,
    this.offRouteM = 1.5,
    this.offRouteSeconds = 2.0,
    this.rerouteCooldownSeconds = 8.0,
    this.uncertainM = 1.5,
    this.certainM = 1.0,
    this.minProbability = 0.8,
    // More than twice the tracking-mode query interval (30 s, lib/localization.dart): with 25 s every good
    // localization turned "uncertain" 25 s later (user issue 20261129-205650-ed9bf0). The error estimate still
    // grows with the time and the distance since the fix.
    this.maxFixAgeSeconds = 70,
    this.uncertainSeconds = 2.0,
    this.certainSeconds = 1.5,
    this.correctionDeg = 40,
    // Faster (user, device test directions-stuck-turn 11-29: "very slow at giving me the corrective guidance").
    this.correctionSeconds = 1.5,
    this.correctionCooldownSeconds = 5,
    this.reassureSilenceSeconds = 12,
    this.reassureGapSeconds = 20,
    this.stuckSeconds = 5, // user, device test directions-stuck-turn 11-29 (was 8)
    this.stuckProgressM = 0.5,
    this.stuckCooldownSeconds = 12,
  });
  final double turnWarnM; // "In 3 metres, turn left": at least this far ahead ...
  final double turnNowM; // "Turn left now": this far before the turn point
  final double leadSeconds; // ... and at least this many seconds ahead at the walking speed (warnings too)
  final double arriveM;
  final double offRouteM; // off the route when farther than this (or 0.7 m + the position error) ...
  final double offRouteSeconds; // ... for this long
  final double rerouteCooldownSeconds;
  final double uncertainM, certainM; // position error estimate: uncertain above, certain again below
  final double minProbability; // the tracker's probability needed for a certain position
  final double maxFixAgeSeconds;
  final double uncertainSeconds, certainSeconds; // the state must hold this long before it is announced
  final double correctionDeg, correctionSeconds, correctionCooldownSeconds; // "bear to 1 o'clock"
  // "On route, 8 metres to the turn.": after this many seconds without a cue while the user walks the right way, and
  // not again within reassureGapSeconds (task #283).
  final double reassureSilenceSeconds, reassureGapSeconds;
  // Stuck at a turn: less than stuckProgressM of progress along the route in stuckSeconds, near a turn; help again
  // after stuckCooldownSeconds at most (task #283).
  final double stuckSeconds, stuckProgressM, stuckCooldownSeconds;
}

// Compass names of plan headings, for a map placed on the globe (the localization map's pose: ECEF from map, as
// gps_placement.py of placeframe-insta360 writes it).
class Compass {
  Compass(this.ecefFromMap, this.up);

  // From a localization map (GET /localization-maps): null when the map is not placed.
  static Compass? fromMap(Map<String, dynamic>? m, List<double> up) {
    if (m == null) return null;
    double d(String k) => (m[k] as num?)?.toDouble() ?? 0;
    final t = [d('position_x'), d('position_y'), d('position_z')];
    if (t.every((v) => v == 0)) return null;
    final q = [d('rotation_x'), d('rotation_y'), d('rotation_z'), m['rotation_w'] == null ? 1.0 : d('rotation_w')];
    final n = math.sqrt(q.fold(0.0, (a, v) => a + v * v));
    if (n < 1e-9) return null;
    return Compass(Pose([for (final v in q) v / n], t), up);
  }

  final Pose ecefFromMap;
  final List<double> up;
  static const names = ['north', 'north-east', 'east', 'south-east', 'south', 'south-west', 'west', 'north-west'];

  // Degrees clockwise from north of a plan heading (degrees from +x towards +z on the floor).
  double bearing(double planHeadingDeg) {
    final h = unitOf(planHeadingDeg);
    // The direction on the floor plane: no component along gravity_up.
    final d = [h.x, up[1].abs() < 1e-6 ? 0.0 : -(up[0] * h.x + up[2] * h.z) / up[1], h.z];
    final e = (Pose(ecefFromMap.q, const [0, 0, 0]) * Pose(Pose.identity.q, d)).t;
    final p = ecefFromMap.t;
    final lon = math.atan2(p[1], p[0]), lat = math.atan2(p[2], math.sqrt(p[0] * p[0] + p[1] * p[1]));
    final east = [-math.sin(lon), math.cos(lon), 0.0];
    final north = [-math.sin(lat) * math.cos(lon), -math.sin(lat) * math.sin(lon), math.cos(lat)];
    double dot(List<double> a, List<double> b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
    return (math.atan2(dot(e, east), dot(e, north)) * 180 / math.pi + 360) % 360;
  }

  String name(double planHeadingDeg) => names[(bearing(planHeadingDeg) / 45).round() % 8];
}

// How sure the session is of the position: from the tracker (probability, sigma) and the odometry since the last
// agreed fix (ARCore drifts about 1-3 % of the distance walked).
// One "localized" rule for the status line and the spoken directions (task #319, lib/localization.dart): the
// tracker is sure of the alignment (probability >= 0.8), and the position is not odometry only. Odometry only: no
// map fix yet, or the last map fix is more than 3 m of walking ago, or at least 10 s old while the last frame sent
// did not agree with the map.
class LocalizationRule {
  static const odometryOnlySeconds = 10.0, odometryOnlyMetres = 3.0, minProbability = 0.8;

  static bool odometryOnly({required double? fixAge, required double walkedSinceFix, required bool lastFrameMissed}) =>
      fixAge == null || walkedSinceFix > odometryOnlyMetres || fixAge >= odometryOnlySeconds && lastFrameMissed;

  static bool localized({required bool aligned, required double probability, required double? fixAge,
          required double walkedSinceFix, required bool lastFrameMissed}) =>
      aligned &&
      probability >= minProbability &&
      !odometryOnly(fixAge: fixAge, walkedSinceFix: walkedSinceFix, lastFrameMissed: lastFrameMissed);
}

// Task #343: when the status turns "Odometry only", the next frame goes to the localizer at once instead of waiting
// for the tracking rate (a query every 30 s). One extra query per transition into odometry only; two extra queries
// are at least minGapSeconds apart (a status that flips back and forth sends no storm of queries). Any frame sent
// while one is due serves as it. Times on the AR clock (seconds).
class OdometryOnlyRequery {
  static const minGapSeconds = 5.0;

  bool _odometryOnly = false, _due = false;
  double _lastExtraAt = -1e9;
  int transitions = 0, extraQueries = 0;

  // Called with each pose; true on a transition into odometry only.
  bool observe(bool odometryOnly) {
    final turned = odometryOnly && !_odometryOnly;
    _odometryOnly = odometryOnly;
    if (turned) {
      _due = true;
      transitions++;
    }
    if (!odometryOnly) _due = false;
    return turned;
  }

  // Whether a frame at [now] must be sent although the tracking rate would skip it.
  bool due(double now) => _due && now - _lastExtraAt >= minGapSeconds;

  // A frame was sent at [now]; [extra]: it was sent only because of due().
  void sent(double now, {required bool extra}) {
    if (!_due) return;
    _due = false;
    if (extra) {
      _lastExtraAt = now;
      extraQueries++;
    }
  }

  void reset() {
    _odometryOnly = _due = false;
    _lastExtraAt = -1e9;
  }
}

class LocState {
  const LocState(
      {required this.known, required this.tracking, this.errorM = 0, this.probability = 0, this.fixAge, this.localized});
  // The host's LocalizationRule decision (the status line's): when set, the engine is certain exactly when it is true
  // (and AR tracking is normal). Null (the replay, older hosts): the engine's own error estimate and fix age.
  final bool? localized;
  final bool known; // an alignment exists: the map position can be computed
  final bool tracking; // AR tracking normal
  final double errorM; // estimate, metres
  final double probability;
  final double? fixAge; // seconds since the last agreed fix
}

class RerouteRequest {
  RerouteRequest(this.t, this.level, this.at, this.p3, this.reason);
  final double t;
  final int level;
  final P2 at;
  final List<double> p3;
  final String reason;
}

// Clock-face direction of a heading, relative to the user's facing (12 = ahead, 3 = right, 9 = left).
int clockHour(double turnLeftDeg) {
  final cw = -turnLeftDeg; // clockwise seen from above
  var h = ((cw / 30).round()) % 12;
  if (h <= 0) h += 12;
  return h;
}

String metres(double d) {
  final m = d < 1.5 ? 1 : d < 20 ? d.round() : (d / 5).round() * 5;
  return m == 1 ? '1 metre' : '$m metres';
}

String _turnPhrase(String word) => switch (word) {
      'slight left' => 'bear left',
      'slight right' => 'bear right',
      'sharp left' => 'turn sharp left',
      'sharp right' => 'turn sharp right',
      'turn around' => 'turn around',
      'straight' => 'go straight on',
      'jog' => 'bear',
      _ => 'turn $word',
    };

String _cap(String s) => s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

enum GuidanceState { idle, guiding, rerouting, arrived }

// Progress along the route and the cues. Call update() for every pose (5-10 Hz); speak the returned cues.
class GuidanceEngine {
  GuidanceEngine(this.plan, {this.config = const GuidanceConfig()});

  final NavPlan plan;
  final GuidanceConfig config;
  NavRoute? route;
  GuidanceState state = GuidanceState.idle;
  String goalName = '';

  double s = 0, sMax = 0, lateral = 0;
  final Set<String> _fired = {};
  final List<(double, P2)> _track = [];
  double? _offSince, _routeSetAt, _lastCorrection, _wrongSince, _driftSince;
  String _startReason = 'start';
  bool _startPending = false;
  RerouteRequest? _reroute;
  int reroutes = 0;
  // Localization state as announced: certain or not, with the time the other state started to hold.
  bool _certain = false, _everCertain = false;
  double? _flipSince;
  int? _level;
  P2? _pos;
  List<double>? _p3;
  double? _facing; // plan heading the user faces (camera forward, or walking direction), degrees
  LocState _loc = const LocState(known: false, tracking: true);
  Cue? lastInstruction;
  Compass? compass; // set by the host when the map is placed on the globe ("facing north-east")
  double? _lastCueAt, _lastReassureAt, _lastHelpAt;
  (double, double)? _progressMark; // (time, sMax) of the last progress along the route
  final Map<double, int> _helps = {}; // turn distance -> times the stuck help was said
  bool _announced = false; // the host said "Starting directions to ..." already
  double? _needFixAfter; // relocalize(): certain again only with a fix newer than this
  bool paused = false; // the phone is put down (task #288): nothing about the position is said
  bool waitingForMap = false; // the server loads the map (503 map_loading): the "tracking lost" warning waits
  P2? _atSaidAt; // where "You are at X" was said last
  bool quiet = false; // re-localizing after a pick-up: "Position found." is not said (the host clears it on a request)

  bool get certain => _certain;

  // The phone was picked up again (task #288): the position counts as lost until a new fix agrees, and then
  // "Position found." is said.
  void relocalize(double t, {bool quiet = false}) {
    this.quiet = quiet;
    _certain = false;
    _needFixAfter = t;
    _flipSince = null;
  }

  // Something else was said (the host's own texts): the reassurance counts the silence from here.
  void heard(double t) => _lastCueAt = t;
  P2? get position => _pos;
  int? get level => _level;

  // A new route (start, or after re-routing). The first instruction follows at the next pose.
  void setRoute(NavRoute r, double t, {String reason = 'start', String? goal, bool announced = false}) {
    route = r;
    _announced = announced;
    _lostWarned = false;
    _atSaidAt = null;
    _progressMark = null;
    _helps.clear();
    _lastReassureAt = null;
    _lastCueAt = t;
    if (goal != null) goalName = goal;
    if (goalName.isEmpty) goalName = (r.requestedRoom ?? r.goalRoom)?.spokenName ?? 'your destination';
    state = GuidanceState.guiding;
    s = sMax = 0;
    _fired.clear();
    _offSince = _wrongSince = _driftSince = null;
    _routeSetAt = t;
    _startReason = reason;
    _startPending = true;
    _reroute = null;
    if (reason != 'start') reroutes++;
  }

  void stop() {
    route = null;
    state = GuidanceState.idle;
    _lostWarned = false; // the activity ended: no "Tracking is back." later
  }

  // The host asks for a new route when this returns a request (once per request).
  RerouteRequest? takeReroute() {
    final r = _reroute;
    _reroute = null;
    return r;
  }

  List<Cue> rerouteFailed(double t, String why) {
    state = GuidanceState.guiding;
    _routeSetAt = t;
    return [Cue(t, CueKind.offRoute, 'No route from here. Go back the way you came, then ask again.', haptic: Haptic.alert, priority: 2)];
  }

  // One pose. p3: the phone in the map frame (null while not localized); forward3: the camera's forward direction
  // in the map frame; level: from the session's level choice.
  List<Cue> update(double t, {List<double>? p3, List<double>? forward3, int? level, required LocState loc}) {
    final out = _update(t, p3: p3, forward3: forward3, level: level, loc: loc);
    if (out.isNotEmpty) _lastCueAt = t;
    return out;
  }

  List<Cue> _update(double t, {List<double>? p3, List<double>? forward3, int? level, required LocState loc}) {
    _loc = loc;
    final out = <Cue>[];
    _updateLoc(t, loc, out);
    if (p3 == null || level == null) return out;
    final q = P2(p3[0], p3[2]);
    _pos = q;
    _p3 = p3;
    _level = level;
    _track.add((t, q));
    while (_track.isNotEmpty && t - _track.first.$1 > 3.0) {
      _track.removeAt(0);
    }
    _facing = _facingOf(forward3) ?? _walkHeading();
    final r = route;
    if (r != null && state == GuidanceState.arrived && (level != r.goalLevel || q.dist(r.goal) > 4.0)) {
      // Arrived, then walked away: the directions are over (no more "You are at X").
      route = null;
      state = GuidanceState.idle;
      _atSaidAt = null;
      return out;
    }
    if (r == null || state == GuidanceState.arrived || state == GuidanceState.rerouting) return out;
    // Odometry only (#319: the last map fix is more than 3 m of walking ago, or old with a missed frame): the position
    // still comes from the alignment and the AR odometry, which drifts only 1-3 %. The directions go on (turns,
    // arrival: emulator test walked_lakehouse 11-29 never arrived), only the start waits for a real fix.
    // (Only with the host's rule: without it, "uncertain" means the error estimate is too large.)
    final odometry = !_certain && _loc.localized != null && _loc.known && _loc.tracking &&
        _loc.probability >= config.minProbability && _needFixAfter == null && _everCertain;
    if (!_certain && !odometry) {
      if (_startPending) return out; // the route starts with a certain position
      // Progress (no re-routing) and the safety cues continue; turns wait for a certain position.
      _progress(t, r, level, q, out, reroute: false);
      _hazardsAhead(t, r, out);
      return out;
    }
    _progress(t, r, level, q, out);
    if (state != GuidanceState.guiding) return out;
    if (_startPending && !_certain) return out;
    if (_startPending) {
      _startPending = false;
      out.add(_say(t, CueKind.route, _startText(r), haptic: Haptic.turn, priority: 3, key: 'start', instruction: true));
      for (final tp in r.turns.where((x) => x.s <= s + 2.0)) {
        _fired.addAll(['turn:${tp.s}:now', 'turn:${tp.s}:pre']);
      }
    }
    _arrival(t, r, level, q, out);
    if (state == GuidanceState.arrived) return out;
    _eventsAhead(t, r, out);
    _turns(t, r, out);
    _corrections(t, r, out);
    _stuck(t, r, out);
    _wallAhead(t, r, out);
    _reassure(t, r, out);
    return out;
  }

  // "Where am I?": the room, then the way on.
  List<Cue> whereAmI(double t) {
    final q = _pos, k = _level;
    if (q == null || k == null || !_loc.known) {
      return [Cue(t, CueKind.position, 'Position unknown. Hold the phone up, with the camera to the front.', priority: 2)];
    }
    _lastCueAt = t;
    final place = plan.roomAt(k, q).text;
    final parts = <String>[if (!_certain) 'Position uncertain.', place, facingText(k, q)];
    if (plan.levels.length > 1) parts.add('${_cap(plan.levelName(k))} level.');
    final r = route;
    if (r != null && state == GuidanceState.guiding) parts.add(nextInstruction());
    // "You are at X" only when the user is really there (within 1.5 m of the goal, in the goal's room), and not again
    // until the user has moved (user, device tests where-am-i and tracking-put-down 11-29: after arriving at the
    // treadmill, every Where am I? said "You are at the treadmill" far away from it).
    final r2 = route;
    if (state == GuidanceState.arrived && r2 != null && k == r2.goalLevel && q.dist(r2.goal) <= 1.5) {
      final here = plan.roomAt(k, q).room, goalRoom = r2.goalRoom ?? plan.roomAt(k, r2.goal).room;
      final sameRoom = here == null || goalRoom == null || here.id == goalRoom.id;
      final moved = _atSaidAt == null || _atSaidAt!.dist(q) >= 1.0;
      if (sameRoom && moved) {
        parts.add('You are at ${_goalPhrase(route)}.');
        _atSaidAt = q;
      }
    }
    // Last, as it matters least (user, device test localize-menus 11-29): "North."
    final f = _facing, comp = f == null ? null : compass?.name(f);
    if (comp != null) parts.add('${_cap(comp)}.');
    return [Cue(t, CueKind.position, parts.join(' '), priority: 2, key: 'where')];
  }

  // "Repeat": the next instruction, with distances from here.
  List<Cue> repeat(double t) {
    _lastCueAt = t;
    return [Cue(t, CueKind.info, nextInstruction(), priority: 2, key: 'repeat')];
  }

  String nextInstruction() {
    final r = route;
    if (r == null) return 'No route. Choose a destination.';
    if (state == GuidanceState.arrived) return 'You have arrived at ${_goalPhrase(route)}.';
    if (!_certain) return 'Position uncertain. Stop, and point the phone forward.';
    final st = r.stairsPieces.where((p) => p.s0 >= s - 0.5).firstOrNull;
    final tp = r.turns.where((x) => x.s > s + 0.3 && x.word != 'jog').firstOrNull;
    final rest = r.length - s;
    final dir = _dirToward(r, math.min(r.length, s + 2.0));
    if (st != null && (tp == null || st.s0 <= tp.s)) {
      return 'Walk ${metres(st.s0 - s)}${dir == null ? '' : ', $dir'}, to the stairs ${st.up ? 'up' : 'down'}.';
    }
    if (tp != null) return 'Walk ${metres(tp.s - s)}${dir == null ? '' : ', $dir'}. Then ${_turnPhrase(tp.word)}.';
    return 'Walk ${metres(rest)}${dir == null ? '' : ', $dir'}, to ${_goalPhrase(route)}.';
  }

  // ---------------------------------------------------------------- internals

  // One rule for tracking speech (user issue 20261129-221521-456f7d): not guiding, nothing is said about losing or
  // finding the position (an action that waits for it says it, NavigationController.whenLocalized); while guiding,
  // only a loss longer than lostWarnSeconds is said, and then "Tracking is back." once when it comes back.
  static const lostWarnSeconds = 30.0;
  static const lostText = 'Tracking lost for a while. Hold the phone up and turn slowly.';
  double? _lostSince;
  bool _lostWarned = false;

  void _updateLoc(double t, LocState loc, List<Cue> out) {
    final c = config;
    final fresh = _needFixAfter == null || loc.fixAge != null && t - loc.fixAge! > _needFixAfter!;
    final good = fresh &&
        loc.known &&
        loc.tracking &&
        (loc.localized ??
            loc.probability >= c.minProbability &&
                loc.errorM <= (_certain ? c.uncertainM : c.certainM) &&
                (loc.fixAge ?? double.infinity) <= c.maxFixAgeSeconds);
    final guiding = route != null && state != GuidanceState.arrived && state != GuidanceState.idle;
    if (!good) {
      // The server loads the map: waiting, not lost. The 30 s start when the load is over.
      _lostSince = waitingForMap ? null : (_lostSince ?? t);
      if (_lostSince != null && guiding && !paused && !_lostWarned && t - _lostSince! >= lostWarnSeconds) {
        _lostWarned = true;
        out.add(bad(t, lostText, key: 'lost'));
      }
    } else {
      _lostSince = null;
    }
    if (good == _certain) {
      _flipSince = null;
      return;
    }
    if (good && !_everCertain) {
      _certain = _everCertain = true; // the first good state counts at once, quietly
      _needFixAfter = null;
      return;
    }
    _flipSince ??= t;
    if (t - _flipSince! < (good ? c.certainSeconds : c.uncertainSeconds)) return;
    _certain = good;
    _flipSince = null;
    if (!good) {
      _offSince = null;
      return;
    }
    _needFixAfter = null;
    quiet = false;
    // "Tracking is back." only in the same activity as the warning (user, #288 work item): still guiding.
    final stillGuiding = route != null && state != GuidanceState.arrived && state != GuidanceState.idle;
    if (_lostWarned && !stillGuiding) _lostWarned = false;
    if (_lostWarned) {
      _lostWarned = false;
      out.add(Cue(t, CueKind.position, 'Tracking is back.',
          haptic: Haptic.tick, priority: 1, key: 'certain', tag: locGood, cancels: const {locBad}));
    }
    if (route != null && state == GuidanceState.guiding && !_startPending) {
      _offSince = null;
      _routeSetAt = t; // a new fix can move the position: give the off-route check time
    }
  }

  // A cue about a lost or uncertain position: it cancels a "Position found." that is no longer true.
  static Cue bad(double t, String text, {String key = '', int priority = 3, Haptic haptic = Haptic.alert}) =>
      Cue(t, CueKind.position, text, haptic: haptic, priority: priority, key: key, tag: locBad, cancels: const {locGood});

  double? _facingOf(List<double>? f) {
    if (f == null) return null;
    final up = plan.up;
    final along = f[0] * up[0] + f[1] * up[1] + f[2] * up[2];
    final h = [f[0] - along * up[0], f[1] - along * up[1], f[2] - along * up[2]];
    if (math.sqrt(h[0] * h[0] + h[1] * h[1] + h[2] * h[2]) < 0.35) return null; // camera points up or down
    return math.atan2(h[2], h[0]) * 180 / math.pi;
  }

  double get speed {
    if (_track.length < 2) return 0;
    final a = _track.first, b = _track.last;
    final dt = b.$1 - a.$1;
    return dt < 0.5 ? 0 : a.$2.dist(b.$2) / dt;
  }

  double? _walkHeading() {
    if (_track.length < 2 || speed < 0.35) return null;
    final a = _track.first.$2, b = _track.last.$2;
    return headingOf(a, b);
  }

  double get _lead => math.max(0, speed) * config.leadSeconds;

  // "to 2 o'clock" toward the route point at s2, relative to where the user faces; null when the facing is unknown.
  String? _dirToward(NavRoute r, double s2) {
    final f = _facing, q = _pos;
    if (f == null || q == null) return null;
    final p = r.pointAt(s2);
    if (p.dist(q) < 0.3) return null;
    final h = clockHour(plan.turn(f, headingOf(q, p)));
    return h == 12 ? 'straight ahead' : 'to $h o\'clock';
  }

  // The clock direction from the user to [target] on the user's level ("to 3 o'clock", "straight ahead"); null
  // while the position or the facing is not known, or the user is at the target.
  String? clockTo(P2 target) {
    final q = _pos;
    if (q == null || q.dist(target) < 0.5) return null;
    return _clockFor(headingOf(q, target));
  }

  String? _clockFor(double heading) {
    final f = _facing;
    if (f == null) return null;
    final h = clockHour(plan.turn(f, heading));
    return h == 12 ? 'straight ahead' : 'to $h o\'clock';
  }

  // The end of the route in a sentence: the destination, or, when route.py moved the goal, the nearest point to it
  // ("the nearest point to kitchen 1, in the living room").
  String _goalPhrase(NavRoute? r, {bool where = false}) {
    final name = goalName.isEmpty ? 'your destination' : goalName;
    if (r == null || !r.goalMoved) return name;
    final room = r.goalRoom?.spokenName;
    return 'the nearest point to $name${where && room != null && room != name ? ', in $room' : ''}';
  }

  String _startText(NavRoute r) {
    final total = metres(r.totalM);
    final viaStairs = r.stairsPieces.isEmpty
        ? ''
        : r.stairsPieces.length == 1
            ? ', stairs ${r.stairsPieces.first.up ? 'up' : 'down'}'
            : ', ${r.stairsPieces.length} stairs';
    final head = _startReason != 'start'
        ? 'New route, $total$viaStairs.'
        : r.goalMoved
            ? 'There is no walkable way to $goalName on the plan. To ${_goalPhrase(r, where: true)}, $total$viaStairs.'
            : _announced
                ? '${_cap(total)} to go$viaStairs.'
                : 'To $goalName, $total$viaStairs.';
    // A turn within 2 m of the start is part of the first direction: point to the route 3 m ahead.
    final close = r.turns.where((x) => x.s <= s + 2.0).lastOrNull;
    final first = r.turns.where((x) => x.s > s + 2.0).firstOrNull;
    final firstStairs = r.stairsPieces.firstOrNull;
    final legEnd = [r.length, if (first != null) first.s, if (firstStairs != null) firstStairs.s0].reduce(math.min);
    final dir = close == null ? _clockFor(r.headingAt(s)) : _dirToward(r, math.min(r.length, close.s + 1.5));
    final toStairs = firstStairs != null && firstStairs.s0 <= legEnd + 1e-6;
    final walk = 'walk ${metres(legEnd - s)}';
    final stairs = toStairs ? _stairsAhead(firstStairs, legEnd - s) : null;
    var edge = _edgeHint(r, s);
    final haz = r.events.where((e) => e.kind == 'hazard' && e.priority >= 2 && e.s <= s + math.min(legEnd - s, 4.0)).firstOrNull;
    if (haz != null && _fired.add('ev:${haz.kind}:${haz.id}:${haz.s.toStringAsFixed(1)}')) edge += ' ${haz.short}';
    if (stairs != null) {
      if (dir == null) return '$head $stairs$edge';
      return '$head ${dir == 'straight ahead' ? 'Straight ahead' : 'Turn $dir'}. $stairs$edge';
    }
    if (dir == null) return '$head ${_cap(walk)}.$edge';
    if (dir == 'straight ahead') return '$head Straight ahead, $walk.$edge';
    return '$head Turn $dir, $walk.$edge';
  }

  String _edgeHint(NavRoute r, double at) {
    if (r.style != 'edges') return '';
    final tp = r.turns.lastWhere((x) => x.s <= at + 0.5, orElse: () => TurnPoint(0, '', 0, 0, null, 0));
    final side = tp.edgeSide ?? _firstEdgeSide(r);
    return side == null ? '' : ' Follow the wall on your $side.';
  }

  String? _firstEdgeSide(NavRoute r) {
    final steps = _maps(r.json['steps']).where((x) => x['type'] == 'walk');
    return steps.isEmpty ? null : steps.first['edge_side'] as String?;
  }

  void _progress(double t, NavRoute r, int level, P2 q, List<Cue> out, {bool reroute = true}) {
    final c = config;
    var pr = r.project(level, q, lo: s - 3, hi: s + math.max(6, speed * 3 + 4));
    final thr = math.max(c.offRouteM, 0.7 + _loc.errorM);
    if (pr == null || pr.lateral > thr) {
      // A shortcut, or a new fix that moved the position: anywhere on the route on this level, if close.
      // Not onto stairs (their footprint lies over the floor of the other level) and not backwards.
      final g = r.project(level, q, lo: s - 3, walkOnly: true);
      if (g != null && g.lateral <= math.min(1.0, thr)) pr = g;
    }
    if (pr != null) lateral = pr.lateral;
    final settled = _routeSetAt == null || t - _routeSetAt! > 3.0;
    if (pr == null || pr.lateral > thr) {
      if (!reroute) return;
      _offSince ??= t;
      if (settled && t - _offSince! >= c.offRouteSeconds && state == GuidanceState.guiding) {
        final since = _lastRerouteAt;
        if (since == null || t - since >= c.rerouteCooldownSeconds) {
          _lastRerouteAt = t;
          state = GuidanceState.rerouting;
          _reroute = RerouteRequest(t, level, q, _p3!, pr == null ? 'level' : 'off route');
          out.add(Cue(t, CueKind.offRoute, 'You are off the route. Stop. Finding a new route.',
              haptic: Haptic.alert, priority: 3, key: 'off'));
        }
      }
      return;
    }
    _offSince = null;
    s = pr.s;
    sMax = math.max(sMax, s);
  }

  double? _lastRerouteAt, _facingAwaySince, _offWideSince;

  void _arrival(double t, NavRoute r, int level, P2 q, List<Cue> out) {
    final rest = r.length - s;
    final near = level == r.goalLevel && q.dist(r.goal) <= config.arriveM;
    // A room is reached at its doorway: inside the goal room and less than 3 m from the goal point on the route.
    final gr = r.goalRoom;
    // Not for a moved goal (task #88): its room is only where the route ends, not the destination.
    final inRoom = gr != null && !r.goalMoved && level == gr.level && rest < 3.0 && gr.contains(q);
    if (rest <= config.arriveM || near || inRoom) {
      state = GuidanceState.arrived;
      final dir = !inRoom && q.dist(r.goal) > 1.0 ? _clockFor(headingOf(q, r.goal)) : null;
      final req = r.goalMoved ? r.requestedGoal : null;
      final reqDir = req != null && q.dist(req) > 0.5 ? _clockFor(headingOf(q, req)) : null;
      final text = r.goalMoved
          ? 'You have arrived at ${_goalPhrase(r, where: true)}.'
              '${reqDir == null ? '' : ' ${_cap(goalName)} is ${reqDir == 'straight ahead' ? 'straight ahead' : 'at ${reqDir.substring(3)}'}, ${metres(q.dist(req!))}, with no walkable way on the plan.'}'
          : 'You have arrived at $goalName.${dir == null ? '' : ' It is ${dir == 'straight ahead' ? 'straight ahead' : 'at ${dir.substring(3)}'}, ${metres(q.dist(r.goal))}.'}';
      out.add(_say(t, CueKind.arrive, text,
          haptic: Haptic.arrive, priority: 2, key: 'arrive', instruction: true, at: r.length));
      return;
    }
    final warn = math.max(4.0, _lead + 1.5);
    final lastTurn = r.turns.isEmpty ? 0.0 : r.turns.last.s;
    if (rest <= warn && rest > config.arriveM + 1.0 && r.length - lastTurn >= 8 && !_fired.contains('arrive:pre') &&
        !r.turns.any((x) => x.s > s && x.s < r.length - 0.5)) {
      _fired.add('arrive:pre');
      out.add(_say(t, CueKind.arrive, 'In ${metres(rest)}, you arrive at ${_goalPhrase(r)}.', key: 'arrive:pre', at: r.length));
    }
  }

  void _hazardsAhead(double t, NavRoute r, List<Cue> out) {
    for (final e in r.events) {
      if (e.kind != 'hazard' && !e.kind.startsWith('stairs')) continue;
      _event(t, r, e, out);
    }
  }

  void _eventsAhead(double t, NavRoute r, List<Cue> out) {
    final onStairs = _onStairs(r);
    for (final e in r.events) {
      if (onStairs && !e.kind.startsWith('stairs')) continue;
      _event(t, r, e, out);
    }
  }

  // Between "stairs now" and the end of the stairs nothing else is said.
  bool _onStairs(NavRoute r) => r.stairsPieces.any((p) => s > p.s0 - 0.5 && s < p.s1 - 0.6);

  void _event(double t, NavRoute r, RouteEvent e, List<Cue> out) {
    final key = 'ev:${e.kind}:${e.id}:${e.s.toStringAsFixed(1)}';
    if (_fired.contains(key)) return;
    final ahead = e.s - s;
    if (e.kind == 'stairs_end') {
      final pc = r.pieceAt(e.s - 0.01);
      if (ahead <= 0.6 && (_level == pc.toLevel || ahead < -0.5)) {
        _fired.add(key);
        // The next turn, if close, in the same breath.
        final i = r.turns.indexWhere((x) => x.s >= e.s - 0.2 && x.s - e.s < 2.5);
        final more = i < 0 ? '' : ' ${_turnText(r, i)}';
        out.add(_say(t, CueKind.room, '${e.text}$more', haptic: Haptic.tick, priority: 3, key: key, instruction: i >= 0, at: e.s));
      }
      return;
    }
    if (e.kind == 'room') {
      if (ahead <= e.warnM && ahead > -2) {
        _fired.add(key);
        out.add(_say(t, CueKind.room, e.text, haptic: Haptic.tick, priority: 0, key: key, at: e.s));
      }
      return;
    }
    final warn = e.kind == 'stairs_now' ? math.max(1.5, speed * 2.0) : math.max(e.warnM, speed * 4.0);
    if (ahead <= warn && ahead > (e.kind == 'stairs_now' ? -1.5 : 0.3)) {
      _fired.add(key);
      if (e.kind == 'stairs' && ahead <= 1.2) return; // too late for the early warning: "stairs now" follows
      final text = e.text.replaceAll('{d}', metres(math.max(ahead, 1)));
      final haz = e.kind == 'hazard' || e.kind == 'stairs' || e.kind == 'stairs_now';
      out.add(_say(t, haz ? CueKind.warning : CueKind.door, text,
          haptic: haz && e.priority >= 2 ? Haptic.warning : Haptic.tick,
          priority: e.kind == 'stairs_now' ? 4 : haz ? e.priority : 1, key: key, at: e.s));
    }
  }

  void _turns(double t, NavRoute r, List<Cue> out) {
    final c = config;
    if (_onStairs(r)) return;
    for (var i = 0; i < r.turns.length; i++) {
      final tp = r.turns[i];
      final ahead = tp.s - s;
      if (ahead < -2 || ahead > 30) continue;
      final kNow = 'turn:${tp.s}:now', kPre = 'turn:${tp.s}:pre';
      final now = math.max(c.turnNowM, speed * 1.3);
      if (ahead <= now && !_fired.contains(kNow)) {
        out.add(_say(t, CueKind.turn, _turnText(r, i), haptic: Haptic.turn, priority: 3, key: kNow, instruction: true, at: tp.s));
        continue;
      }
      final warn = math.max(c.turnWarnM, _lead + now + 0.5);
      // No early warning when the last instruction was less than 5 m before: it said how far to walk.
      final gap = tp.s - (i > 0 ? r.turns[i - 1].s : 0.0);
      if (ahead <= warn && ahead > now + 0.5 && gap >= 5 && !_fired.contains(kPre)) {
        _fired.add(kPre);
        if (tp.word != 'jog') {
          out.add(_say(t, CueKind.turn, 'In ${metres(ahead)}, ${_turnPhrase(tp.word)}.', key: kPre, instruction: true, at: tp.s));
        }
      }
    }
  }

  // "Turn left, to 9 o'clock. Then 5 metres." for turn i, with what follows: a close second turn, stairs, a hazard.
  String _turnText(NavRoute r, int i) {
    final c = config;
    final tp = r.turns[i];
    _fired.addAll(['turn:${tp.s}:now', 'turn:${tp.s}:pre']);
    // A plain turn: the clock direction of the way after the corner (relative to the facing now); a group of close
    // turns: toward the route past the group.
    final dir = tp.aim > tp.s + 2.05 || tp.word == 'jog' ? _dirToward(r, tp.aim) : _clockFor(r.headingAt(tp.s + 0.05));
    // The clock direction alone when the facing is known ("Turn to 2 o'clock."), else the turn word.
    var text = dir == 'straight ahead'
        ? 'Go straight on.'
        : dir != null
            ? (tp.word == 'jog' || tp.word.startsWith('slight') ? 'Bear $dir.' : 'Turn $dir.')
            : tp.word == 'jog'
                ? 'Go straight on.'
                : '${_cap(_turnPhrase(tp.word))} now.';
    final next = i + 1 < r.turns.length ? r.turns[i + 1] : null;
    final st = r.stairsPieces.where((p) => p.s0 >= tp.s - 0.2).firstOrNull;
    final legEnd = [r.length, if (next != null) next.s, if (st != null) st.s0].reduce(math.min);
    final walk = legEnd - tp.s;
    if (next != null && next.word != 'jog' && next.s <= legEnd + 1e-6 && walk < c.turnWarnM) {
      text += ' After ${metres(walk)}, ${_turnPhrase(next.word)}.';
      _fired.add('turn:${next.s}:pre');
    } else if (st != null && st.s0 <= legEnd + 1e-6 && walk < 4.5) {
      text += ' ${_stairsAhead(st, walk)}';
    } else {
      text += ' ${_cap(metres(walk))}${next == null && st == null ? ' to ${_goalPhrase(r)}' : ''}.';
    }
    text += _edgeHint(r, tp.s);
    // A hazard soon after the turn: in the same breath (it would wait behind this cue).
    for (final e in r.events) {
      if (e.kind != 'hazard' || e.s < tp.s - 0.5 || e.s > tp.s + math.min(walk, 4.0)) continue;
      final key = 'ev:${e.kind}:${e.id}:${e.s.toStringAsFixed(1)}';
      if (_fired.add(key) && !text.contains(e.short)) text += ' ${e.short}';
    }
    return text;
  }

  // The stairs after a turn or at the start: "3 metres to the stairs up." (the early stairs warning is then not
  // said; "stairs up now" still is, at the first step).
  String _stairsAhead(RoutePiece st, double walk) {
    final way = st.up ? 'up' : 'down';
    _fired.add('ev:stairs:${st.stairs ?? 'stairs'}:${st.s0.toStringAsFixed(1)}');
    if (walk >= 2.0) return '${_cap(metres(walk))} to the stairs $way${st.steps == null ? '' : ', ${st.steps} steps'}.';
    return 'Stairs $way in ${metres(walk)}${st.steps == null ? '' : ', ${st.steps} steps'}.';
  }

  // Walking away from the route direction: "bear to 1 o'clock"; walking backwards: "wrong way, turn around".
  void _corrections(double t, NavRoute r, List<Cue> out) {
    final c = config;
    final w = _walkHeading();
    if (w == null) {
      _driftSince = _wrongSince = null;
      // Standing and facing away from the route for 4 s (after a turn, or at the start): where the route is.
      final f = _facing;
      // Facing more than 60 degrees away from the way on for 1.5 s (was 100 degrees for 4 s).
      final way = r.pointAt(math.min(r.length, s + 2.0));
      final q0 = _pos!;
      if (f != null && q0.dist(way) > 0.4 && plan.turn(f, headingOf(q0, way)).abs() > 60 && _routeSetAt != null &&
          t - _routeSetAt! > 4 && (lastInstruction == null || t - lastInstruction!.t > 3)) {
        _facingAwaySince ??= t;
        if (t - _facingAwaySince! >= c.correctionSeconds && _cool(t)) {
          _lastCorrection = t;
          _facingAwaySince = null;
          final dir = _dirToward(r, math.min(r.length, s + 2.0));
          if (dir != null) out.add(_say(t, CueKind.turn, 'The route is at ${dir.replaceFirst('to ', '')}.', haptic: Haptic.tick, priority: 2, key: 'facing'));
        }
      } else {
        _facingAwaySince = null;
      }
      return;
    }
    _facingAwaySince = null;
    // More than 1 m off the route for 1.5 s (walking): where the route is, at once (before the re-route at 1.5 m).
    if (lateral > 1.0 && !r.turns.any((x) => (x.s - s).abs() < 1.0)) {
      _offWideSince ??= t;
      if (t - _offWideSince! >= c.correctionSeconds && _cool(t)) {
        _lastCorrection = t;
        _offWideSince = null;
        final dir = _dirToward(r, math.min(r.length, s + 1.5));
        if (dir != null && dir != 'straight ahead') {
          out.add(_say(t, CueKind.turn, 'Off the route. Bear $dir.', haptic: Haptic.tick, priority: 2, key: 'bear'));
          return;
        }
      }
    } else {
      _offWideSince = null;
    }
    final routeH = r.headingAt(s);
    final back = plan.turn(routeH, w).abs() > 135 && sMax - s > 1.5;
    if (back) {
      _wrongSince ??= t;
      if (t - _wrongSince! >= c.correctionSeconds && _cool(t)) {
        _lastCorrection = t;
        final dir = _dirToward(r, math.min(r.length, sMax + 1.0));
        out.add(_say(t, CueKind.offRoute, 'Wrong way. Turn around${dir == null ? '' : ', $dir'}.',
            haptic: Haptic.alert, priority: 3, key: 'wrong'));
      }
      return;
    }
    _wrongSince = null;
    final nearTurn = r.turns.any((x) => (x.s - s).abs() < 2.0) || r.stairsPieces.any((p) => s > p.s0 - 1.5 && s < p.s1 + 1.0);
    final target = r.pointAt(math.min(r.length, s + 2.0));
    final q = _pos!;
    final off = plan.turn(w, headingOf(q, target)).abs();
    if (!nearTurn && lateral > 0.6 && off > c.correctionDeg) {
      _driftSince ??= t;
      if (t - _driftSince! >= c.correctionSeconds && _cool(t)) {
        _lastCorrection = t;
        _driftSince = null;
        final dir = _dirToward(r, math.min(r.length, s + 2.0));
        if (dir != null && dir != 'straight ahead') {
          out.add(_say(t, CueKind.turn, 'Bear $dir.', haptic: Haptic.tick, priority: 1, key: 'bear'));
        }
      }
    } else {
      _driftSince = null;
    }
  }

  // ---------------------------------------------------------------- reassurance, stuck help, what is ahead (#283)

  String _evKey(RouteEvent e) => 'ev:${e.kind}:${e.id}:${e.s.toStringAsFixed(1)}';

  // Silent for a while and walking the right way: "On route, 8 metres to the turn." Not when an instruction is due
  // soon, and not more often than every reassureGapSeconds.
  void _reassure(double t, NavRoute r, List<Cue> out) {
    final c = config;
    if (out.isNotEmpty || state != GuidanceState.guiding || _onStairs(r)) return;
    if (t - (_lastCueAt ?? _routeSetAt ?? t) < c.reassureSilenceSeconds) return;
    if (_lastReassureAt != null && t - _lastReassureAt! < c.reassureGapSeconds) return;
    final w = _walkHeading();
    if (w == null || lateral > 0.8 || _offSince != null || plan.turn(r.headingAt(s), w).abs() > 35) return;
    final now = math.max(c.turnNowM, speed * 1.3);
    final due = math.max(c.turnWarnM, _lead + now + 0.5) + 2.0;
    final tp = r.turns.where((x) => x.s > s && x.word != 'jog').firstOrNull;
    final st = r.stairsPieces.where((p) => p.s0 > s).firstOrNull;
    final ev = r.events.where((e) => e.s > s && e.kind != 'room' && !_fired.contains(_evKey(e))).firstOrNull;
    final next = [r.length, if (tp != null) tp.s, if (st != null) st.s0, if (ev != null) ev.s].reduce(math.min);
    if (next - s < due || r.length - s < math.max(4.0, _lead + 1.5) + 2.0) return;
    _lastReassureAt = t;
    final (at, what) = [
      (r.length, _goalPhrase(r)),
      if (tp != null) (tp.s, 'the turn'),
      if (st != null) (st.s0, 'the stairs'),
    ].reduce((a, b) => a.$1 <= b.$1 ? a : b);
    final d = at - s;
    out.add(_say(t, CueKind.info, d > 30 ? 'On route. Keep going.' : 'On route, ${metres(d)} to $what.',
        haptic: Haptic.tick, priority: 0, key: 'reassure'));
  }

  // Near a turn without progress for stuckSeconds (standing, or turning back and forth): the way around an
  // obstacle when one blocks the way ahead, else the turn again, with its clock direction.
  void _stuck(double t, NavRoute r, List<Cue> out) {
    final c = config;
    if (out.isNotEmpty || state != GuidanceState.guiding || _onStairs(r) || _pos == null || _level == null) return;
    final m = _progressMark;
    if (m == null || sMax > m.$2 + c.stuckProgressM) {
      _progressMark = (t, sMax);
      return;
    }
    if (t - m.$1 < c.stuckSeconds || _routeSetAt != null && t - _routeSetAt! < c.stuckSeconds) return;
    if (_lastHelpAt != null && t - _lastHelpAt! < c.stuckCooldownSeconds) return;
    final i = r.turns.indexWhere((x) => x.word != 'jog' && x.s - s <= 3.0 && x.s - s >= -1.5);
    if (i < 0) return;
    final tp = r.turns[i];
    final n = _helps[tp.s] ?? 0;
    if (n >= 3) return;
    _helps[tp.s] = n + 1;
    _lastHelpAt = _lastCorrection = t;
    _progressMark = (t, sMax);
    out.add(_say(t, CueKind.turn, helpText(r, i), haptic: Haptic.turn, priority: 3, key: 'stuck', instruction: true));
  }

  // Facing a known wall, object or the edge of the walkable floor within wallAheadM and 30 degrees, while the
  // route goes elsewhere: help at once, anywhere on the route (user, device test directions-stuck-turn 11-29):
  // "Wall ahead. Turn to 3 o'clock, then walk 4 metres." Not more often than every wallAheadGapSeconds.
  static const wallAheadM = 1.5, wallAheadGapSeconds = 6.0;
  double? _lastWallAt;

  void _wallAhead(double t, NavRoute r, List<Cue> out) {
    if (out.isNotEmpty || state != GuidanceState.guiding || _onStairs(r) || _pos == null || _level == null) return;
    if (_lastWallAt != null && t - _lastWallAt! < wallAheadGapSeconds) return;
    if (_routeSetAt != null && t - _routeSetAt! < 3) return; // the start instruction says where to turn
    final li = lastInstruction;
    if (li != null && t - li.t < 4) return; // an instruction was just said: give the user time to follow it
    final f = _facing;
    if (f == null) return;
    final q = _pos!, lv = plan.level(_level!);
    final ahead = math.min(r.length, s + 2.0);
    final way = r.pointAt(ahead);
    if (q.dist(way) < 0.4 || plan.turn(f, headingOf(q, way)).abs() <= 35) return; // facing the way on (a door)
    String? what;
    for (final d in const [0.0, -30.0, 30.0]) {
      what = _blocker(lv, q, q + unitOf(f + d) * wallAheadM, r);
      if (what != null) break;
    }
    if (what == null) return;
    final dir = _dirToward(r, ahead);
    if (dir == null || dir == 'straight ahead') return;
    final tp = r.turns.where((x) => x.s > s + 1.5 && x.word != 'jog').firstOrNull;
    final walk = (tp?.s ?? r.length) - s;
    final name = switch (what) { 'wall' => 'Wall', 'edge' => 'Obstacle', _ => _cap(what) };
    _lastWallAt = _lastHelpAt = _lastCorrection = t;
    out.add(_say(t, CueKind.turn, '$name ahead. Turn $dir, then walk ${metres(walk)}.',
        haptic: Haptic.turn, priority: 3, key: 'wall', instruction: true));
  }

  // The help for turn i from where the user is now (public for the tests).
  String helpText(NavRoute r, int i) {
    final tp = r.turns[i];
    final q = _pos!, k = _level!;
    final f = _facing ?? _walkHeading() ?? headingOf(q, r.pointAt(tp.aim));
    final lv = plan.level(k);
    final blocked = _blocker(lv, q, q + unitOf(f) * 1.0, r);
    if (blocked != null) {
      final way = _wayAround(lv, q, f, r, tp);
      return way == null ? 'Obstacle ahead. Step back 1 metre. ${_turnAgain(r, tp)}' : 'Obstacle ahead. $way';
    }
    return _turnAgain(r, tp);
  }

  // The turn said more clearly: where it is, the turn word and the clock direction of the way on.
  String _turnAgain(NavRoute r, TurnPoint tp) {
    final ahead = tp.s - s;
    final word = _turnPhrase(tp.word);
    if (ahead > 1.0) {
      final d = _dirToward(r, tp.s);
      return 'Not yet. Walk ${metres(ahead)}${d == null ? '' : ', $d'}. Then $word.';
    }
    final dir = _dirToward(r, tp.aim);
    final clock = dir == null ? '' : dir == 'straight ahead' ? ', straight ahead' : ', $dir';
    return 'The turn is here. ${_cap(word)}$clock. Then walk ${metres(tp.after)}.';
  }

  // Objects that the route goes through are not real obstacles (#42 object boxes can overlap the walked floor).
  NavRoute? _skipFor;
  Set<String> _skip = const {};
  Set<String> _routeObjects(NavRoute r) {
    if (identical(_skipFor, r)) return _skip;
    final out = <String>{};
    for (var x = 0.0; x <= r.length; x += 0.25) {
      final p = r.pointAt(x);
      for (final k in r.pieceAt(x).levels) {
        for (final o in plan.level(k).objects) {
          if (pointInPolygon(o.corners, p)) out.add(o.id);
        }
      }
    }
    _skipFor = r;
    return _skip = out;
  }

  // What stops a walk from a to b on the level: 'wall', an object label, 'edge' (off the walkable floor), or null.
  String? _blocker(NavLevel lv, P2 a, P2 b, NavRoute r) {
    final len = a.dist(b);
    if (len < 1e-6) return null;
    final u = (b - a) * (1 / len);
    final a2 = a + u * math.min(0.2, len / 2); // the user may stand close to a wall or in a box (position error)
    for (final w in lv.walls) {
      if (segmentDist(a2, b, w.$1, w.$2) < 0.12) return 'wall';
    }
    final skip = _routeObjects(r);
    for (final o in lv.objects) {
      if (skip.contains(o.id) || pointInPolygon(o.corners, a)) continue;
      if (pointInPolygon(o.corners, b) || _segments([...o.corners, o.corners.first]).any((e) => segmentDist(a2, b, e.$1, e.$2) < 0.1)) {
        return o.label;
      }
    }
    for (final h in lv.hazards) {
      if (h.objectId != null && skip.contains(h.objectId)) continue;
      if (h.center.dist(a) > 0.3 && distToSegment(h.center, a2, b) < 0.3) return h.label;
    }
    if (lv.walkable.isNotEmpty && lv.walkableAt(a)) {
      for (var x = 0.25; x < len + 0.01; x += 0.25) {
        if (!lv.walkableAt(a + u * math.min(x, len))) return 'edge';
      }
    }
    return null;
  }

  // A clear way back to the route past the obstacle: one leg ("Go to 10 o'clock, 2 metres.") or a step to the side,
  // then a leg ("Step left, then forward 2 metres."). Directions are relative to the facing f, which a side step
  // keeps. Null when no clear way is found.
  String? _wayAround(NavLevel lv, P2 q, double f, NavRoute r, TurnPoint tp) {
    final targets = <(double, P2)>[
      for (var x = math.max(s, tp.s - 3); x <= math.min(r.length, tp.s + 4); x += 0.25)
        if (r.pieceAt(x).kind == PieceKind.walk && r.pieceAt(x).levels.contains(lv.index)) (x, r.pointAt(x))
    ];
    String then(double x) => x < tp.s - 0.3 ? ' Then ${_turnPhrase(tp.word)}.' : '';
    String clock(P2 from, P2 to) {
      final h = clockHour(plan.turn(f, headingOf(from, to)));
      return h == 12 ? 'forward' : 'to $h o\'clock';
    }
    (double, String)? best;
    void offer(double cost, String text) {
      if (best == null || cost < best!.$1) best = (cost, text);
    }
    for (final (x, p) in targets) {
      final d = q.dist(p);
      if (d < 0.6 || d > 4 || _blocker(lv, q, p, r) != null) continue;
      final c = clock(q, p);
      offer(d - 0.5 * (x - s), c == 'forward' ? 'Go forward ${metres(d)}.${then(x)}' : 'Go $c, ${metres(d)}.${then(x)}');
    }
    for (final side in const [90.0, -90.0, 45.0, -45.0]) {
      for (final step in const [0.5, 0.8, 1.2]) {
        final m = q + unitOf(f + side * plan.hand) * step;
        if (!lv.walkableAt(m) || _blocker(lv, q, m, r) != null) continue;
        final first = side.abs() == 90
            ? 'Step ${side > 0 ? 'left' : 'right'}${step >= 1 ? ' 1 metre' : ''}'
            : 'Step ${clock(q, m)}';
        for (final (x, p) in targets) {
          final d = m.dist(p);
          if (d < 0.5 || d > 4 || _blocker(lv, m, p, r) != null) continue;
          final c = clock(m, p);
          offer(step + d + 0.3 - 0.5 * (x - s),
              '$first, then ${c == 'forward' ? 'forward ${metres(d)}' : 'go $c, ${metres(d)}'}.${then(x)}');
        }
      }
    }
    return best?.$2;
  }

  // "Facing the doorway to the kitchen, 3 metres ahead." for "Where am I?": the doorway, room or object within 30
  // degrees of the facing (a ray cast in the #42 plan against the #61 room bounds, doors and walls); else the wall
  // ahead; else the nearest opening or wall. (The compass direction is added at the end of "Where am I?".)
  String facingText(int k, P2 q) {
    final f = _facing;
    if (f == null) return 'To hear what is ahead, point the phone forward.';
    final lv = plan.level(k);
    final here = plan.roomAt(k, q).room;
    final dir = unitOf(f);
    const lead = 'Facing '; // the compass direction comes at the very end of "Where am I?" (user 11-29)
    double? wallAhead;
    for (final w in lv.walls) {
      final h = rayHit(q, dir, w.$1, w.$2);
      if (h != null && (wallAhead == null || h < wallAhead)) wallAhead = h;
    }
    bool wallBefore(P2 c) {
      final d = q.dist(c);
      if (d < 0.4) return false;
      final end = q + (c - q) * ((d - 0.3) / d);
      return lv.walls.any((w) => segmentsCross(q, end, w.$1, w.$2));
    }
    double rel(P2 c) => plan.turn(f, headingOf(q, c)).abs();
    final doors = <(P2, String)>[
      for (final l in lv.links) (l.center, _doorName(l.rooms, here)),
      for (final o in lv.openings)
        if (!lv.links.any((l) => l.center.dist(o.center) < 0.8)) (o.center, o.door ? 'a door' : 'an opening'),
    ];
    (double, double, String)? best; // (score, distance, text)
    void offer(double score, double d, String text) {
      if (best == null || score < best!.$1) best = (score, d, text);
    }
    for (final (c, name) in doors) {
      final d = q.dist(c);
      if (d < 0.5 || d > 8 || rel(c) > 30 || wallBefore(c)) continue;
      offer(d * 0.9, d, name);
    }
    for (var x = 0.3; x <= math.min(8.0, wallAhead ?? 8.0); x += 0.2) {
      final p = q + dir * x;
      final room = lv.rooms.where((r) => r.contains(p)).firstOrNull;
      if (room == null || room.id == here?.id) continue;
      if (room.name != 'room' && room.name != here?.name) offer(x, x, room.spoken);
      break;
    }
    for (final o in lv.objects) {
      final d = distToPolygon(o.corners, q);
      if (d > 3 || pointInPolygon(o.corners, q)) continue;
      var c = const P2(0, 0);
      for (final p in o.corners) {
        c = c + p * (1 / o.corners.length);
      }
      if (rel(c) > 30 || wallBefore(c)) continue;
      offer(d + 0.3, d, 'the ${o.label}');
    }
    final b = best;
    if (b != null && (wallAhead == null || b.$2 <= wallAhead + 0.3)) return '$lead${b.$3}, ${metres(b.$2)} ahead.';
    if (wallAhead != null && wallAhead <= 3) return '${lead}a wall, ${metres(wallAhead)} ahead.';
    const head = 'Nothing near ahead.';
    String at(P2 c) {
      final h = clockHour(plan.turn(f, headingOf(q, c)));
      return h == 12 ? 'straight ahead' : 'at $h o\'clock';
    }
    final door = doors.where((d) => q.dist(d.$1) <= 6).fold<(P2, String)?>(
        null, (a, d) => a == null || q.dist(d.$1) < q.dist(a.$1) ? d : a);
    if (door != null) return '$head ${_cap(door.$2)} is ${at(door.$1)}, ${metres(q.dist(door.$1))}.';
    (P2, double)? wall;
    for (final w in lv.walls) {
      final d = distToSegment(q, w.$1, w.$2);
      if (d <= 4 && (wall == null || d < wall.$2)) {
        final e = w.$2 - w.$1, l2 = e.dot(e);
        final tt = l2 == 0 ? 0.0 : ((q - w.$1).dot(e) / l2).clamp(0.0, 1.0);
        wall = (w.$1 + e * tt, d);
      }
    }
    if (wall != null) return '$head The nearest wall is ${at(wall.$1)}, ${metres(wall.$2)}.';
    return head;
  }

  String _doorName(List<String> ids, NavRoom? here) {
    final a = plan.roomById(ids.first), b = plan.roomById(ids.last);
    if (a == null || b == null) return 'a doorway';
    if (here?.id == a.id) return 'the doorway to ${b.spoken}';
    if (here?.id == b.id) return 'the doorway to ${a.spoken}';
    return 'the doorway between ${a.spoken} and ${b.spoken}';
  }

  bool _cool(double t) => _lastCorrection == null || t - _lastCorrection! >= config.correctionCooldownSeconds;

  Cue _say(double t, CueKind kind, String text,
      {Haptic haptic = Haptic.none, int priority = 1, String key = '', bool instruction = false, double? at}) {
    final c = Cue(t, kind, text, haptic: haptic, priority: priority, key: key, routeS: at);
    if (instruction) lastInstruction = c;
    return c;
  }
}

// ------------------------------------------------------------------------------------------------ speech

// What to say when cues come faster than speech: one cue at a time. A hazard (kind warning) comes before every other
// cue: it cuts any other cue being said and is said before every other waiting cue; no other cue cuts it. Among
// hazards, and among the other cues, a cue of priority 2 or more cuts a lower one (stairs now 4, turns and answers 3,
// hazards and arrival 2). Priority 0 (room names) is dropped when something else is being said; a queued cue older
// than [maxAgeSeconds] is dropped (not a cue with [Cue.keep]), and so is an early turn warning once the "turn now" of
// that turn is queued. A cue that a hazard cut is said again after the hazards while it is still valid (_cutBy). The
// app speaks the returned cues with TTS; the replay simulates the speaking time.
class SpeechQueue {
  SpeechQueue({this.maxAgeSeconds = 4.0});
  final double maxAgeSeconds;
  final List<Cue> _queue = [];
  Cue? speaking;
  final List<Cue> dropped = [];
  // The cues that a hazard cut and that wait to be said again, with the time of the cut.
  final Map<Cue, double> _cutAt = Map.identity();

  // A new cue. Returns the cue to speak at once (stop what is being said), or null (queued, or dropped).
  // [progress]: the user's distance along the route; a cue about a point the user has passed by more than 0.5 m
  // gives way to a new cue of the same priority.
  Cue? offer(Cue c, double now, {double? progress}) {
    if (c.cancels.isNotEmpty) {
      _queue.removeWhere((q) => c.cancels.contains(q.tag) && _drop(q));
      final cur = speaking;
      if (cur != null && c.cancels.contains(cur.tag) && !isHazard(cur)) {
        dropped.add(cur);
        return speaking = c; // cut it: it is no longer true
      }
    }
    if (c.kind == CueKind.offRoute || c.kind == CueKind.arrive && c.priority >= 2 || c.kind == CueKind.route) {
      // The route changed or ended: what is queued about the old route is out of date.
      _queue.removeWhere((q) => q.kind != CueKind.warning && q.kind != CueKind.position && _drop(q));
    }
    if (c.key.endsWith(':now')) _queue.removeWhere((q) => q.key == c.key.replaceFirst(':now', ':pre') && _drop(q));
    // A newer instruction replaces a cut instruction that waits to be said again.
    if (isInstruction(c)) _queue.removeWhere((q) => _cutAt.containsKey(q) && isInstruction(q) && _drop(q));
    final cur = speaking;
    if (cur == null) return speaking = c;
    final stale = progress != null && cur.routeS != null && cur.kind != CueKind.arrive && progress > cur.routeS! + 0.5;
    final sameTier = isHazard(c) == isHazard(cur);
    if (isHazard(c) && !isHazard(cur)) {
      _cutBy(cur, now);
      return speaking = c;
    }
    if (sameTier && c.priority >= 2 && (cur.priority < c.priority || stale && cur.priority == c.priority)) {
      // A more urgent cue, or one about a point the user has passed: say the new cue now. The cut cue is not
      // repeated, but a cut cue that the user must hear (Cue.keep) waits and is said again.
      if (cur.keep) _queue.insert(_placeOf(cur, first: true), cur);
      return speaking = c;
    }
    if (c.priority == 0) {
      dropped.add(c);
      return null;
    }
    _queue.insert(_placeOf(c), c);
    return null;
  }

  // Safety warnings: stairs, obstacles, a step in the floor, a narrow passage (RouteEvent kinds hazard, stairs and
  // stairs_now).
  static bool isHazard(Cue c) => c.kind == CueKind.warning;

  // Directions about the route: a cut one is said again only within the queue's time limit, counted from the cut,
  // and before the user passes its point.
  static bool isDirection(Cue c) => const {
        CueKind.route, CueKind.turn, CueKind.arrive, CueKind.offRoute, CueKind.door, CueKind.room
      }.contains(c.kind);

  // A cue that tells the user the next thing to do on the route: a newer one replaces a cut one.
  static bool isInstruction(Cue c) =>
      const {CueKind.route, CueKind.turn, CueKind.arrive, CueKind.offRoute}.contains(c.kind) && c.priority >= 1;

  // Import texts (Import from camera, the upload queue: lib/import_speech.dart) come after every other cue: a
  // hazard or a direction never waits behind them.
  static bool isImportCue(Cue c) => c.key == 'import' || c.key.startsWith('import:');

  // True while [c] waits in the queue (not being said).
  bool waiting(Cue c) => _queue.any((q) => identical(q, c));

  // A hazard cut [c]: it waits and is said again, from its start, after the hazards, unless it is not worth it (a
  // room name or "On route" of priority 0, an import progress or confirmation text) or a newer instruction waits.
  void _cutBy(Cue c, double now) {
    final repeat = c.keep || c.priority > 0 && !isImportCue(c);
    final replaced = isInstruction(c) && _queue.any((q) => isInstruction(q) && q.t >= c.t);
    if (!repeat || replaced) {
      dropped.add(c);
      return;
    }
    _cutAt[c] = now;
    _queue.insert(_placeOf(c, first: true), c);
  }

  // Where a cue goes in the queue: after the cues of a higher place (hazards first, by priority; then the other cues
  // by priority; at priority 1, the other cues before the import texts) and, unless [first], after the cues of the
  // same place. [first]: a cut cue that is said again goes before the cues of its own place.
  int _placeOf(Cue c, {bool first = false}) {
    int place(Cue q) => isHazard(q) ? 100 + q.priority : 2 * q.priority + (isImportCue(q) ? 0 : 1);
    final p = place(c);
    final i = _queue.indexWhere((q) => first ? place(q) <= p : place(q) < p);
    return i < 0 ? _queue.length : i;
  }

  // The cue being said has ended. Returns the next cue to say, or null. [progress]: the user's distance along the
  // route now; a queued cue about a point already passed is dropped. A cut cue's age counts from the cut; a cut
  // answer or status line is not dropped for its age.
  Cue? finished(double now, {double? progress}) {
    speaking = null;
    while (_queue.isNotEmpty) {
      final c = _queue.removeAt(0);
      final cutAt = _cutAt.remove(c);
      final from = cutAt ?? c.t;
      final kept = c.keep || cutAt != null && !isDirection(c);
      final passed = progress != null && c.routeS != null && c.kind != CueKind.arrive &&
          !c.key.contains('stairs_now') && c.routeS! < progress + (c.priority >= 3 ? -1.5 : 0.3);
      final age = c.kind == CueKind.position ? 2 * maxAgeSeconds : maxAgeSeconds; // "Position found." may wait
      if (passed || !kept && (now - from > age && c.priority < 2 || now - from > 2 * maxAgeSeconds)) {
        dropped.add(c);
        continue;
      }
      return speaking = c;
    }
    return null;
  }

  void clear() {
    _queue.clear();
    _cutAt.clear();
    speaking = null;
  }

  bool _drop(Cue c) {
    _cutAt.remove(c);
    dropped.add(c);
    return true;
  }
}

// ------------------------------------------------------------------------------------------------ session

// The pose in the map as the Localize screen computes it: the server's latest alignment (odometry from map, after a
// tracked frame with probability >= 0.8) applied to each odometry pose. Also the level (height with hysteresis), and
// the position error estimate for the engine.
class GuidanceSession {
  GuidanceSession(this.plan, {GuidanceConfig config = const GuidanceConfig(), this.holdingHeight = 1.3})
      : engine = GuidanceEngine(plan, config: config);

  final NavPlan plan;
  final GuidanceEngine engine;
  final double holdingHeight;
  static const showProbability = 0.8;
  static const driftPerMetre = 0.05, driftPerSecond = 0.01;

  Pose? _align; // odometry from map
  double _probability = 0;
  double? _sigma, _fixAt;
  double _walkedSinceFix = 0;
  List<double>? _lastOdom;
  int? _level;
  List<double>? mapPosition; // the latest pose in the map (camera position)

  // A new AR session: its odometry has a new origin, so the alignment waits for the next fix.
  void resetAlignment() {
    _align = null;
    _probability = 0;
    _fixAt = null;
    _lastOdom = null;
  }

  // A /localize/track answer for the frame taken at [t] (AR clock).
  void onResponse(double t, {required double probability, double? sigmaM, bool frameAgreed = false, Pose? odomFromMap}) {
    _probability = probability;
    if (odomFromMap != null && probability >= showProbability) {
      _align = odomFromMap;
      _sigma = sigmaM;
      if (frameAgreed) {
        _fixAt = t;
        _walkedSinceFix = 0;
      }
    }
  }

  // The host's LocalizationRule decision for the next poses (null: the session's own estimate).
  bool? localized;

  LocState loc(double t, bool tracking) => LocState(
        known: _align != null,
        tracking: tracking,
        probability: _probability,
        localized: localized,
        fixAge: _fixAt == null ? null : t - _fixAt!,
        errorM: (_sigma ?? 0.3) + driftPerMetre * _walkedSinceFix + driftPerSecond * (_fixAt == null ? 0 : t - _fixAt!),
      );

  // An AR odometry pose (camera, OpenCV axes, in the AR world).
  List<Cue> onPose(double t, Pose odomFromCamera, {bool tracking = true}) {
    final o = odomFromCamera.t;
    if (_lastOdom != null && tracking) {
      _walkedSinceFix += math.sqrt(math.pow(o[0] - _lastOdom![0], 2) + math.pow(o[2] - _lastOdom![2], 2) + math.pow(o[1] - _lastOdom![1], 2));
    }
    _lastOdom = o;
    final a = _align;
    if (a == null) return engine.update(t, loc: loc(t, tracking));
    final m = a.inverse() * odomFromCamera;
    mapPosition = m.t;
    final r = m.rotationMatrix;
    final forward = [r[2], r[5], r[8]];
    _level = levelOf(m.t);
    return engine.update(t, p3: m.t, forward3: forward, level: _level, loc: loc(t, tracking));
  }

  // The level whose floor is below the phone (holding height), with 0.35 m hysteresis at the midpoints (as
  // floorplan.dart LevelChooser).
  int levelOf(List<double> p3) {
    final floors = [for (final l in plan.levels) l.floorHeight];
    final f = plan.heightOf(p3) - holdingHeight;
    double below(int k) => k == 0 ? double.negativeInfinity : (floors[k - 1] + floors[k]) / 2;
    double above(int k) => k == floors.length - 1 ? double.infinity : (floors[k] + floors[k + 1]) / 2;
    final c = _level == null ? null : plan.levels.indexWhere((l) => l.index == _level);
    if (c != null && c >= 0 && f >= below(c) - 0.35 && f < above(c) + 0.35) return plan.levels[c].index;
    final k = Iterable<int>.generate(floors.length).firstWhere((k) => f < above(k), orElse: () => floors.length - 1);
    return plan.levels[k].index;
  }
}
