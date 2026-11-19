import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import 'floorplan.dart';
import 'geo.dart';
import 'walk_replay.dart';

// What the localize screen draws from above. Until the first confident localization: the raw odometry path (AR
// world, y up). After it, everything is drawn in a display frame fixed to the map (the map seen with the odometry's
// gravity-up axis at that first fix), so the map stays still and the path moves onto it: each odometry point is
// placed with the map alignment from the next confident localization after it (the alignment that corrected the
// drift accumulated up to then), the latest alignment for points after the last one. Only what lies within
// ±sliceHalfHeight of the phone is drawn, so other floors don't show.
class TopDownModel {
  final List<List<double>> path = []; // odometry x, y, z
  final List<double> pathTimes = []; // seconds, AR clock
  final Set<int> pathBreaks = {}; // path indices that start a new piece: the odometry jumped (re-anchored) there
  final List<List<double>> _fixes = []; // odometry positions of frames that agreed with the confident place
  final List<double> _fixTimes = [];
  final List<double> _alignmentTimes = [];
  final List<Pose> _displayFromOdom = []; // per confident localization: display-from-map ∘ map-from-odometry
  Pose? displayFromMap; // fixed once the first confident localization arrives
  Pose? current; // odometry from camera, OpenCV axes
  double currentTime = 0;
  Float32List? mapPointsXZ; // display x, z of map points within ±sliceHalfHeight of the phone
  int mapPointCount = 0;
  // Or, from a map-updater, the map as top-down histogram images (slices): the two around the phone's height in the
  // map, blended by [sliceBlend] (0 = only [sliceLower]). [sliceMeta]: their grid (x0, z0, cell metres per pixel).
  Map<String, dynamic>? sliceMeta;
  ui.Image? sliceLower, sliceUpper;
  double sliceBlend = 0, sliceMapY = 0;
  // Or over them, from a map-updater: the map's vector floor plan, drawn for the level the phone is on
  // ([floorLevel], an index into floorPlan.levels) with the [layers] switched on.
  FloorPlan? floorPlan;
  int? floorLevel;
  Set<FloorPlanLayer> layers = {...FloorPlanLayer.defaults};
  LevelPaths? _levelPaths;

  LevelPaths? get levelPaths {
    final plan = floorPlan, k = floorLevel;
    if (plan == null || k == null || k >= plan.levels.length) return null;
    final level = plan.levels[k];
    if (!identical(_levelPaths?.level, level)) _levelPaths = LevelPaths(plan, level);
    return _levelPaths;
  }

  // Replay of the walk (lib/walk_replay.dart): the play head on the AR clock; null: the live view around the phone.
  double? playTime;
  // The planned walking route (placeframe.route/1 legs, plan points [x, z] per level), drawn on its level.
  Map<String, dynamic>? route;
  // Points of interest to mark on the plan: (level, map point [x, y, z], name).
  List<(int?, List<double>, String)> pois = const [];
  List<List<double>>? _walk;
  (int, int)? _walkKey;

  // The walk in the display frame at the smoothed camera height (smoothHeights): a person at eye height, without
  // the frame-to-frame jitter of the poses.
  List<List<double>> get walkPath {
    final key = (path.length, _displayFromOdom.length);
    if (_walk != null && _walkKey == key) return _walk!;
    final pts = displayPath.toList();
    final h = smoothHeights([for (final p in pts) p[1]], pathTimes, breaks: pathBreaks);
    _walkKey = key;
    return _walk = [for (final (i, p) in pts.indexed) [p[0], h[i], p[2]]];
  }

  // The play head on the walk path (display x, smoothed height, z), or null in the live view.
  List<double>? get playDisplay {
    final t = playTime;
    if (t == null) return null;
    final w = walkAt(walkPath, pathTimes, t, breaks: pathBreaks);
    return w == null ? null : [w.x, w.y, w.z];
  }

  // What the view centres on and slices around: the play head while the walk replays, else the phone.
  List<double>? get focusDisplay => playDisplay ?? currentDisplay?.t;

  // The same in the map frame.
  List<double>? get focusMapPosition {
    final f = displayFromMap, p = playDisplay;
    if (p == null) return mapPosition;
    return f == null ? null : (f.inverse() * Pose(Pose.identity.q, p)).t;
  }

