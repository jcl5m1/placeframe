import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/device_tests.dart';
import 'package:placeframe_mobile/test_guide.dart';
import 'package:placeframe_mobile/tests_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

// The first-screen card (#281): does a test need the user now, Start with spoken steps, the running test and Stop;
// and the guide's bar on top of every page (TestGuideFrame).
void main() {
  final g = TestGuide.instance;
  late List<String> said;
  late List<Map<String, dynamic>> tests;

  DeviceTestsClient client() => DeviceTestsClient(
      baseUrl: () => 'https://host/mapper/api',
      token: () async => 'tok',
      client: MockClient((r) async => http.Response(
          jsonEncode(r.url.path.endsWith('/start')
              ? {'ok': true, 'started': '2026-11-29T18:00:00+00:00'}
              : {'place': 'lakehouse', 'places': ['any', 'lakehouse'], 'tests': tests}),
          200)));

  Map<String, dynamic> t(String id, String status, {int minutes = 3, bool walk = true}) => {
        'id': id, 'title': 'Test $id', 'status': status, 'minutes': minutes, 'walk': walk,
        'why': 'Why $id matters.', 'steps': ['First step of $id.', 'Second step.'], 'expect': 'It works.',
      };

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    said = [];
    g.say = said.add;
    g.onStarted = null;
    g.onFinished = null;
  });
  tearDown(() => g.stop(silent: true));

  Future<void> show(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ListView(children: [TestsCard(client: client())]))));
    await tester.pumpAndSettle();
  }

  testWidgets('nothing to do: says so, and that the bench app needs nothing', (tester) async {
    tests = [t('a', 'passed'), t('b', 'problem')];
    await show(tester);
    expect(find.text('Nothing for you to do now'), findsOneWidget);
    expect(find.textContaining('bench app is in front, it runs automatic measurements'), findsOneWidget);
    expect(find.text('Start with spoken steps'), findsNothing);
  });

  testWidgets('tests need you: count, the next one with its time and why, Start speaks it', (tester) async {
    tests = [t('a', 'open', minutes: 1, walk: false), t('b', 'open'), t('c', 'passed')];
    await show(tester);
    expect(find.text('2 work items to do'), findsOneWidget);
    expect(find.text('Next: Test a. About 1 minute, no walking. Why a matters.'), findsOneWidget);
    await tester.tap(find.text('Start with spoken steps'));
    await tester.pumpAndSettle();
    expect(g.test?.id, 'a');
    expect(said.single, startsWith('Test a. Why a matters. Step 1: First step of a.'));
    expect(find.text('Work item running: Test a'), findsOneWidget);
    await tester.tap(find.text('Stop work item'));
    await tester.pumpAndSettle();
    expect(g.active, isFalse);
    expect(find.text('2 work items to do'), findsOneWidget);
  });

  testWidgets('the guide bar sits above any page while a test runs', (tester) async {
    tests = [t('a', 'open')];
    await tester.pumpWidget(MaterialApp(
        builder: (context, child) => TestGuideFrame(child: child),
        home: const Scaffold(body: Text('page'))));
    expect(find.text('Next step'), findsNothing);
    await g.start(DeviceTest(t('a', 'open')), null);
    await tester.pump();
    expect(find.text('Next step'), findsOneWidget);
    expect(find.text('page'), findsOneWidget);
  });

  testWidgets('a result sent leaves the card at once and comes back with a new version (#322)', (tester) async {
    // The map-updater's list still says open (not loaded again yet): the card goes by what the phone sent.
    tests = [t('r1', 'open'), t('r2', 'open')];
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ListView(children: [TestsCard(client: client())]))));
    await tester.pumpAndSettle();
    expect(find.text('2 work items to do'), findsOneWidget);
    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    nav.push(MaterialPageRoute<void>(
        builder: (_) => DeviceTestScreen(test: DeviceTest(t('r1', 'open')), client: client(), afterGuide: true)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Passed'));
    await tester.pumpAndSettle();
    expect(find.text('1 work item to do'), findsOneWidget);
    expect(find.textContaining('Next: Test r2.'), findsOneWidget);
    // The agents change r1 after a fix (a new version): it is to do again.
    tests = [t('r1', 'open')..['version'] = 2, t('r2', 'open')];
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('2 work items to do'), findsOneWidget);
    expect(find.textContaining('Next: Test r1.'), findsOneWidget);
  });
}
