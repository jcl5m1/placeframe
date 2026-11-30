import 'dart:convert';

import 'dart:async';

import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/login_screen.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:shared_preferences/shared_preferences.dart';

// The browser step: answers with [answer] (a code) or never (null).
class FakeAppAuth implements FlutterAppAuth {
  FakeAppAuth(this.answer);
  final Completer<AuthorizationResponse> answer;
  AuthorizationRequest? request;
  @override
  Future<AuthorizationResponse> authorize(AuthorizationRequest request) {
    this.request = request;
    return answer.future;
  }

  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError('${i.memberName}');
}

String jwt(Map<String, dynamic> claims) =>
    'e30.${base64Url.encode(utf8.encode(jsonEncode(claims))).replaceAll('=', '')}.sig';

void main() {
  test('reads a claim from an access token', () {
    expect(Auth.claim(jwt({'preferred_username': 'someone@example.com'}), 'preferred_username'), 'someone@example.com');
    expect(Auth.claim('not-a-token', 'preferred_username'), isNull);
  });

  test('the phone app signs in with the public mobile client, also when the old password client was set', () async {
    SharedPreferences.setMockInitialValues({'clientId': 'placeframe-api', 'serverUrl': 'https://pf.example'});
    final c = await Config.load();
    expect(c.clientId, 'placeframe-mobile');
    expect(c.authorizeUrl, 'https://pf.example/auth/realms/placeframe-dev/protocol/openid-connect/auth');
    expect(c.logoutUrl, 'https://pf.example/auth/realms/placeframe-dev/protocol/openid-connect/logout');
  });

  test('a session is restored from the stored refresh token until it expires', () async {
    final later = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues({'pf_refresh_token': 'rt', 'pf_refresh_expiry': later});
    final a = Auth(await Config.load());
    await a.restore();
    expect(a.loggedIn, isTrue);
    SharedPreferences.setMockInitialValues({'pf_refresh_token': 'rt', 'pf_refresh_expiry': 1});
    final b = Auth(await Config.load());
    await b.restore();
    expect(b.loggedIn, isFalse);
  });

  test('the emulator-test sign-in is not available outside PF_SIM builds', () async {
    SharedPreferences.setMockInitialValues({});
    final a = Auth(await Config.load());
    expect(() => a.simSignIn('sim'), throwsA(isA<AuthException>()));
  });

  group('sign-in (task #301)', () {
    late Map<String, String> tokenForm;
    http.Client server({Duration delay = Duration.zero, int status = 200}) => MockClient((req) async {
          tokenForm = req.bodyFields;
          await Future<void>.delayed(delay);
          if (status != 200) return http.Response('{"error":"invalid_grant","error_description":"Code not valid"}', status);
          return http.Response(
              jsonEncode({
                'access_token': jwt({'preferred_username': 'someone@example.com'}),
                'refresh_token': 'rt',
                'expires_in': 300,
                'refresh_expires_in': 1800,
              }),
              200);
        });

    test('the app exchanges the code itself (PKCE) and tells each step', () async {
      SharedPreferences.setMockInitialValues({});
      final c = await Config.load();
      final answer = Completer<AuthorizationResponse>();
      final a = Auth(c, appAuth: FakeAppAuth(answer), client: server());
      final steps = <SignInStep>[];
      final resumed = StreamController<void>();
      final f = a.signIn('google', onStep: steps.add, resumed: resumed.stream);
      await Future<void>.delayed(Duration.zero);
      resumed.add(null); // the browser sends the user back to the app
      await Future<void>.delayed(Duration.zero);
      answer.complete(const AuthorizationResponse(authorizationCode: 'code1', codeVerifier: 'ver1'));
      await f;
      expect(steps, [SignInStep.browser, SignInStep.returned, SignInStep.exchanging]);
      expect(tokenForm['grant_type'], 'authorization_code');
      expect(tokenForm['code'], 'code1');
      expect(tokenForm['code_verifier'], 'ver1');
      expect(tokenForm['redirect_uri'], Auth.redirectUrl);
      expect(tokenForm['client_id'], 'placeframe-mobile');
      expect(a.loggedIn, isTrue);
      expect(c.username, 'someone@example.com');
    });

    testWidgets('no answer from the browser 30 s after the app is in front again: a clear error', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final c = await Config.load();
      final a = Auth(c, appAuth: FakeAppAuth(Completer()), client: server());
      final resumed = StreamController<void>();
      Object? error;
      unawaited(a.signIn('google', resumed: resumed.stream).catchError((Object e) => error = e));
      await tester.pump(const Duration(minutes: 5)); // the user is on the provider's page: no time limit there
      expect(error, isNull);
      resumed.add(null);
      await tester.pump(const Duration(seconds: 29));
      expect(error, isNull);
      await tester.pump(const Duration(seconds: 2));
      expect(error, isA<AuthException>());
      expect('$error', contains('no answer from the browser'));
    });

    testWidgets('the code exchange has a 30 s limit, and a refused code gives the server\'s reason', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final c = await Config.load();
      final answer = Completer<AuthorizationResponse>()..complete(const AuthorizationResponse(authorizationCode: 'x'));
      final slow = Auth(c, appAuth: FakeAppAuth(answer), client: server(delay: const Duration(minutes: 2)));
      Object? error;
      unawaited(slow.signIn('google').catchError((Object e) => error = e));
      await tester.pump(const Duration(seconds: 31));
      expect('$error', contains('more than 30 s'));
      await tester.pump(const Duration(minutes: 2));
      final refused = Auth(c, appAuth: FakeAppAuth(answer), client: server(status: 400));
      error = null;
      unawaited(refused.signIn('google').catchError((Object e) => error = e));
      for (var i = 0; i < 5 && error == null; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect('$error', 'Sign-in failed (400: Code not valid)');
    });

    test('requests that need a new access token together share one refresh', () async {
      final later = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch;
      SharedPreferences.setMockInitialValues({'pf_refresh_token': 'rt', 'pf_refresh_expiry': later});
      var calls = 0;
      final a = Auth(await Config.load(), client: MockClient((req) async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return http.Response(jsonEncode({'access_token': 'at', 'refresh_token': 'rt2', 'expires_in': 300}), 200);
      }));
      await a.restore();
      final t = await Future.wait([a.token(), a.token(), a.token()]);
      expect(t, ['at', 'at', 'at']);
      expect(calls, 1);
    });

    testWidgets('the sign-in screen shows each step, and on a failure the error with "Try again"', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final c = await Config.load();
      var answer = Completer<AuthorizationResponse>();
      final appAuth = _SwitchingAppAuth(() => answer);
      var loggedIn = false;
      final a = Auth(c, appAuth: appAuth, client: server(delay: const Duration(seconds: 1)));
      await tester.pumpWidget(MaterialApp(home: LoginScreen(config: c, auth: a, onLoggedIn: () => loggedIn = true)));
      await tester.tap(find.text('Sign in with Google'));
      await tester.pump();
      expect(find.text('Finish the sign-in in the browser. Then the app opens again.'), findsOneWidget);
      answer.completeError(FlutterAppAuthUserCancelledException(code: 'x', platformErrorDetails: FlutterAppAuthPlatformErrorDetails()));
      await tester.pump();
      expect(find.text('Sign-in was cancelled'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      answer = Completer();
      await tester.tap(find.text('Try again'));
      await tester.pump();
      answer.complete(const AuthorizationResponse(authorizationCode: 'c', codeVerifier: 'v'));
      await tester.pump();
      expect(find.text('Signing in…'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
      await tester.pump(const Duration(seconds: 2));
      expect(loggedIn, isTrue);
    });
  });
}

class _SwitchingAppAuth extends FakeAppAuth {
  _SwitchingAppAuth(this.next) : super(Completer());
  final Completer<AuthorizationResponse> Function() next;
  @override
  Future<AuthorizationResponse> authorize(AuthorizationRequest request) => next().future;
}