  // The walk point nearest to display (x, z) within [maxDist] metres (for selecting a point on the view).
  int? nearestWalkIndex(double x, double z, double maxDist) {
    int? best;
    var bd = maxDist;
    for (final (i, p) in walkPath.indexed) {
      final d = math.sqrt(math.pow(p[0] - x, 2) + math.pow(p[2] - z, 2));
      if (d < bd) {
        bd = d;
        best = i;
      }
    }
    return best;
  }

  // The phone's position in the map frame (needs the display frame, i.e. a confident localization).
  List<double>? get mapPosition {
    final f = displayFromMap, cur = currentDisplay;
    return f == null || cur == null ? null : (f.inverse() * cur).t;
  }
  double pathLength = 0; // metres moved

  static const sliceHalfHeight = 1.0;
  static const _minStep = 0.05;
  // Odometry moving faster than anyone walks re-anchored itself (ARCore corrects its world frame after relocalizing):
  // the path is not connected across it.
  static const _odometryJumpMetres = 1.0, _odometryJumpSpeed = 3.0;

  bool get registered => displayFromMap != null;

  void addPose(Pose worldFromCamera, double time) {
    current = worldFromCamera;
    currentTime = time;
    final p = worldFromCamera.t;
    if (path.isNotEmpty) {
      final step = Pose(Pose.identity.q, path.last).distanceTo(worldFromCamera);
      if (step < _minStep) return;
      final dt = math.max(time - pathTimes.last, 0.05);
      if (step > _odometryJumpMetres && step / dt > _odometryJumpSpeed) {
        pathBreaks.add(path.length);
      } else {
        pathLength += step;
      }
    }
    path.add(p);
    pathTimes.add(time);
  }

  // A confident localization's map alignment (odometry-from-map) at [time]. Returns true when the display frame
  // was (re)set, so the map points need cutting again.
  // The display frame is set once, at the first fix, and never changes: the map keeps its orientation. When the
  // alignment changes (drift corrected, or a different place), the path before it is re-placed with the new
  // alignment (each point uses the first alignment at or after its time), so it snaps back onto the map.
  bool addAlignment(double time, Pose odomFromMap, List<double> at) {
    final reset = displayFromMap == null;
    if (reset) displayFromMap = odomFromMap;
    _alignmentTimes.add(time);
    _displayFromOdom.add(displayFromMap! * odomFromMap.inverse());
    return reset;
  }

  void addFix(double time, List<double> odomPosition) {
    _fixes.add(odomPosition);
    _fixTimes.add(time);
  }

  Pose? get currentDisplay {
    final c = current;
    if (c == null) return null;
    return _displayFromOdom.isEmpty ? c : _displayFromOdom.last * c;
  }

  Iterable<List<double>> get displayPath => _display(path, pathTimes);

  Iterable<List<double>> get displayFixes => _display(_fixes, _fixTimes);

  // Display positions of odometry positions recorded at increasing [times]: each with the first alignment at or
  // after its time (both lists are in time order, so one pass).
  Iterable<List<double>> _display(List<List<double>> points, List<double> times) sync* {
    if (_displayFromOdom.isEmpty) {
      yield* points;
      return;
    }
    final matrices = [for (final a in _displayFromOdom) (a.rotationMatrix, a.t)];
    var j = 0;
    for (var i = 0; i < points.length; i++) {
      while (j < _alignmentTimes.length - 1 && _alignmentTimes[j] < times[i]) {
        j++;
      }
      final (r, t) = matrices[j];
      final p = points[i];
      yield [
        r[0] * p[0] + r[1] * p[1] + r[2] * p[2] + t[0],
        r[3] * p[0] + r[4] * p[1] + r[5] * p[2] + t[1],
        r[6] * p[0] + r[7] * p[1] + r[8] * p[2] + t[2],
      ];
    }
  }

