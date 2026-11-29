import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/poi.dart';
import 'package:placeframe_mobile/poi_view.dart';

// The "Add point" controls with a fake speech dialog and a store without a server. With PF_SCREENSHOT_DIR set, the
// panel and the list are saved there as PNG.
const _font = 'Roboto';
final _shotKey = GlobalKey();

class _Server implements PoiClient {
  final Map<String, Poi> pois = {};
  @override
  bool get available => true;
  @override
  Future<List<Poi>> list(String mapId) async => pois.values.toList();
  @override
  Future<Poi> create(String mapId, Poi poi) async => pois.putIfAbsent(poi.id, () => poi);
  @override
  Future<Poi> rename(String mapId, String id, String name) async => pois[id] = pois[id]!.renamed(name);
  @override
  Future<void> delete(String mapId, String id) async => pois.remove(id);
}

class _Harness {
  final server = _Server();
  late final store = PoiStore('map-1', client: server, storage: MemoryPoiStorage(), autoRetry: false);
  final said = <String>[];
  List<String> heard = const [];
  bool recognizer = true;
  PoiPlace? place = const PoiPlace('map-1', [1, -1.4, 2], level: 0, room: 'the kitchen');
  String? mapId = 'map-1';
  int changes = 0;

  Widget panel() => RepaintBoundary(key: _shotKey, child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(brightness: Brightness.dark, fontFamily: _font),
        home: Scaffold(
          body: ListView(children: [
            PoiPanel(
              mapId: () => mapId,
              where: () => place,
              listen: (prompt) async {
                if (!recognizer) throw PlatformException(code: 'no_recognizer');
                return heard;
              },
              say: said.add,
              storeFor: (_) => store,
              onChanged: () => changes++,
            ),
          ]),
        ),
      ));
}

Future<void> _tap(WidgetTester tester, String label) async {
  await tester.tap(find.bySemanticsLabel(label));
  await tester.pumpAndSettle();
}

Future<void> _shot(WidgetTester tester, String name) async {
  final dir = Platform.environment['PF_SCREENSHOT_DIR'];
  if (dir == null) return;
  final boundary = _shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return bytes!;
  });
  File('$dir/$name.png')
    ..createSync(recursive: true)
    ..writeAsBytesSync(png!.buffer.asUint8List());
}

