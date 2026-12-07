// Work item #611: the daily upload consent on Import from camera. Start import asks it before the copy; Cancel
// starts nothing; the contribute switch state shows on the screen, also when Always accept is on.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/camera_import.dart';
import 'package:placeframe_mobile/consent.dart';
import 'package:placeframe_mobile/import_queue.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'import_queue_fake.dart';

final now = DateTime(2026, 12, 7, 16, 0);
int at(int day, int hour, int minute) => DateTime(2026, 12, day, hour, minute).millisecondsSinceEpoch;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeTransfer fake;
  late ImportQueue queue;
  late ConsentStore store;
  late List<Map<String, dynamic>> sent;

  setUp(() async {
    fake = FakeTransfer();
    fake.rec('VID_20261207_140500_00_003.insv', at(7, 14, 5), size: 6 << 30);
    fake.serverCheckBody = jsonEncode([]);
    sent = [];
  });

  Future<void> open(WidgetTester tester, {Map<String, Object> prefs = const {}, bool? contribute = false}) async {
    SharedPreferences.setMockInitialValues(prefs);
    store = ConsentStore(await SharedPreferences.getInstance(),
        user: () => 'ann', now: () => now, send: (r) async => sent.add(r));
    final gate = ConsentGate(store: store, contributeDefault: () async => contribute);
    queue = fake.queue();
    await queue.start();
    addTearDown(queue.dispose);
    tester.view.physicalSize = const Size(1080, 12000);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
        home: ImportScreen(
            env: ImportEnv(
                camera: CameraImport(queue),
                say: (_, _) {},
                sayAndWait: (_, _) async {},
                server: () => 'https://pf.test/mapper/api',
                user: () => 'ann',
                maps: () async => [],
                testCamera: true,
                confirmUpload: (context, {required wifiOnly}) => gate.upload(context, wifiOnly: wifiOnly),
                contributeDefault: () async => contribute,
                now: () => now))));
    await tester.pumpAndSettle();
  }

  testWidgets('Start import asks the upload consent; Cancel starts nothing', (tester) async {
    await open(tester);
    expect(find.byKey(const Key('contribute-state')), findsOneWidget);
    expect(find.text(ConsentText.contribute(false)), findsOneWidget);
    await tester.tap(find.text('Start import'));
    await tester.pumpAndSettle();
    expect(find.text(ConsentText.uploadTitle), findsOneWidget);
    expect(find.text(ConsentText.wifiOnly), findsOneWidget);
    await tester.tap(find.text(ConsentText.cancel));
    await tester.pumpAndSettle();
    expect(fake.lastEnqueueCamera, isNull);
    expect(store.needed(ConsentKind.upload), isTrue);
  });

  testWidgets('I understand: the copy starts; the second import of the day is not asked', (tester) async {
    await open(tester);
    await tester.tap(find.text('Start import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(ConsentText.accept));
    await tester.pumpAndSettle();
    expect(fake.lastEnqueueCamera, isNotNull);
    expect(store.acceptedToday(ConsentKind.upload), isTrue);
    await store.flush();
    expect(sent.single['kind'], 'upload');
    expect(sent.single['contribute'], isFalse);
  });

  testWidgets('Always accept on: no dialog, the contribute switch state still shows', (tester) async {
    await open(tester,
        prefs: {'consent.ann.upload.always': ConsentKind.upload.textVersion}, contribute: true);
    expect(find.text(ConsentText.contribute(true)), findsOneWidget);
    await tester.tap(find.text('Start import'));
    await tester.pumpAndSettle();
    expect(find.text(ConsentText.uploadTitle), findsNothing);
    expect(fake.lastEnqueueCamera, isNotNull);
  });
}