  void reset() {
    path.clear();
    pathTimes.clear();
    pathBreaks.clear();
    _fixes.clear();
    _fixTimes.clear();
    _alignmentTimes.clear();
    _displayFromOdom.clear();
    displayFromMap = null;
    current = null;
    pathLength = 0;
    mapPointsXZ = null;
    mapPointCount = 0;
    sliceMeta = null;
    sliceLower = sliceUpper = null;
    sliceBlend = 0;
    floorPlan = null;
    floorLevel = null;
    _levelPaths = null;
    playTime = null;
    route = null;
    _walk = null;
    _walkKey = null;
  }

  // Map points (x, y, z in the map frame) in the display frame; only the slice around [height] (display y) is kept.
  void setMapPoints(Float32List xyz, double height) {
    final f = displayFromMap;
    if (f == null) return;
    final r = f.rotationMatrix, t = f.t;
    final out = Float32List(xyz.length ~/ 3 * 2);
    var n = 0;
    for (var i = 0; i + 2 < xyz.length; i += 3) {
      final x = xyz[i], y = xyz[i + 1], z = xyz[i + 2];
      final oy = r[3] * x + r[4] * y + r[5] * z + t[1];
      if ((oy - height).abs() > sliceHalfHeight) continue;
      out[n++] = r[0] * x + r[1] * y + r[2] * z + t[0];
      out[n++] = r[6] * x + r[7] * y + r[8] * z + t[2];
    }
    mapPointsXZ = Float32List.sublistView(out, 0, n);
    mapPointCount = n ~/ 2;
  }
}

class TopDownView extends StatelessWidget {
  const TopDownView({super.key, required this.model, required this.revision, this.span = 14, this.fontFamily,
      this.onSelectTime});
  final TopDownModel model;
  final int revision; // changes whenever the model does, so the painter repaints
  final double span; // metres across the view
  final String? fontFamily; // of the labels; null: the platform's font
  final ValueChanged<double>? onSelectTime; // a tap near the walk: the time of the walk point there

  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: AspectRatio(
          aspectRatio: 1,
          child: LayoutBuilder(
            builder: (context, box) => GestureDetector(
              onTapUp: onSelectTime == null ? null : (d) => _select(d.localPosition, box.biggest),
              child: CustomPaint(painter: _TopDownPainter(model, revision, span, fontFamily), child: const SizedBox.expand()),
            ),
          ),
        ),
      );

  void _select(Offset at, Size size) {
    final c = model.focusDisplay;
    if (c == null) return;
    final scale = size.shortestSide / span;
    final i = model.nearestWalkIndex(
        c[0] + (at.dx - size.width / 2) / scale, c[2] + (at.dy - size.height / 2) / scale, 24 / scale);
    if (i != null) onSelectTime!(model.pathTimes[i]);
  }
}

