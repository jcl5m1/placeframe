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
    g.sayQueued = null;
    g.onStarted = null;
    g.isDone = null;
    g.onFinished = (t, s) {
      finished = true;
      finishedStart = s;
    };
  });
  tearDown(() => g.stop(silent: true));

  test('start, next, back, repeat, done: each step is said; the start time comes from the server', () async {
    await g.start(item, client());
    expect(said.single, startsWith('Work item: Where am I?. 2 steps. Expected result: The phone says the room.'));
    expect(said.single, contains('Step 1 of 2. Start localizing.'));
    expect(sent.single.url.path, '/mapper/api/device-tests/where-am-i/start');
    expect(g.started, '2026-11-28T17:00:00+00:00');

    g.next();
    expect(said.last, 'Step 2 of 2. Tap Where am I?. This is the last step. Tap Done when you have finished it.');
    g.back();
    expect(said.last, 'Step 1 of 2. Start localizing. Tap Next step when you have done this.');
    g.repeat();
    expect(said.last, 'Step 1 of 2. Start localizing. Tap Next step when you have done this.');
    g.next();
    g.next(); // Done
    expect(said.last, startsWith('That was the last step. Expected result: The phone says the room.'));
    expect(finished, isTrue);
    expect(finishedStart, '2026-11-28T17:00:00+00:00');
    expect(g.active, isFalse);
  });

  testWidgets('a step the app can see done moves on by itself; the guide\'s own speech does not count', (tester) async {
    {
      final auto = DeviceTest({
        'id': 'loc', 'title': 'Loc', 'expect': 'ok',
        'steps': ['Tap Start localizing.', 'Wait for Position found.', 'Look.'],
        'done': ['localizing', 'certain:true', null],
      });
      await g.start(auto, null);
      expect(said.single, contains('Step 1 of 3. Tap Start localizing. The next step starts by itself'));
      g.observe({'ev': 'certain', 'certain': true}); // not this step's event
      g.observe({'ev': 'localizing'});
      await tester.pump(const Duration(milliseconds: 1400));
      expect(g.step, 0); // waits a moment after the event
      await tester.pump(const Duration(milliseconds: 200));
      expect(g.step, 1);
      g.observe({'ev': 'cue', 'text': 'certain', 'key': TestGuide.cueKey}); // the guide's own speech
      g.observe({'ev': 'certain', 'certain': false});
      await tester.pump(const Duration(seconds: 2));
      expect(g.step, 1);
      g.observe({'ev': 'certain', 'certain': true});
      await tester.pump(const Duration(seconds: 2));
      expect(g.step, 2);
      expect(said.last, 'Step 3 of 3. Look. This is the last step. Tap Done when you have finished it.');
      g.observe({'ev': 'localizing'}); // the last step has no event: nothing happens
      await tester.pump(const Duration(seconds: 2));
      expect(g.step, 2);
    }
  });

  testWidgets('a step that is done already (localization runs from the start, task #304) moves on by itself',
      (tester) async {
    var running = true, certain = false;
    g.isDone = (want) => want == 'localizing' ? running : want == 'certain:true' && certain;
    await g.start(DeviceTest({
      'id': 'loc', 'title': 'Loc', 'expect': 'ok',
      'steps': ['Open the Localize tab.', 'Wait for Position found.', 'Look.'],
      'done': ['localizing', 'certain:true', null],
    }), null);
    await tester.pump(const Duration(seconds: 2));
    expect(g.step, 1); // no 'localizing' event: it was running already
    await tester.pump(const Duration(seconds: 2));
    expect(g.step, 1); // not certain yet: waits for the event
    certain = true;
    g.observe({'ev': 'certain', 'certain': true});
    await tester.pump(const Duration(seconds: 2));
    expect(g.step, 2);
    g.back(); // the user went back on purpose: no skipping
    await tester.pump(const Duration(seconds: 2));
    expect(g.step, 1);
    running = false;
  });

  testWidgets('the next step after a seen event waits for what is being said (task #283)', (tester) async {
    final queued = <String>[];
    g.sayQueued = queued.add;
    await g.start(DeviceTest({
      'id': 'go', 'title': 'Go', 'expect': 'ok',
      'steps': ['Say a destination.', 'Walk.'],
      'done': ['destination', null],
    }), null);
    g.observe({'ev': 'destination', 'label': 'kitchen sink'});
    await tester.pump(const Duration(seconds: 2));
    // Not cut: 'Starting directions to the kitchen sink.' is said first.
    expect(queued.single, startsWith('Step 2 of 2. Walk.'));
    expect(said, hasLength(1));
    g.next(); // a tap: answers the button at once
    expect(said, hasLength(2));
  });

  test('a spoken result: passed, failed (with the phrase as the note), skip; unclear is null', () {
    expect(TestGuide.resultOf('Passed'), 'passed');
    expect(TestGuide.resultOf('it worked fine'), 'passed');
    expect(TestGuide.resultOf('failed, it said the hallway'), 'problem');
    expect(TestGuide.resultOf("no it didn't find me"), 'problem');
    expect(TestGuide.resultOf('skip this one'), 'skipped');
    expect(TestGuide.resultOf('the kitchen'), isNull);
  });

  test('after the last step the guide asks; saying passed sends it and ends the work item', () async {
    final questions = <String>[];
    g.ask = (q) async {
      questions.add(q);
      return ['passed it said the kitchen'];
    };
    final c = client();
    await g.start(item, c);
    g.next();
    await g.finish();
    expect(questions.single, contains('Did it work? Say passed or failed'));
    final body = jsonDecode(sent.last.body) as Map;
    expect((body['result'], body['note']), ('passed', 'passed it said the kitchen'));
    expect(said.last, 'Saved: passed. Thank you.');
    expect(finished, isFalse); // no result page
    expect(g.active, isFalse);
    g.ask = null;
  });

  test('an unclear answer opens the result page; Failed in the bar asks what went wrong', () async {
    g.ask = (q) async => q == 'What went wrong?' ? ['it said the wrong room'] : ['the kitchen'];
    await g.start(item, client());
    await g.finish();
    expect(finished, isTrue);
    finished = false;
    await g.start(item, client());
    await g.endWith('problem');
    final body = jsonDecode(sent.last.body) as Map;
    expect((body['result'], body['note']), ('problem', 'it said the wrong room'));
    expect(said.last, 'Saved: failed. Thank you.');
    expect(finished, isFalse);
    g.ask = null;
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
    expect(find.text('Work item: Where am I?\nStep 1 of 2. Start localizing.'), findsOneWidget);
    await tester.tap(find.text('Next step'));
    await tester.pump();
    expect(find.text('Done'), findsOneWidget);
    await tester.tap(find.text('Stop work item'));
    await tester.pump();
    expect(said.last, 'Work item stopped.');
    expect(find.text('Done'), findsNothing);
  });

  testWidgets('the result after a guided test carries the start time', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: DeviceTestScreen(test: item, client: client(), started: '2026-11-28T17:00:00+00:00', afterGuide: true)));
    expect(find.text('You finished the steps. Did it work as expected?'), findsOneWidget);
    expect(find.text('Start this work item with spoken steps'), findsNothing);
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
