import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/devices.dart';
import 'package:placeframe_mobile/devices_screen.dart';

import 'devices_fake.dart';

// Task #362: the Devices list and the Pair a device screen with the #360 API in memory: waiting -> paired -> Undo,
// expired -> New code, leaving cancels the code, Rename, Remove, the TalkBack labels and the 88 dp controls.
void main() {
  late FakeDevicesServer server;
  late DateTime t;
  late List<String> said, codeSaid;
  late List<bool> screenOn, bright;
  late int vibrations;

  DevicesEnv env() => DevicesEnv(
        api: server.api(),
        say: (text, key) => said.add(text),
        sayCode: codeSaid.add,
        mapIds: () => ['map-1'],
        maps: () async => [
          MapInfo({'id': 'map-1', 'name': 'Lakehouse'}),
          MapInfo({'id': 'map-2', 'name': 'Garage'}),
        ],
        vibrate: () => vibrations++,
        keepScreenOn: (on) async => screenOn.add(on),
        fullBrightness: (on) async => bright.add(on),
      );

  setUp(() {
    server = FakeDevicesServer();
    t = DateTime(2026, 11, 30, 10, 15);
    said = [];
    codeSaid = [];
    screenOn = [];
    bright = [];
    vibrations = 0;
  });

  Future<void> seconds(WidgetTester tester, int n) async {
    for (var i = 0; i < n; i++) {
      t = t.add(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
    }
  }

  // The Devices list with the Pair a device screen pushed from it.
  Future<void> openPair(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(home: DevicesScreen(env: env(), now: () => t)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pair')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400)); // the page transition
  }

  testWidgets('pair: QR code, code, countdown; paired with Undo; Undo removes the device', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400); // a Pixel: 411 x 914 dp
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    final semantics = tester.ensureSemantics();
    await openPair(tester);
    expect(find.byKey(const Key('qr')), findsOneWidget);
    expect(find.bySemanticsLabel(PairTexts.qrLabel), findsOneWidget);
    expect(find.text('K7Q2 9XH1'), findsOneWidget);
    expect(find.text('Code is good for 5:00'), findsOneWidget);
    expect(said.last, PairTexts.ready);
    expect(screenOn, [true]);
    expect(bright, [true]);
    await seconds(tester, 28);
    expect(find.text('Code is good for 4:32'), findsOneWidget);
    await tester.tap(find.text('Say the code'));
    expect(codeSaid.single, 'K, 7, Q, 2. 9, X, H, 1.');
    expect(said.any((s) => s.contains('K7Q2')), isFalse); // the code is not in the logged speech
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));

    server.deviceReads();
    await seconds(tester, 2);
    expect(find.text('Found. Paired: Hall camera. It localizes in Lakehouse.'), findsOneWidget);
    expect(said.last, 'Found. Paired: Hall camera. It localizes in Lakehouse.');
    expect(vibrations, 1);
    expect(find.byKey(const Key('qr')), findsNothing);
    expect(tester.getSize(find.byKey(const Key('undo'))).height, greaterThanOrEqualTo(88));
    final undo = tester.getSemantics(find.bySemanticsLabel('Undo'));
    expect(undo.hint, 'Removes Hall camera at once');
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));

    await tester.tap(find.byKey(const Key('undo')));
    await tester.pump();
    expect(find.text('Removed: Hall camera.'), findsOneWidget);
    expect(said.last, 'Removed: Hall camera.');
    expect(server.devices.values.single['revoked_at'], isNotNull);

    // Back to the list: the removed device is not in it; the screen goes back to normal.
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.text('No paired devices'), findsOneWidget);
    expect(screenOn.last, false);
    expect(bright.last, false);
    semantics.dispose();
  });

  testWidgets('expired: The code expired and New code', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400); // a Pixel: 411 x 914 dp
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    await openPair(tester);
    server.expireAll();
    await seconds(tester, 2);
    expect(find.textContaining('The code expired'), findsOneWidget);
    expect(said.last, PairTexts.expired);
    await tester.tap(find.byKey(const Key('new')));
    await tester.pump();
    expect(find.byKey(const Key('qr')), findsOneWidget);
    expect(find.text('Code is good for 5:00'), findsOneWidget);
    expect(server.pairings.length, 2);
  });

  testWidgets('leaving the screen cancels the code', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400); // a Pixel: 411 x 914 dp
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    await openPair(tester);
    final id = server.pairings.keys.single;
    // The test font is wider than the phone's.
    await tester.ensureVisible(find.text('Cancel'));
    await tester.pump();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(server.pairings[id]!['state'], 'cancelled');
    expect(server.calls, contains('DELETE /devices/pairings/$id'));
    expect(find.text('No paired devices'), findsOneWidget);
  });

  testWidgets('list: name, model, last seen, maps; Rename; Remove after the confirm dialog', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400); // a Pixel: 411 x 914 dp
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    final semantics = tester.ensureSemantics();
    final d = server.addDevice('Hall camera', maps: ['map-1'], lastSeen: '2026-11-30T10:13:00');
    server.addDevice('Old board', revoked: true);
    await tester.pumpWidget(MaterialApp(home: DevicesScreen(env: env(), now: () => t)));
    await tester.pumpAndSettle();
    expect(find.text('Hall camera'), findsOneWidget);
    expect(find.text('Old board'), findsNothing);
    expect(find.text('Last seen 2 minutes ago'), findsOneWidget);
    expect(find.text('Maps: Lakehouse'), findsOneWidget);
    expect(find.bySemanticsLabel('Hall camera. ESP32-P4 fisheye. Last seen 2 minutes ago. Maps: Lakehouse.'), findsOneWidget);
    expect(find.bySemanticsLabel('Remove Hall camera'), findsOneWidget);
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));

    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Kitchen camera');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(d['name'], 'Kitchen camera');
    expect(find.text('Kitchen camera'), findsOneWidget);
    expect(said.last, 'Renamed: Kitchen camera.');

    await tester.tap(find.text('Change maps'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Garage'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(d['map_ids'], ['map-1', 'map-2']);
    expect(said.last, 'Maps saved: Lakehouse, Garage.');

    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(find.text('Remove Kitchen camera?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Remove'));
    await tester.pumpAndSettle();
    expect(d['revoked_at'], isNotNull);
    expect(find.text('No paired devices'), findsOneWidget);
    expect(said.last, 'Removed: Kitchen camera.');
    semantics.dispose();
  });

  testWidgets('a server without pairing: the error is shown and said', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400); // a Pixel: 411 x 914 dp
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: DevicesScreen(env: env(), now: () => t)));
    await tester.pumpAndSettle();
    server.failWith = 503;
    await tester.tap(find.byKey(const Key('pair')));
    await tester.pumpAndSettle();
    expect(find.text('This server cannot pair devices yet.'), findsOneWidget);
    expect(said.last, 'This server cannot pair devices yet.');
    expect(find.text('Try again'), findsOneWidget);
  });

  test('the QR code: alphanumeric, version 3 for the usual hosts', () {
    for (final host in ['PLACEFRAME.LGITECH.NET', '28PALOMAS-RTX3090.TAIL3FA327.TS.NET']) {
      final q = pairingQr('HTTPS://$host/PAIR/K7Q29XHM');
      expect(q.typeNumber, 3, reason: host);
      expect(q.errorCorrectLevel, 0); // M
    }
    expect(pairingQr('https://lower.case/pair/x').typeNumber, greaterThan(0)); // byte mode
  });
}