class _TopDownPainter extends CustomPainter {
  _TopDownPainter(this.m, this.revision, this.span, this.fontFamily);
  final TopDownModel m;
  final int revision;
  final double span; // the view follows the phone and never rotates
  final String? fontFamily;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFF15191E));
    final cur = m.currentDisplay;
    if (cur == null) {
      _label(canvas, size, 'Waiting for AR tracking…');
      return;
    }
    // Centred on the phone (or on the play head of a replayed walk) at a fixed scale: the map only translates.
    // Only what lies within ±sliceHalfHeight of the phone's height, or of the walk height at the play head, shows.
    final focus = m.focusDisplay!, playT = m.playTime, playing = playT != null;
    bool inSlice(List<double> p) => (p[1] - focus[1]).abs() <= TopDownModel.sliceHalfHeight;
    final path3 = m.walkPath;
    final shown = playing ? indexAt(m.pathTimes, playT) + 1 : path3.length;
    final scale = size.shortestSide / span;
    final cx = focus[0], cz = focus[2];
    Offset s(double x, double z) => Offset(size.width / 2 + (x - cx) * scale, size.height / 2 + (z - cz) * scale);

    final plan = m.levelPaths, showPoints = plan == null || m.layers.contains(FloorPlanLayer.slices);
    if (showPoints) _drawSlices(canvas, size, scale, cx, cz);
    final pts = m.sliceMeta == null && showPoints ? m.mapPointsXZ : null;
    if (pts != null && pts.isNotEmpty) {
      final screen = Float32List(pts.length);
      for (var i = 0; i < pts.length; i += 2) {
        screen[i] = size.width / 2 + (pts[i] - cx) * scale;
        screen[i + 1] = size.height / 2 + (pts[i + 1] - cz) * scale;
      }
      canvas.drawRawPoints(ui.PointMode.points, screen,
          Paint()
            ..color = const Color(0x99B0BEC5)
            ..strokeWidth = 1.5);
    }
    final f = m.displayFromMap;
    if (plan != null && f != null) {
      paintFloorPlan(canvas, size, plan, m.floorPlan!.displayAffine(plan.level, f.rotationMatrix, f.t), scale, cx, cz,
          m.layers, fontFamily: fontFamily);
      canvas.drawRRect(RRect.fromLTRBR(6, 5, 150, 25, const Radius.circular(4)), Paint()..color = const Color(0xC015191E));
      _text(canvas, 'Floor: ${plan.level.name} (${m.floorLevel! + 1} of ${m.floorPlan!.levels.length})',
          const Offset(12, 8));
      _drawRoute(canvas, m.floorLevel!, m.floorPlan!, f, s);
      _drawPois(canvas, s);
    }
    _scaleBar(canvas, size, scale);

    // The path, broken wherever it leaves the height slice (stairs to another floor).
    final path = Path();
    var drawing = false;
    for (final (i, p) in path3.take(shown).indexed) {
      final gap = i > 0 && m.pathTimes[i] - m.pathTimes[i - 1] > 1.0;
      if (!inSlice(p) || m.pathBreaks.contains(i) || gap) {
        drawing = false;
      }
      if (!inSlice(p)) {
        drawing = false;
        continue;
      }
      final q = s(p[0], p[2]);
      drawing ? path.lineTo(q.dx, q.dy) : path.moveTo(q.dx, q.dy);
      drawing = true;
    }
    {
      canvas.drawPath(path, Paint()
        ..color = const Color(0xFF42A5F5)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5);
    }
    if (!playing) {
      for (final p in m.displayFixes.where(inSlice)) {
        canvas.drawCircle(s(p[0], p[2]), 5, Paint()..color = const Color(0xFF66BB6A));
      }
    }
    if (playing) {
      // The play head: a yellow dot with a ring; the phone stays drawn, dimmer, where it is now.
      final q = s(focus[0], focus[2]);
      canvas.drawCircle(q, 8, Paint()..color = const Color(0xFFFDE725));
      canvas.drawCircle(q, 14, Paint()
        ..color = const Color(0xFFFDE725)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2);
      canvas.drawRRect(RRect.fromLTRBR(6, 29, 250, 49, const Radius.circular(4)), Paint()..color = const Color(0xC015191E));
      _text(canvas, 'Replay: the map within ±1 m of the walk height', const Offset(12, 32));
      final here = s(cur.t[0], cur.t[2]);
      canvas.drawCircle(here, 5, Paint()..color = Colors.white38);
      return;
    }
    // The phone: a dot with its viewing direction (the camera's +z axis, projected onto the floor).
    final here = s(cur.t[0], cur.t[2]);
    final r = cur.rotationMatrix;
    final dir = Offset(r[2], r[8]);
    if (dir.distance > 1e-3) {
      canvas.drawLine(here, here + dir / dir.distance * 22, Paint()
        ..color = Colors.white
        ..strokeWidth = 3);
    }
    canvas.drawCircle(here, 6, Paint()..color = Colors.white);
  }

  // The planned route's walk legs on the level shown. A level's plan point is on its floor; the route is at eye
  // height above it, so on the view it is drawn on the level it belongs to (other levels are outside the ±1 m band).
  void _drawRoute(Canvas canvas, int level, FloorPlan plan, Pose f, Offset Function(double, double) s) {
    final legs = m.route?['legs'];
    if (legs is! List) return;
    final a = plan.displayAffine(plan.levels[level], f.rotationMatrix, f.t);
    final path = Path();
    for (final leg in legs) {
      if (leg is! Map || leg['type'] != 'walk' || (leg['level'] as num?)?.toInt() != level) continue;
      final pts = [for (final q in (leg['polyline'] as List? ?? const [])) a.apply((q[0] as num).toDouble(), (q[1] as num).toDouble())];
      for (final (i, d) in pts.indexed) {
        final o = s(d[0], d[1]);
        i == 0 ? path.moveTo(o.dx, o.dy) : path.lineTo(o.dx, o.dy);
      }
    }
    canvas.drawPath(path, Paint()
      ..color = const Color(0x99000000)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6);
    canvas.drawPath(path, Paint()
      ..color = const Color(0xFFFF4FD8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.5);
  }

  // Points of interest on the level shown: a pin with the name.
  void _drawPois(Canvas canvas, Offset Function(double, double) s) {
    final f = m.displayFromMap, k = m.floorLevel;
    if (f == null) return;
    for (final (level, p3, name) in m.pois) {
      if (level != null && k != null && level != k) continue;
      final d = (f * Pose(Pose.identity.q, p3)).t;
      final o = s(d[0], d[2]);
      canvas.drawCircle(o, 6, Paint()..color = const Color(0xFFFF7043));
      canvas.drawCircle(o, 6, Paint()
        ..color = Colors.black
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5);
      _text(canvas, name, o + const Offset(8, -8));
    }
  }

  // The two map slices around the phone's height, blended. A slice pixel (u, v) is the map cell at
  // x = x0 + (u + ½) cell, z = z0 + (v + ½) cell (at the phone's map height); the display frame turns and shifts
  // the map's x/z plane, so one affine transform takes the image to the screen.
  void _drawSlices(Canvas canvas, Size size, double scale, double cx, double cz) {
    final meta = m.sliceMeta, f = m.displayFromMap;
    if (meta == null || f == null) return;
    final c = (meta['cell'] as num).toDouble(), x0 = (meta['x0'] as num).toDouble(), z0 = (meta['z0'] as num).toDouble();
    final r = f.rotationMatrix, t = f.t, y = m.sliceMapY;
    final a = scale * r[0] * c, b = scale * r[2] * c, d = scale * r[6] * c, e = scale * r[8] * c;
    final tx = size.width / 2 + scale * (r[0] * (x0 + c / 2) + r[2] * (z0 + c / 2) + r[1] * y + t[0] - cx);
    final ty = size.height / 2 + scale * (r[6] * (x0 + c / 2) + r[8] * (z0 + c / 2) + r[7] * y + t[2] - cz);
    canvas.save();
    canvas.transform(Float64List.fromList([a, d, 0, 0, b, e, 0, 0, 0, 0, 1, 0, tx, ty, 0, 1]));
    void draw(ui.Image? img, double weight) {
      if (img == null || weight <= 0.01) return;
      canvas.drawImage(img, Offset.zero, Paint()
        ..filterQuality = FilterQuality.low
        ..blendMode = BlendMode.plus // the weighted sum of the two slices, over the background
        ..colorFilter = ColorFilter.mode(const Color(0xFFB0BEC5).withValues(alpha: weight), BlendMode.modulate));
    }

    draw(m.sliceLower, 1 - m.sliceBlend);
    draw(m.sliceUpper, m.sliceBlend);
    canvas.restore();
  }

  void _label(Canvas canvas, Size size, String text) => _text(canvas, text, Offset(12, size.height / 2 - 8));

  void _scaleBar(Canvas canvas, Size size, double scale) {
    final metres = scale * 1.0 > 40 ? 1.0 : (scale * 5 > 40 ? 5.0 : 10.0);
    final y = size.height - 14, x0 = 12.0, x1 = x0 + metres * scale;
    canvas.drawLine(Offset(x0, y), Offset(x1, y), Paint()
      ..color = Colors.white70
      ..strokeWidth = 2);
    _text(canvas, '${metres.round()} m', Offset(x1 + 6, y - 8));
  }

  void _text(Canvas canvas, String text, Offset at) {
    final tp = TextPainter(
        text: TextSpan(text: text, style: TextStyle(color: Colors.white70, fontSize: 12, fontFamily: fontFamily)),
        textDirection: TextDirection.ltr)
      ..layout();
    tp.paint(canvas, at);
  }

  @override
  bool shouldRepaint(_TopDownPainter old) => old.revision != revision;
}