void main() {
  setUpAll(() async {
    final root = Platform.environment['FLUTTER_ROOT'];
    final file = File('$root/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf');
    if (root != null && file.existsSync()) {
      await (FontLoader(_font)..addFont(Future.value(file.readAsBytesSync().buffer.asByteData()))).load();
    }
  });

  testWidgets('Add point: names the point by voice and says the confirmation', (tester) async {
    final h = _Harness();
    await tester.binding.setSurfaceSize(const Size(400, 400));
    await tester.pumpWidget(h.panel());
    for (final label in ['Add point', 'Points by voice', 'My points']) {
      expect(find.bySemanticsLabel(label), findsOneWidget);
      expect(tester.getSize(find.bySemanticsLabel(label)).height, greaterThanOrEqualTo(48));
    }

    h.heard = ['kitchen sink', 'kitchen think'];
    await _tap(tester, 'Add point');
    expect(h.said.last, 'Saved: kitchen sink, in the kitchen. You have 1 point here.');
    h.heard = ['front door'];
    await _tap(tester, 'Add point');
    h.heard = ['coffee machine'];
    await _tap(tester, 'Add point');
    expect(h.said.last, 'Saved: coffee machine, in the kitchen. You have 3 points here.');
    expect(h.store.pois.map((p) => p.name), ['kitchen sink', 'front door', 'coffee machine']);
    expect(h.store.pois.first.p3, [1, -1.4, 2]);
    expect(h.store.pois.first.level, 0);
    expect(h.changes, 3);
    expect(h.server.pois.length, 3); // uploaded
    expect(find.text('Saved: coffee machine, in the kitchen. You have 3 points here.'), findsOneWidget);
    expect(find.bySemanticsLabel('My points'), findsOneWidget);
    await _shot(tester, 'poi_panel');
  });

  testWidgets('Add point: speaks the errors', (tester) async {
    final h = _Harness();
    await tester.pumpWidget(h.panel());
    h.heard = const [];
    await _tap(tester, 'Add point');
    expect(h.said.last, PoiSpeech.noName);
    h.place = null;
    await _tap(tester, 'Add point');
    expect(h.said.last, PoiSpeech.notLocalized);
    h.mapId = null;
    await _tap(tester, 'Add point');
    expect(h.said.last, PoiSpeech.noMap);
    expect(h.store.pois, isEmpty);
  });

  testWidgets('Add point: types the name when the phone has no speech recognition', (tester) async {
    final h = _Harness()..recognizer = false;
    await tester.pumpWidget(h.panel());
    await tester.tap(find.bySemanticsLabel('Add point'));
    await tester.pumpAndSettle();
    expect(h.said.last, PoiSpeech.noSpeech);
    await tester.enterText(find.byType(TextField), 'back door');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(h.said.last, 'Saved: back door, in the kitchen. You have 1 point here.');
  });

  testWidgets('Points by voice: list, rename, delete', (tester) async {
    final h = _Harness();
    await h.store.add('kitchen sink', [1, -1.4, 2], level: 0);
    await h.store.add('front door', [11, -1.4, 2], level: 0);
    await tester.pumpWidget(h.panel());
    h.heard = ['list points'];
    await _tap(tester, 'Points by voice');
    expect(h.said.last, 'You have 2 points: kitchen sink, 1 metre away; front door, 10 metres away.');
    h.heard = ['rename front door to back door'];
    await _tap(tester, 'Points by voice');
    expect(h.said.last, 'Renamed front door to back door.');
    h.heard = ['delete the kitchen sink'];
    await _tap(tester, 'Points by voice');
    expect(h.said.last, 'Deleted: kitchen sink. You have 1 point here.');
    h.heard = ['delete garage'];
    await _tap(tester, 'Points by voice');
    expect(h.said.last, 'I did not find a point called garage. Say "list points" to hear them.');
    expect(h.store.pois.map((p) => p.name), ['back door']);
  });

  testWidgets('My points: rename and delete by touch', (tester) async {
    final h = _Harness();
    await h.store.add('kitchen sink', [1, -1.4, 2], level: 0);
    await h.store.add('front door', [4, -1.4, 6], level: 0);
    await tester.binding.setSurfaceSize(const Size(400, 640));
    await tester.pumpWidget(h.panel());
    await _tap(tester, 'My points');
    expect(find.text('kitchen sink, 1 metre away'), findsOneWidget);
    expect(find.text('front door, 5 metres away'), findsOneWidget);
    await _shot(tester, 'poi_list');

    h.heard = ['sink'];
    await _tap(tester, 'Rename kitchen sink');
    expect(h.said.last, 'Renamed kitchen sink to sink.');
    await _tap(tester, 'Delete front door');
    expect(h.said.last, 'Delete front door? Choose Delete or Keep.');
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(h.said.last, 'Deleted: front door. You have 1 point here.');
    expect(h.store.pois.map((p) => p.name), ['sink']);
    expect(h.server.pois.values.map((p) => p.name), ['sink']);
    await _tap(tester, 'Say all points');
    expect(h.said.last, 'You have 1 point: sink, 1 metre away.');
  });

  testWidgets('split panel (task #285): Points by voice apart from Add point and My points, one message', (tester) async {
    final h = _Harness();
    final actions = PoiActions(mapId: () => h.mapId, where: () => h.place, listen: (_) async => h.heard, say: h.said.add,
        storeFor: (_) => h.store);
    await tester.binding.setSurfaceSize(const Size(400, 800));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ListView(children: [
          PoiPanel(key: const Key('voice'), actions: actions, parts: const {PoiPart.voice}),
          const SizedBox(height: 200),
          PoiPanel(key: const Key('buttons'), actions: actions, parts: const {PoiPart.buttons}),
        ]),
      ),
    ));
    List<String> labels(String part) => [
          for (final b in tester.widgetList<PoiButton>(
              find.descendant(of: find.byKey(Key(part)), matching: find.byType(PoiButton))))
            b.label
        ];
    expect(labels('voice'), ['Points by voice']);
    expect(labels('buttons'), ['Add point', 'My points']);
    final voice = tester.getRect(find.bySemanticsLabel('Points by voice')), add = tester.getRect(find.bySemanticsLabel('Add point'));
    expect(voice.overlaps(add), isFalse);
    expect(voice.height, greaterThanOrEqualTo(48));
    expect(add.height, greaterThanOrEqualTo(48));

    h.heard = ['kitchen sink'];
    await _tap(tester, 'Add point');
    // The message of the lower button shows (and is read by TalkBack) once, in the live line at the top.
    expect(find.text('Saved: kitchen sink, in the kitchen. You have 1 point here.'), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('voice')),
        matching: find.text('Saved: kitchen sink, in the kitchen. You have 1 point here.')), findsOneWidget);
  });
}
