import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/issue_report.dart';

// 'Report an issue' (#126): the request the map-updater gets (mapper/issues.py), errors, and the form with TalkBack
// labels.
void main() {
  late List<http.Request> sent;
  late int status;

  IssueReporter reporter({String url = 'https://host/mapper/api'}) => IssueReporter(
      baseUrl: () => url,
      token: () async => 'tok',
      client: MockClient((r) async {
        sent.add(r);
        if (status != 200) return http.Response(jsonEncode({'detail': 'too many reports'}), status);
        return http.Response(jsonEncode({'id': '20261119-120000-abcdef', 'area': 'app', 'status': 'new'}), 200);
      }));

  setUp(() {
    sent = [];
    status = 200;
    ClientLog.lines.clear();
    ClientLog.errors.clear();
  });

  test('a report carries text, source, screen, map, version, device, log and screenshot', () async {
    final r = reporter()
      ..screen = 'Localizing'
      ..mapId = 'map-1';
    ClientLog.add('PF: frame ok');
    ClientLog.error('StateError: x');
    final id = await r.send('  Directions stopped  ', screenshot: Uint8List.fromList([1, 2, 3]));
    expect(id, '20261119-120000-abcdef');
    expect(sent.single.url.toString(), 'https://host/mapper/api/issues');
    expect(sent.single.headers['Authorization'], 'Bearer tok');
    final b = jsonDecode(sent.single.body) as Map<String, dynamic>;
    expect(b['text'], 'Directions stopped');
    expect(b['source'], 'app');
    expect(b['page'], 'Localizing');
    expect(b['map_id'], 'map-1');
    expect(b['version'], startsWith('1.0.0'));
    expect((b['client'] as Map)['platform'], isNotEmpty);
    expect(b['errors'], hasLength(1));
    expect((b['log'] as List).last, contains('ERROR StateError'));
    expect(base64Decode(b['screenshot'] as String), [1, 2, 3]);
  });

  test('voice feedback (#127) sends source voice, no screenshot', () async {
    await reporter().send('the voice did not hear me', source: 'voice', screenName: 'Localizing');
    final b = jsonDecode(sent.single.body) as Map<String, dynamic>;
    expect((b['source'], b['page'], b.containsKey('screenshot')), ('voice', 'Localizing', false));
  });

  test('errors are clear and nothing is sent without text or server', () async {
    await expectLater(reporter().send('   '), throwsA(isA<IssueReportException>()));
    await expectLater(reporter(url: '').send('x'), throwsA(isA<IssueReportException>()));
    expect(sent, isEmpty);
    status = 429;
    await expectLater(
        reporter().send('x'), throwsA(predicate((e) => e is IssueReportException && e.message.contains('Too many'))));
  });

  test('the log keeps only the last lines', () {
    for (var i = 0; i < ClientLog.maxLines + 20; i++) {
      ClientLog.add('line $i');
    }
    expect(ClientLog.lines, hasLength(ClientLog.maxLines));
    expect(ClientLog.lines.last, endsWith('line ${ClientLog.maxLines + 19}'));
  });

  testWidgets('the form: labelled field, screenshot choice, send, spoken status', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(
        home: IssueReportScreen(reporter: reporter(), screenName: 'Capture', screenshot: _png)));
    expect(find.bySemanticsLabel(RegExp('What went wrong')), findsOneWidget);
    expect(find.text('Include a screenshot of the screen'), findsOneWidget);
    await tester.tap(find.text('Send report'));
    await tester.pump();
    expect(find.text('Write what went wrong first.'), findsOneWidget);
    expect(sent, isEmpty);
    await tester.enterText(find.byType(TextField), 'The capture did not start');
    await tester.tap(find.text('Include a screenshot of the screen')); // untick: no screenshot
    await tester.pump();
    await tester.tap(find.text('Send report'));
    await tester.pumpAndSettle();
    expect(find.text('Thank you. Your report was sent.'), findsOneWidget);
    final b = jsonDecode(sent.single.body) as Map<String, dynamic>;
    expect((b['page'], b.containsKey('screenshot')), ('Capture', false));
    expect(find.text('Close'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('after sending, the form closes by itself and the app says thank you', (tester) async {
    final spoken = <String>[];
    IssueReporter.speak = spoken.add;
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: nav, home: const Scaffold(body: Text('home'))));
    nav.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => IssueReportScreen(reporter: reporter(), screenName: 'Localize')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'The test should go on by itself');
    await tester.tap(find.text('Send report'));
    await tester.pumpAndSettle();
    expect(find.byType(IssueReportScreen), findsNothing);
    expect(find.text('home'), findsOneWidget);
    expect(find.text(IssueReporter.thanks), findsOneWidget); // the snack bar
    expect(spoken, [IssueReporter.thanks]);
    IssueReporter.speak = (_) {};
  });

  testWidgets('the top bar button has a TalkBack label', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(home: Scaffold(appBar: AppBar(actions: const [ReportIssueButton()]))));
    expect(find.byTooltip('Report an issue'), findsOneWidget);
    // TalkBack reads the tooltip as the button's name.
    expect(tester.getSemantics(find.byType(IconButton)),
        isSemantics(tooltip: 'Report an issue', isButton: true, hasTapAction: true));
    semantics.dispose();
  });
}

// A 1x1 PNG.
final _png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
