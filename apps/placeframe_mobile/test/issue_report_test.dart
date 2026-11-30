import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/issue_report.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
        if (status == 429) {
          return http.Response(jsonEncode({'detail': 'Please wait 20 s, then send your report again.'}), 429,
              headers: {'retry-after': '20'});
        }
        if (status != 200) return http.Response(jsonEncode({'detail': 'down'}), status);
        return http.Response(jsonEncode({'id': '20261119-120000-abcdef', 'area': 'app', 'status': 'new'}), 200);
      }));

  setUp(() {
    sent = [];
    status = 200;
    ClientLog.lines.clear();
    ClientLog.errors.clear();
    SharedPreferences.setMockInitialValues({});
    IssueReporter.notBefore = DateTime.fromMillisecondsSinceEpoch(0);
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
    // The server's text and its Retry-After (mapper/issues.py: one report per 30 s).
    await expectLater(
        reporter().send('x'),
        throwsA(predicate((e) =>
            e is IssueReportException && e.message.startsWith('Please wait 20 s') && e.retryAfter!.inSeconds == 20)));
    expect(IssueReporter.notBefore.isAfter(DateTime.now().add(const Duration(seconds: 18))), isTrue);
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

  // The form in a navigator, as the app opens it.
  Future<GlobalKey<NavigatorState>> open(WidgetTester tester, IssueReportScreen form) async {
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: nav, home: const Scaffold(body: Text('home'))));
    nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => form));
    await tester.pumpAndSettle();
    return nav;
  }

  testWidgets('not sent (429 or no network): kept on the phone, sent later by the outbox', (tester) async {
    final spoken = <String>[];
    IssueReporter.speak = spoken.add;
    final outbox = ReportOutbox(reporter: () => null);
    status = 429;
    await open(tester, IssueReportScreen(reporter: reporter(), screenName: 'Localize', outbox: outbox));
    await tester.enterText(find.byType(TextField), 'The map is wrong');
    await tester.tap(find.text('Send report'));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    final kept = await tester.runAsync(() => outbox.pending.all());
    expect(kept!.map((p) => (p.text, p.source, p.screen)), [('The map is wrong', 'app', 'Localize')]);
    expect(outbox.scheduled, isTrue);
    expect(spoken, ['Your report is saved on the phone and will be sent later.']);
    expect(find.byType(IssueReportScreen), findsNothing);
    outbox.cancel();
    IssueReporter.speak = (_) {};
  });

  group('microphone first (#317)', () {
    late List<String> asked;
    late List<String> answer;
    Future<List<String>> listen(String q) async {
      asked.add(q);
      return answer;
    }

    setUp(() {
      asked = [];
      answer = ['the arrival came too late'];
    });

    testWidgets('asks, listens and sends by itself when the speech ends', (tester) async {
      await open(tester, IssueReportScreen(reporter: reporter(), screenName: 'Localize', micFirst: true, listen: listen));
      expect(asked, ['What is the problem?']);
      expect(find.text('the arrival came too late'), findsOneWidget); // in the text field
      expect(find.textContaining('Sending in 5 seconds'), findsOneWidget);
      expect(find.text('Edit'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(sent, isEmpty);
      await tester.pump(IssueReportScreen.autoSendDelay);
      await tester.pumpAndSettle();
      final b = jsonDecode(sent.single.body) as Map<String, dynamic>;
      expect((b['text'], b['source']), ('the arrival came too late', 'app'));
      expect(find.byType(IssueReportScreen), findsNothing);
    });

    testWidgets('Edit stops the sending; the text can be changed and sent', (tester) async {
      await open(tester, IssueReportScreen(reporter: reporter(), micFirst: true, listen: listen));
      await tester.tap(find.text('Edit'));
      await tester.pump(IssueReportScreen.autoSendDelay * 2);
      expect(sent, isEmpty);
      await tester.enterText(find.byType(TextField), 'the arrival came 2 s too late');
      await tester.tap(find.text('Send report'));
      await tester.pumpAndSettle();
      expect((jsonDecode(sent.single.body) as Map)['text'], 'the arrival came 2 s too late');
    });

    testWidgets('Cancel closes the form; nothing is sent', (tester) async {
      await open(tester, IssueReportScreen(reporter: reporter(), micFirst: true, listen: listen));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.pump(IssueReportScreen.autoSendDelay * 2);
      expect(find.byType(IssueReportScreen), findsNothing);
      expect(sent, isEmpty);
    });

    testWidgets("nothing heard, or only 'feedback': nothing is sent, the form stays", (tester) async {
      for (final a in [<String>[], ['feedback']]) {
        answer = a;
        await open(tester, IssueReportScreen(reporter: reporter(), micFirst: true, listen: listen));
        expect(find.textContaining('Nothing was heard'), findsOneWidget);
        await tester.pump(IssueReportScreen.autoSendDelay * 2);
        expect(sent, isEmpty);
        expect(find.byType(IssueReportScreen), findsOneWidget);
        expect(find.text('Speak'), findsOneWidget);
      }
    });

    testWidgets("only trigger words ('feedback feedback', 'report'): asks again; nothing sent (#338)", (tester) async {
      for (final a in [['feedback feedback'], ['report'], ['feedback', 'feedback feedback']]) {
        answer = a;
        asked.clear();
        await open(tester, IssueReportScreen(reporter: reporter(), micFirst: true, listen: listen));
        expect(asked, ['What is the problem?', 'What is the problem?'], reason: '$a');
        expect(find.textContaining('Nothing was heard'), findsOneWidget);
        await tester.pump(IssueReportScreen.autoSendDelay * 2);
        expect(sent, isEmpty);
      }
    });

    testWidgets("only 'feedback' first, then a real answer: that answer is sent (#338)", (tester) async {
      final answers = [
        ['feedback'],
        ['feedback the map is wrong']
      ];
      Future<List<String>> listen2(String q) async {
        asked.add(q);
        return answers.removeAt(0);
      }

      await open(tester, IssueReportScreen(reporter: reporter(), micFirst: true, listen: listen2));
      expect(asked, ['What is the problem?', 'What is the problem?']);
      await tester.pump(IssueReportScreen.autoSendDelay);
      await tester.pumpAndSettle();
      expect((jsonDecode(sent.single.body) as Map)['text'], 'the map is wrong');
    });

    testWidgets("typed 'feedback' alone: Send report does not send", (tester) async {
      await open(tester, IssueReportScreen(reporter: reporter()));
      await tester.enterText(find.byType(TextField), 'feedback');
      await tester.tap(find.text('Send report'));
      await tester.pumpAndSettle();
      expect(sent, isEmpty);
      expect(find.text('Write what went wrong first.'), findsOneWidget);
    });

    testWidgets('switch off: no microphone at the start, Speak fills the text without sending', (tester) async {
      await open(tester, IssueReportScreen(reporter: reporter(), listen: listen));
      expect(asked, isEmpty);
      await tester.tap(find.text('Speak'));
      await tester.pumpAndSettle();
      expect(find.text('the arrival came too late'), findsOneWidget);
      await tester.pump(IssueReportScreen.autoSendDelay * 2);
      expect(sent, isEmpty);
    });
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
