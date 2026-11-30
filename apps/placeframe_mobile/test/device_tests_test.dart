import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/device_tests.dart';
import 'package:shared_preferences/shared_preferences.dart';

// What to test (#64): the list for the user's place, a test's steps, and the result sent to the map-updater.
void main() {
  late List<http.Request> sent;

  DeviceTestsClient client() => DeviceTestsClient(
      baseUrl: () => 'https://host/mapper/api',
      token: () async => 'tok',
      client: MockClient((r) async {
        sent.add(r);
        if (r.method == 'POST') return http.Response(jsonEncode({'ok': true}), 200);
        return http.Response(
            jsonEncode({
              'place': r.url.queryParameters['place'],
              'places': ['any', 'fairhills', 'lakehouse'],
              'tests': [
                {
                  'id': 'where-am-i', 'task': 43, 'title': 'Where am I?', 'places': ['any'], 'status': 'open',
                  'steps': ['Start localizing.', 'Tap Where am I?.'], 'expect': 'The phone says the room.',
                },
                {'id': 'poi-add-voice', 'task': 78, 'title': 'Add a point', 'status': 'passed', 'steps': [], 'expect': ''},
              ],
            }),
            200);
      }));

  setUp(() {
    sent = [];
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('the list for the lakehouse, a test, and a Problem result with a note', (tester) async {
    final c = client();
    await tester.pumpWidget(MaterialApp(home: DeviceTestsScreen(client: c)));
    await tester.pumpAndSettle();
    expect(sent.first.url.queryParameters['place'], 'lakehouse');
    expect(sent.first.headers['Authorization'], 'Bearer tok');
    expect(find.text('1 of 2 work items to do here. Work items for other places are not shown.'), findsOneWidget);
    expect(find.text('To do'), findsOneWidget);
    expect(find.text('Done (1). A work item comes back when the agents change it.'), findsOneWidget);

    await tester.tap(find.text('Where am I?'));
    await tester.pumpAndSettle();
    expect(find.text('2. Tap Where am I?.'), findsOneWidget);
    expect(find.text('The phone says the room.'), findsOneWidget);

    await tester.tap(find.text('Problem'));
    await tester.pump();
    expect(find.text('Write what went wrong first.'), findsOneWidget);
    expect(sent.where((r) => r.method == 'POST'), isEmpty);

    await tester.enterText(find.byType(TextField), 'It said the hall');
    await tester.tap(find.text('Problem'));
    await tester.pumpAndSettle();
    final post = sent.singleWhere((r) => r.method == 'POST');
    expect(post.url.toString(), 'https://host/mapper/api/device-tests/where-am-i/result');
    expect(jsonDecode(post.body), containsPair('result', 'problem'));
    expect(jsonDecode(post.body), containsPair('note', 'It said the hall'));
    expect(find.text('Work items'), findsOneWidget); // back on the list, which loads again
    // The result is sent: the work item is done at once (#322), also before the map-updater's list has it.
    expect(find.text('0 of 2 work items to do here. Work items for other places are not shown.'), findsOneWidget);
    expect(find.text('Done (2). A work item comes back when the agents change it.'), findsOneWidget);
    expect(find.text('Result sent'), findsOneWidget);
  });

  testWidgets('the place choice is kept', (tester) async {
    SharedPreferences.setMockInitialValues({placeKey: 'fairhills'});
    await tester.pumpWidget(MaterialApp(home: DeviceTestsScreen(client: client())));
    await tester.pumpAndSettle();
    expect(sent.first.url.queryParameters['place'], 'fairhills');
    expect(find.text('Fairhills'), findsOneWidget);
  });
}
