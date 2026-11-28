import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/device_tests.dart';
import 'package:placeframe_mobile/test_guide.dart';

// The spoken test guide (#236): what it says, in which order, the bar for TalkBack, and the start and result sent.
void main() {
  final g = TestGuide.instance;
  late List<String> said;
  late List<http.Request> sent;
  String? finishedStart;
  var finished = false;

  final item = DeviceTest({
    'id': 'where-am-i', 'task': 43, 'title': 'Where am I?',
    'steps': ['Start localizing.', 'Tap Where am I?.'], 'expect': 'The phone says the room.',
  });

  DeviceTestsClient client() => DeviceTestsClient(
      baseUrl: () => 'https://host/mapper/api',
      token: () async => 'tok',
      client: MockClient((r) async {
        sent.add(r);
        return http.Response(
            jsonEncode(r.url.path.endsWith('/start') ? {'ok': true, 'started': '2026-11-28T17:00:00+00:00'} : {'ok': true}),
            200);
      }));

  setUp(() {
    said = [];
    sent = [];
    finished = false;
    finishedStart = null;
    g.say = said.add;
    g.onStarted = null;
    g.onFinished = (t, s) {
      finished = true;
      finishedStart = s;
    };
  });
  tearDown(() => g.stop(silent: true));

  test('start, next, back, repeat, done: each step is said; the start time comes from the server', () async {
    await g.start(item, client());
    expect(said.single, startsWith('Test: Where am I?. 2 steps. Expected result: The phone says the room.'));
    expect(said.single, contains('Step 1 of 2. Start localizing.'));
    expect(sent.single.url.path, '/mapper/api/device-tests/where-am-i/start');
    expect(g.started, '2026-11-28T17:00:00+00:00');

    g.next();
    expect(said.last, 'Step 2 of 2. Tap Where am I?. This is the last step. Tap Done when you have finished it.');
    g.back();
    expect(said.last, 'Step 1 of 2. Start localizing.');
    g.repeat();
    expect(said.last, 'Step 1 of 2. Start localizing.');
    g.next();
    g.next(); // Done
    expect(said.last, startsWith('That was the last step. Expected result: The phone says the room.'));
    expect(finished, isTrue);
    expect(finishedStart, '2026-11-28T17:00:00+00:00');
    expect(g.active, isFalse);
  });

  test('the guide works when the server cannot be reached', () async {
    await g.start(item, DeviceTestsClient(
        baseUrl: () => 'https://host/mapper/api', token: () async => 'tok',
        client: MockClient((r) async => http.Response('down', 503))));
    expect(g.active, isTrue);
    expect(g.started, isNull);
  });

  testWidgets('the bar shows the step and has the buttons for TalkBack', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: TestGuideBar())));
    expect(find.text('Next step'), findsNothing); // no test running: no bar
    await g.start(item, null);
    await tester.pump();
    expect(find.text('Test: Where am I?\nStep 1 of 2. Start localizing.'), findsOneWidget);
    await tester.tap(find.text('Next step'));
    await tester.pump();
    expect(find.text('Done'), findsOneWidget);
    await tester.tap(find.text('Stop test'));
    await tester.pump();
    expect(said.last, 'Test stopped.');
    expect(find.text('Done'), findsNothing);
  });

  testWidgets('the result after a guided test carries the start time', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: DeviceTestScreen(test: item, client: client(), started: '2026-11-28T17:00:00+00:00', afterGuide: true)));
    expect(find.text('You finished the steps. Did the test pass?'), findsOneWidget);
    expect(find.text('Start this test with spoken steps'), findsNothing);
    await tester.tap(find.text('Passed'));
    await tester.pumpAndSettle();
    final body = jsonDecode(sent.single.body) as Map;
    expect(body['result'], 'passed');
    expect(body['started'], '2026-11-28T17:00:00+00:00');
  });

  testWidgets('Hear all the steps says the whole test', (tester) async {
    await tester.pumpWidget(MaterialApp(home: DeviceTestScreen(test: item, client: client())));
    await tester.tap(find.text('Hear all the steps'));
    expect(said.single, TestGuide.allSteps(item));
    expect(said.single, endsWith('Step 2 of 2. Tap Where am I?.'));
  });
}
