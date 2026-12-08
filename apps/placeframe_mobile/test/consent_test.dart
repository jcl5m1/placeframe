// Work item #611: the consent confirmations (lib/consent.dart). Navigation safety and upload consent one time each
// calendar day, Always accept (owner 12-07), a new text asks again, Cancel blocks the action, Terms and age 18+ at
// the first sign-in and for a new Terms version, the records for the server (also offline), and the TalkBack labels.
import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:placeframe_mobile/consent.dart';
import 'package:placeframe_mobile/geo.dart';
import 'package:placeframe_mobile/navigate.dart';
import 'package:placeframe_mobile/poi.dart';
import 'package:placeframe_mobile/voice.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'guidance_test.dart' show planJson;

class _Voice extends Voice {
  final spoken = <String>[];
  @override
  Future<bool> speak(String text, String id, {double rate = 1.0}) async {
    spoken.add(text);
    return true;
  }

  @override
  Future<void> stop() async {}
  @override
  Future<void> vibrate(List<int> pattern) async {}
  @override
  Future<Map<String, dynamic>> ttsInfo() async => const {};
  @override
  Future<void> keepScreenOn(bool on) async {}
}

void main() {
  late DateTime t;
  late List<Map<String, dynamic>> sent;
  late bool online;
  late String user;

  Future<ConsentStore> store([Map<String, Object> prefs = const {}]) async {
    SharedPreferences.setMockInitialValues(prefs);
    return ConsentStore(await SharedPreferences.getInstance(),
        user: () => user,
        now: () => t,
        appVersion: '1.0.0+1',
        send: (r) async {
          if (!online) throw Exception('offline');
          sent.add(r);
        });
  }

  setUp(() {
    t = DateTime(2026, 12, 7, 9, 30);
    sent = [];
    online = true;
    user = 'alice';
  });

  group('store', () {
    test('once each calendar day (local time), and again the next day', () async {
      final s = await store();
      const k = ConsentKind.navigationSafety;
      expect(s.needed(k), isTrue);
      await s.accept(k);
      expect(s.needed(k), isFalse);
      t = DateTime(2026, 12, 7, 23, 59);
      expect(s.needed(k), isFalse);
      t = DateTime(2026, 12, 8, 0, 1);
      expect(s.needed(k), isTrue);
      expect(s.needed(ConsentKind.upload), isTrue); // each kind by itself
    });

    test('each account has its own state', () async {
      final s = await store();
      await s.accept(ConsentKind.upload);
      user = 'bob';
      expect(s.needed(ConsentKind.upload), isTrue);
    });

    test('Always accept: never asked again; Settings turns it off; a new text asks again', () async {
      final s = await store();
      const k = ConsentKind.upload;
      await s.accept(k, always: true);
      t = t.add(const Duration(days: 30));
      expect(s.needed(k), isFalse);
      await s.turnOffAlways(k);
      expect(s.needed(k), isTrue);
      expect(sent.map((r) => r['kind']), ['upload_always', 'upload_always_off']);
    });

    test('Always for an older text version: asked again, and the dialog says the text changed', () async {
      final s = await store({'consent.alice.navigation_safety.always': '2020-01-01'});
      expect(s.always(ConsentKind.navigationSafety), isFalse);
      expect(s.alwaysForOlderText(ConsentKind.navigationSafety), isTrue);
      expect(s.needed(ConsentKind.navigationSafety), isTrue);
    });

    test('a day accepted with an older text version: asked again', () async {
      final s = await store({'consent.alice.navigation_safety.day': '2026-12-07 2020-01-01'});
      expect(s.needed(ConsentKind.navigationSafety), isTrue);
    });

    test('the record for the server: kind, versions, time, local day, app version', () async {
      final s = await store();
      await s.accept(ConsentKind.upload, details: {'contribute': true, 'wifi_only': true});
      await s.flush();
      final r = sent.single;
      expect(r['kind'], 'upload');
      expect(r['terms_version'], termsVersion);
      expect(r['text_version'], ConsentKind.upload.textVersion);
      expect(r['accepted_at'], t.toUtc().toIso8601String());
      expect(r['local_day'], '2026-12-07');
      expect(r['app_version'], '1.0.0+1');
      expect(r['contribute'], isTrue);
      expect(r['id'], matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
      expect(r.containsKey('account'), isFalse);
      expect(s.pending, isEmpty);
    });

    test('the Insta360 SDK records (#516, #699): insta360_sdk on Agree, insta360_sdk_off on withdrawal', () async {
      final s = await store();
      await s.insta360Sdk(true);
      await s.insta360Sdk(false);
      await s.flush();
      expect(sent.map((r) => r['kind']), ['insta360_sdk', 'insta360_sdk_off']);
      expect(sent.map((r) => r['text_version']).toSet(), {Insta360SdkConsent.textVersion});
      expect(s.pending, isEmpty);
    });

    test('offline: kept on the phone, not asked twice, sent later in order', () async {
      online = false;
      final s = await store();
      await s.accept(ConsentKind.navigationSafety);
      await s.acceptTerms();
      await s.flush();
      expect(sent, isEmpty);
      expect(s.pending.length, 2);
      expect(s.needed(ConsentKind.navigationSafety), isFalse);
      online = true;
      await s.flush();
      expect(sent.map((r) => r['kind']), ['navigation_safety', 'terms']);
      expect(sent[1]['age_confirmed'], isTrue);
      expect(s.pending, isEmpty);
    });

    test("another account's records wait for that account", () async {
      online = false;
      final s = await store();
      await s.accept(ConsentKind.upload);
      online = true;
      user = 'bob';
      await s.flush();
      expect(sent, isEmpty);
      user = 'alice';
      await s.flush();
      expect(sent.length, 1);
    });

    test('Terms: accepted for this version; a new version asks again', () async {
      final s = await store();
      expect(s.termsAccepted, isFalse);
      await s.acceptTerms();
      expect(s.termsAccepted, isTrue);
      final old = await store({'consent.alice.terms.version': '2020-01-01'});
      expect(old.termsAccepted, isFalse);
      expect(old.termsChanged, isTrue);
    });
  });

  test('spoken answers', () {
    expect(parseConsentAnswer(['I understand']), ConsentAnswer.accept);
    expect(parseConsentAnswer(['okay']), ConsentAnswer.accept);
    expect(parseConsentAnswer(['cancel']), ConsentAnswer.cancel);
    expect(parseConsentAnswer(['no thanks']), ConsentAnswer.cancel);
    expect(parseConsentAnswer(['I do not understand']), isNull);
    expect(parseConsentAnswer(["I don't understand"]), isNull);
    expect(parseConsentAnswer(['always accept']), ConsentAnswer.always);
    expect(parseConsentAnswer(['always accept'], allowAlways: false), isNull);
    expect(parseConsentAnswer(['hello']), isNull);
  });

  group('dialogs', () {
    // A button that opens the check and shows its result.
    Future<List<bool>> host(WidgetTester tester, Future<bool> Function(BuildContext) check,
        {bool screenReader = false}) async {
      final results = <bool>[];
      await tester.pumpWidget(MaterialApp(
          builder: (context, child) =>
              MediaQuery(data: MediaQuery.of(context).copyWith(accessibleNavigation: screenReader), child: child!),
          home: Builder(
              builder: (context) => Scaffold(
                  body: Center(
                      child: TextButton(
                          onPressed: () async => results.add(await check(context)), child: const Text('go')))))));
      return results;
    }

    Future<void> open(WidgetTester tester) async {
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
    }

    testWidgets('navigation safety: shown, I understand goes on; not shown again the same day; the next day again',
        (tester) async {
      final s = await store();
      final said = <String>[];
      final gate = ConsentGate(store: s, say: said.add);
      final results = await host(tester, gate.navigationSafety);
      await open(tester);
      expect(find.text(ConsentText.navigationTitle), findsOneWidget);
      for (final l in ConsentText.navigationLines) {
        expect(find.text(l), findsOneWidget);
      }
      expect(said.single, contains('It is not a safety device.')); // the app's voice says it
      await tester.tap(find.text(ConsentText.accept));
      await tester.pumpAndSettle();
      expect(results, [true]);
      await open(tester);
      expect(find.text(ConsentText.navigationTitle), findsNothing);
      expect(results, [true, true]);
      t = t.add(const Duration(days: 1));
      await open(tester);
      expect(find.text(ConsentText.navigationTitle), findsOneWidget);
    });

    testWidgets('Cancel blocks the action and asks again next time; Back is Cancel', (tester) async {
      final s = await store();
      final said = <String>[];
      final results = await host(tester, ConsentGate(store: s, say: said.add).navigationSafety);
      await open(tester);
      await tester.tap(find.text(ConsentText.cancel));
      await tester.pumpAndSettle();
      expect(results, [false]);
      expect(said.last, ConsentText.navigationCancelled);
      expect(s.needed(ConsentKind.navigationSafety), isTrue);
      await open(tester);
      expect(find.text(ConsentText.navigationTitle), findsOneWidget);
      await tester.binding.handlePopRoute(); // the Back button
      await tester.pumpAndSettle();
      expect(results, [false, false]);
      expect(sent, isEmpty);
    });

    testWidgets('Always accept: a separate button; never asked again; Settings turns it off', (tester) async {
      final s = await store();
      final results = await host(tester, ConsentGate(store: s).navigationSafety);
      await open(tester);
      expect(find.text(ConsentText.always), findsOneWidget);
      await tester.tap(find.text(ConsentText.always));
      await tester.pumpAndSettle();
      expect(results, [true]);
      t = t.add(const Duration(days: 3));
      await open(tester);
      expect(find.text(ConsentText.navigationTitle), findsNothing);
      expect(results, [true, true]);

      await tester.pumpWidget(MaterialApp(home: Scaffold(body: ConsentSettings(store: s))));
      final sw = find.byKey(const Key('always-navigation'));
      expect(tester.widget<SwitchListTile>(sw).value, isTrue);
      expect(tester.widget<SwitchListTile>(find.byKey(const Key('always-upload'))).onChanged, isNull); // off: only from the dialog
      await tester.tap(sw);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(sw).value, isFalse);
      expect(s.needed(ConsentKind.navigationSafety), isTrue);
      await s.flush();
      expect(sent.map((r) => r['kind']), ['navigation_safety_always', 'navigation_safety_always_off']);
    });

    testWidgets('Insta360 SDK: Agree and Not now, no Always button, the two privacy links, the voice answers',
        (tester) async {
      final opened = <String>[];
      final said = <String>[];
      final results = await host(
          tester,
          (c) => Insta360SdkConsent.ask(c, say: said.add, openLink: (url) async {
                opened.add(url);
                return true;
              }));
      await open(tester);
      expect(find.text(Insta360SdkConsent.title), findsOneWidget);
      for (final l in Insta360SdkConsent.lines) {
        expect(find.text(l), findsOneWidget);
      }
      expect(find.text(ConsentText.always), findsNothing);
      expect(said.single, contains('Insta360 Camera SDK'));
      expect(said.single, endsWith('Buttons: Agree. Not now.'));
      for (final l in ['Open the Placeframe Privacy Policy', 'Open the Insta360 Privacy Policy']) {
        await tester.ensureVisible(find.text(l));
        await tester.tap(find.text(l));
      }
      await tester.pumpAndSettle();
      expect(opened, [privacyUrl, Insta360SdkConsent.insta360PrivacyUrl]);
      await tester.ensureVisible(find.text(Insta360SdkConsent.notNow));
      await tester.tap(find.text(Insta360SdkConsent.notNow));
      await tester.pumpAndSettle();
      expect(results, [false]);
      await open(tester);
      await tester.ensureVisible(find.text(Insta360SdkConsent.agree));
      await tester.tap(find.text(Insta360SdkConsent.agree));
      await tester.pumpAndSettle();
      expect(results, [false, true]);
      expect(parseConsentAnswer(['agree'], allowAlways: false), ConsentAnswer.accept);
      expect(parseConsentAnswer(['not now'], allowAlways: false), ConsentAnswer.cancel);
      expect(sent, isEmpty); // not a server record
    });

    testWidgets('Insta360 SDK in Settings: shown only in a build with the SDK; off withdraws the consent',
        (tester) async {
      final s = await store();
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: ConsentSettings(store: s, sdkConsent: () async => null))));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('insta360-sdk-consent')), findsNothing);

      var given = true;
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: ConsentSettings(
                  key: UniqueKey(), store: s, sdkConsent: () async => given, withdrawSdk: () async => given = false))));
      await tester.pumpAndSettle();
      final sw = find.byKey(const Key('insta360-sdk-consent'));
      expect(tester.widget<SwitchListTile>(sw).value, isTrue);
      await tester.tap(sw);
      await tester.pumpAndSettle();
      expect(given, isFalse);
      expect(tester.widget<SwitchListTile>(sw).value, isFalse);
      expect(tester.widget<SwitchListTile>(sw).onChanged, isNull); // on again only from the dialog
      await tester.runAsync(s.flush);
      expect(sent.map((r) => r['kind']), ['insta360_sdk_off']); // the withdrawal goes to the server for the audit
    });

    testWidgets('a changed text after Always: asked again, says that the text changed, with the Always button',
        (tester) async {
      final s = await store({'consent.alice.upload.always': '2020-01-01'});
      await host(tester, (c) => ConsentGate(store: s).upload(c));
      await open(tester);
      expect(find.text(ConsentText.textChanged), findsOneWidget);
      expect(find.text(ConsentText.always), findsOneWidget);
    });

    testWidgets('semantics: the title is a header that names the route; buttons labelled, 64 dp or more',
        (tester) async {
      final handle = tester.ensureSemantics();
      final s = await store();
      await host(tester, ConsentGate(store: s).navigationSafety, screenReader: true);
      await open(tester);
      final title = tester.getSemantics(find.text(ConsentText.navigationTitle));
      expect(title.flagsCollection.isHeader, isTrue);
      expect(title.flagsCollection.namesRoute, isTrue);
      for (final (key, label) in [
        (const Key('consent-accept'), ConsentText.accept),
        (const Key('consent-cancel'), ConsentText.cancel),
        (const Key('consent-always'), ConsentText.always),
      ]) {
        expect(find.bySemanticsLabel(label), findsOneWidget);
        expect(tester.getSize(find.byKey(key)).height, greaterThanOrEqualTo(64));
        expect(tester.getSemantics(find.byKey(key)).flagsCollection.isButton, isTrue);
      }
      // Not pre-selected: nothing is chosen until a button is pressed.
      expect(s.needed(ConsentKind.navigationSafety), isTrue);
      handle.dispose();
    });

    testWidgets('a screen reader on: the app does not speak over it', (tester) async {
      final s = await store();
      final said = <String>[];
      var asked = 0;
      await host(tester,
          ConsentGate(store: s, say: said.add, ask: (_) async {
            asked++;
            return null;
          }).navigationSafety,
          screenReader: true);
      await open(tester);
      expect(said, isEmpty);
      expect(asked, 0);
    });

    testWidgets('by voice: "I understand" accepts; not clear two times: the dialog stays open, no time limit',
        (tester) async {
      final s = await store();
      final answers = [
        ['I understand']
      ];
      final questions = <String>[];
      final results = await host(
          tester,
          ConsentGate(store: s, ask: (q) async {
            questions.add(q);
            return answers.isEmpty ? ['banana'] : answers.removeAt(0);
          }).navigationSafety);
      await open(tester);
      expect(results, [true]);
      expect(questions.single, startsWith(ConsentText.navigationTitle));
      expect(questions.single, endsWith(ConsentText.voicePrompt));

      t = t.add(const Duration(days: 1));
      await open(tester);
      expect(questions.length, 3); // asked, then the short prompt once more
      expect(questions.last, ConsentText.voicePrompt);
      await tester.pump(const Duration(minutes: 10));
      expect(find.text(ConsentText.navigationTitle), findsOneWidget);
      await tester.tap(find.text(ConsentText.accept));
      await tester.pumpAndSettle();
      expect(results, [true, true]);
    });

    testWidgets('by voice: "cancel" blocks', (tester) async {
      final s = await store();
      final results = await host(tester, ConsentGate(store: s, ask: (_) async => ['cancel']).navigationSafety);
      await open(tester);
      expect(results, [false]);
    });

    testWidgets('upload consent: the texts, Wi-Fi only, the contribute switch state; recorded with it', (tester) async {
      final s = await store();
      final gate = ConsentGate(store: s, contributeDefault: () async => true);
      final results = await host(tester, (c) => gate.upload(c));
      await open(tester);
      expect(find.text(ConsentText.uploadTitle), findsOneWidget);
      for (final l in ConsentText.uploadLines) {
        expect(find.text(l), findsOneWidget);
      }
      expect(find.text(ConsentText.wifiOnly), findsOneWidget);
      expect(find.text(ConsentText.contribute(true)), findsOneWidget);
      await tester.tap(find.text(ConsentText.accept));
      await tester.pumpAndSettle();
      expect(results, [true]);
      await open(tester);
      expect(find.text(ConsentText.uploadTitle), findsNothing); // the first upload of the day only
      await s.flush();
      expect(sent.single['kind'], 'upload');
      expect(sent.single['contribute'], isTrue);
      expect(sent.single['wifi_only'], isTrue);
    });

    testWidgets('upload consent: contribute state not known; mobile data said; Cancel blocks', (tester) async {
      final s = await store();
      final gate = ConsentGate(store: s, contributeDefault: () => Future.error('offline'));
      final results = await host(tester, (c) => gate.upload(c, wifiOnly: false));
      await open(tester);
      expect(find.text(ConsentText.contribute(null)), findsOneWidget);
      expect(find.text(ConsentText.mobileDataToo), findsOneWidget);
      await tester.tap(find.text(ConsentText.cancel));
      await tester.pumpAndSettle();
      expect(results, [false]);
      expect(s.needed(ConsentKind.upload), isTrue);
    });
  });

  group('Terms and age', () {
    testWidgets('both boxes are needed; Accept records the version; links open or are copied', (tester) async {
      tester.view.physicalSize = const Size(1080, 2400); // a Pixel: 411 x 914 dp
      tester.view.devicePixelRatio = 2.625;
      addTearDown(tester.view.reset);
      final s = await store();
      var accepted = 0, signedOut = 0;
      final opened = <String>[];
      await tester.pumpWidget(MaterialApp(
          home: TermsScreen(
              store: s,
              onAccepted: () => accepted++,
              onSignOut: () => signedOut++,
              openLink: (url) async {
                opened.add(url);
                return true;
              })));
      final accept = find.byKey(const Key('terms-accept'));
      expect(tester.getSemantics(accept).flagsCollection.isEnabled, Tristate.isFalse);
      expect(find.text('Accept and continue'), findsOneWidget);
      await tester.tap(find.text('I accept the Terms of Service and the Privacy Policy'));
      await tester.pump();
      await tester.tap(find.text('Accept and continue'));
      await tester.pump();
      expect(accepted, 0); // the age box is not selected
      await tester.tap(find.text('I am 18 years or older'));
      await tester.pump();
      await tester.tap(find.text('Open the Terms of Service'));
      await tester.tap(find.text('Open the Privacy Policy'));
      expect(opened, [termsUrl, privacyUrl]);
      await tester.tap(find.text('Accept and continue'));
      await tester.pumpAndSettle();
      expect(accepted, 1);
      expect(s.termsAccepted, isTrue);
      await s.flush();
      expect(sent.single['kind'], 'terms');
      expect(sent.single['age_confirmed'], isTrue);
      expect(sent.single['terms_version'], termsVersion);
      await tester.tap(find.text('Sign out'));
      expect(signedOut, 1);
    });

    testWidgets('a new Terms version: the screen says the Terms changed', (tester) async {
      final s = await store({'consent.alice.terms.version': '2020-01-01'});
      await tester.pumpWidget(
          MaterialApp(home: TermsScreen(store: s, onAccepted: () {}, onSignOut: () {}, openLink: (_) async => false)));
      expect(find.text('The Terms changed. Please read them and accept again.'), findsOneWidget);
      expect(find.text(ConsentText.always), findsNothing); // no Always for the Terms
    });
  });

  group('directions', () {
    Future<(NavigationController, _Voice)> nav() async {
      SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.invalid'});
      final config = await Config.load();
      PoiStore.defaultStorage = MemoryPoiStorage();
      final v = _Voice();
      final n = NavigationController(api: PlaceframeApi(config, Auth(config)), config: config, voice: v);
      n.setPlan('consent-${DateTime.now().microsecondsSinceEpoch}', planJson());
      for (var t = 0.0; t < 1; t += 0.2) {
        n.onPose(t, const Pose([0, 0, 0, 1], [2, 0, 0]), true);
      }
      n.onTracked(1, probability: 0.99, sigmaM: 0.1, frameAgreed: true, odomFromMap: Pose.identity);
      n.onPose(1.2, const Pose([0, 0, 0, 1], [2, 0, 0]), true);
      return (n, v);
    }

    test('a refused confirmation: no directions, nothing said about starting', () async {
      final (n, v) = await nav();
      var asked = 0;
      n.beforeDirections = () async {
        asked++;
        return false;
      };
      await n.go(n.destinations().firstWhere((d) => d.name == 'kitchen'));
      expect(asked, 1);
      expect(n.destination, isNull);
      expect(v.spoken.where((s) => s.contains('Starting directions')), isEmpty);
    });

    test('an accepted confirmation: directions start', () async {
      final (n, v) = await nav();
      n.beforeDirections = () async => true;
      unawaited(n.go(n.destinations().firstWhere((d) => d.name == 'kitchen')));
      await Future<void>.delayed(Duration.zero);
      expect(n.destination?.label, 'kitchen');
    });
  });
}
