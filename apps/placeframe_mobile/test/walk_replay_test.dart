import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/floorplan.dart';
import 'package:placeframe_mobile/geo.dart';
import 'package:placeframe_mobile/top_down.dart';
import 'package:placeframe_mobile/walk_replay.dart';

// Walk replay on the top-down view (task #79). With PF_SCREENSHOT_DIR set, the replayed lakehouse walk is saved there.
const _font = 'Roboto';
const _displayFromMap = Pose([1, 0, 0, 0], [0, 0, 0]); // map (y down) seen with y up: turned 180° about x

void main() {
  setUpAll(() async {
    final root = Platform.environment['FLUTTER_ROOT'];
    final file = File('$root/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf');
    if (root != null && file.existsSync()) {
      await (FontLoader(_font)..addFont(Future.value(file.readAsBytesSync().buffer.asByteData()))).load();
    }
  });

  test('smoothHeights: median within 1.5 s, not across gaps', () {
    final t = [0.0, 0.5, 1.0, 1.5, 2.0, 10.0, 10.5];
    final h = [1.4, 1.4, 3.0, 1.4, 1.4, 5.0, 5.0]; // one pose jump at 1.0 s; a new stretch after the gap
    final s = smoothHeights(h, t);
    expect(s.take(5), everyElement(1.4));
    expect(s.skip(5), everyElement(5.0));
  });

  test('walkAt interpolates, holds in a gap; the play head skips long gaps and ends', () {
    final pts = [[0.0, 1.0, 0.0], [1.0, 1.0, 0.0], [5.0, 1.0, 0.0]];
    final t = [0.0, 1.0, 10.0];
    expect(walkAt(pts, t, -1), isNull);
    final w = walkAt(pts, t, 0.25)!;
    expect((w.x, w.gap), (0.25, false));
    final g = walkAt(pts, t, 4)!;
    expect((g.x, g.gap, g.i), (1.0, true, 1));
    expect(advancePlayHead(t, 0.5, 0.1, 1), closeTo(0.6, 1e-9));
    expect(advancePlayHead(t, 0.9, 0.1, 4), 10.0); // into the 9 s gap: jumps to its end
    expect(advancePlayHead(t, 9.9, 0.1, 4), isNull);
  });

  test('the model follows the play head: walk height and map position', () {
    final m = TopDownModel()..addAlignment(0, _displayFromMap, const [0, 0, 0]);
    for (var i = 0; i <= 20; i++) {
      // Up a stair from t = 10 s: 0.17 m per step.
      final h = i < 10 ? 1.4 : 1.4 + 0.17 * (i - 10);
      m.addPose(_displayFromMap * Pose(Pose.identity.q, [i * 0.5, -h, 0]), i * 0.5);
    }
    expect(m.focusDisplay, m.currentDisplay!.t);
    m.playTime = 2.25;
    expect(m.focusDisplay![0], closeTo(2.25, 1e-9));
    expect(m.focusDisplay![1], closeTo(1.4, 1e-9));
    expect(m.focusMapPosition![1], closeTo(-1.4, 1e-9)); // map y down
    m.playTime = 9.5;
    expect(m.focusDisplay![1], greaterThan(2.5)); // on the stair, at the smoothed height
    expect(m.nearestWalkIndex(3.1, 0.1, 0.5), 6);
    m.playTime = null;
    expect(m.focusDisplay, m.currentDisplay!.t);
  });

  testWidgets('Play, speed, scrubber and Stop', (tester) async {
    final m = TopDownModel()..addAlignment(0, _displayFromMap, const [0, 0, 0]);
    for (var i = 0; i <= 100; i++) {
      m.addPose(_displayFromMap * Pose(Pose.identity.q, [i * 0.1, -1.4, 0]), i * 0.2);
    }
    var changes = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: WalkPlayer(model: m, onChanged: () => changes++))));
    expect(find.bySemanticsLabel('Play the walk'), findsOneWidget);
    expect(find.text('live'), findsOneWidget);
    await tester.tap(find.text('16×'));
    await tester.tap(find.text('Play'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(m.playTime, closeTo(1.6, 0.01)); // 0.1 s at 16x, after the first frame
    expect(find.bySemanticsLabel('Pause the walk'), findsOneWidget);
    await tester.tap(find.text('Pause'));
    await tester.pump();
    final paused = m.playTime!;
    await tester.pump(const Duration(milliseconds: 300));
    expect(m.playTime, paused);
    await tester.drag(find.byType(Slider), const Offset(-1000, 0));
    await tester.pump();
    expect(m.playTime, 0);
    await tester.tap(find.bySemanticsLabel('Stop the replay, back to the live view'));
    await tester.pump();
    expect(m.playTime, isNull);
    expect(changes, greaterThan(3));
    await tester.pumpWidget(const SizedBox()); // the ticker stops with the widget
  });

  testWidgets('lakehouse: a walk replayed with the route and points of interest', (tester) async {
    final plan = FloorPlan.fromJson(
        jsonDecode(File('test/fixtures/floorplan_lakehouse.json').readAsStringSync()) as Map<String, dynamic>);
    final level = plan.levels[0], up = plan.gravityUp;
    List<double> eye(double x, double z, double above) {
      final f = plan.mapPointOnLevel(level, x, z);
      return [for (var i = 0; i < 3; i++) f[i] + up[i] * above];
    }

    // From the kitchen to the dining room through the utility room, about 1 m/s, holding the phone at 1.4-1.5 m.
    final way = [[-2.985, 2.749], [-3.005, -1.72], [1.0, -3.0], [4.188, -4.684]];
    final m = TopDownModel()..addAlignment(0, _displayFromMap, const [0, 0, 0]);
    var t = 0.0;
    for (var s = 0; s + 1 < way.length; s++) {
      final a = way[s], b = way[s + 1];
      final n = 20;
      for (var i = 0; i < n; i++) {
        final k = i / n, x = a[0] + (b[0] - a[0]) * k, z = a[1] + (b[1] - a[1]) * k;
        m.addPose(_displayFromMap * Pose(Pose.identity.q, eye(x, z, 1.45 + 0.05 * ((i % 3) - 1))), t);
        t += 0.25;
      }
    }
    m
      ..floorPlan = plan
      ..floorLevel = 0
      ..route = {
        'legs': [
          {'type': 'walk', 'level': 0, 'polyline': [[4.188, -4.684], [1.0, -3.0], [-3.005, -1.72], [-2.985, 2.749]]},
        ],
      }
      ..pois = [(0, eye(-2.985, 2.749, 1.45), 'kitchen sink'), (0, eye(4.188, -4.684, 1.45), 'dining table')]
      ..playTime = 7.6;
    expect(m.focusDisplay![1], closeTo(m.walkPath[30][1], 0.05));

    final key = GlobalKey();
    tester.view.physicalSize = const Size.square(800);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: RepaintBoundary(key: key, child: TopDownView(model: m, revision: 0, span: 16, fontFamily: _font)),
    ));
    expect(tester.takeException(), isNull);
    final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final png = await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 2);
      final rgba = (await image.toByteData())!;
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      image.dispose();
      return (rgba, bytes);
    });
    final (rgba, bytes) = png!;
    var yellow = 0, magenta = 0;
    for (var i = 0; i < rgba.lengthInBytes; i += 4) {
      final r = rgba.getUint8(i), g = rgba.getUint8(i + 1), b = rgba.getUint8(i + 2);
      if (r > 230 && g > 210 && b < 80) yellow++;
      if (r > 230 && g < 110 && b > 190) magenta++;
    }
    expect(yellow, greaterThan(100), reason: 'play head drawn');
    expect(magenta, greaterThan(200), reason: 'route drawn');
    final dir = Platform.environment['PF_SCREENSHOT_DIR'];
    if (dir != null) {
      File('$dir/walk_replay_lakehouse.png')
        ..createSync(recursive: true)
        ..writeAsBytesSync(bytes.buffer.asUint8List());
    }
  });
}
