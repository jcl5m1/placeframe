import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/floorplan.dart';
import 'package:placeframe_mobile/geo.dart';
import 'package:placeframe_mobile/top_down.dart';

// Renders the top-down view with a real floor plan, as the phone draws it once localized, and checks that the walls
// are drawn. With PF_SCREENSHOT_DIR set, the images are saved there as PNG.
const _font = 'Roboto';

// The display frame of the phone (AR odometry, y up) seen from the map (OpenCV, y down): turned 180° about x.
const _displayFromMap = Pose([1, 0, 0, 0], [0, 0, 0]);

FloorPlan _fixture(String name) => FloorPlan.fromJson(
    jsonDecode(File('test/fixtures/floorplan_$name.json').readAsStringSync()) as Map<String, dynamic>);

void main() {
  setUpAll(() async {
    // Real glyphs instead of the test font's boxes, when the Flutter SDK's Roboto is at hand.
    final root = Platform.environment['FLUTTER_ROOT'];
    final file = File('$root/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf');
    if (root != null && file.existsSync()) {
      await (FontLoader(_font)..addFont(Future.value(file.readAsBytesSync().buffer.asByteData()))).load();
    }
  });

  // Whole levels at 720 x 720 pixels, and what the phone shows: 14 m across, around the phone, 400 x 400 logical
  // pixels at 2 pixels each.
  for (final (name, k, span, ratio) in [
    ('fairhills', 0, 20.0, 1.0),
    ('fairhills', 1, 20.0, 1.0),
    ('fairhills', 2, 20.0, 1.0),
    ('fairhills', 1, 14.0, 2.0),
    ('lakehouse', 0, 36.0, 1.0),
  ]) {
    testWidgets('$name level $k, $span m across', (tester) async {
      final plan = _fixture(name), level = plan.levels[k];
      final pts = level.walkable.expand((a) => a.outer);
      double mid(Iterable<double> v) => (v.reduce(math.min) + v.reduce(math.max)) / 2;
      final centre = span < 20 ? level.rooms.first.center : Offset(mid(pts.map((p) => p.dx)), mid(pts.map((p) => p.dy)));
      final up = plan.gravityUp, floor = plan.mapPointOnLevel(level, centre.dx, centre.dy);
      final phoneMap = [for (var i = 0; i < 3; i++) floor[i] + up[i] * 1.45];

      final model = TopDownModel();
      model.addAlignment(0, _displayFromMap, const [0, 0, 0]);
      // Looking along the map's +x.
      model.addPose(_displayFromMap * Pose(const [0, -0.7071067811865476, 0, 0.7071067811865476], phoneMap), 0);
      model.floorPlan = plan;
      model.floorLevel = LevelChooser().choose(plan, model.mapPosition!);
      expect(model.floorLevel, k);

      final key = GlobalKey();
      tester.view.physicalSize = Size.square(ratio == 1 ? 720 : 400 * ratio);
      tester.view.devicePixelRatio = ratio;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RepaintBoundary(
          key: key,
          child: TopDownView(model: model, revision: 0, span: span, fontFamily: _font),
        ),
      ));

      final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final bytes = await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: ratio);
        final rgba = await image.toByteData();
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        return (rgba!, png!);
      });
      final (rgba, png) = bytes!;
      var white = 0;
      for (var i = 0; i < rgba.lengthInBytes; i += 4) {
        if (rgba.getUint8(i) > 230 && rgba.getUint8(i + 1) > 230 && rgba.getUint8(i + 2) > 230) white++;
      }
      expect(white, greaterThan(2000), reason: 'walls drawn');

      final dir = Platform.environment['PF_SCREENSHOT_DIR'];
      if (dir != null) {
        final file = File('$dir/${name}_${level.name}_${span.round()}m.png')..createSync(recursive: true);
        file.writeAsBytesSync(png.buffer.asUint8List());
      }
    });
  }

  testWidgets('without a floor plan the view draws as before', (tester) async {
    final model = TopDownModel()..addAlignment(0, _displayFromMap, const [0, 0, 0]);
    model.addPose(_displayFromMap * const Pose([0, 0, 0, 1], [0, -1.4, 0]), 0);
    expect(model.levelPaths, isNull);
    await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr, child: TopDownView(model: model, revision: 0)));
    expect(tester.takeException(), isNull);
  });
}
