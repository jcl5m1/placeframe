import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'auth_test.dart' show FakeAppAuth, jwt;
import 'dart:async';
import 'package:flutter_appauth/flutter_appauth.dart';

// The native token store (TokenStore.kt) as the app sees it.
class FakeVault implements TokenVault {
  String? refresh;
  int refreshExpiryMs = 0;
  String access = 'at1';
  int tokenCalls = 0;
  bool ended = false;
  bool offline = false;
  Map<String, Object?>? lastSet;
  Map<String, Object?>? restored;

  @override
  Future<VaultState> restore({required String tokenUrl, required String clientId, required String user, required String mapperUrl}) async {
    restored = {'tokenUrl': tokenUrl, 'clientId': clientId, 'user': user, 'mapperUrl': mapperUrl};
    return VaultState(signedIn: refresh != null, refreshExpiryMs: refreshExpiryMs);
  }

  @override
  Future<void> set(
      {required String accessToken,
      required int accessExpiryMs,
      required String refreshToken,
      required int refreshExpiryMs,
      required String tokenUrl,
      required String clientId,
      required String user,
      required String mapperUrl}) async {
    refresh = refreshToken;
    this.refreshExpiryMs = refreshExpiryMs;
    lastSet = {'access': accessToken, 'refresh': refreshToken, 'tokenUrl': tokenUrl, 'clientId': clientId, 'user': user, 'mapperUrl': mapperUrl};
  }

  @override
  Future<({String token, int expiryMs, int refreshExpiryMs})> token() async {
    tokenCalls++;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    if (ended) {
      refresh = null;
      throw const SessionEnded();
    }
    if (offline) throw const AuthException('Cannot reach the sign-in server (network)');
    return (token: access, expiryMs: DateTime.now().millisecondsSinceEpoch + 300000, refreshExpiryMs: refreshExpiryMs + 1000);
  }

  @override
  Future<String?> logout() async {
    final r = refresh;
    refresh = null;
    return r;
  }
}

void main() {
  final later = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch;

  test('with the native store, the app does not refresh: it asks the store, and requests together share one answer', () async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.example', 'username': 'ann'});
    final vault = FakeVault()
      ..refresh = 'rt'
      ..refreshExpiryMs = later;
    var posts = 0;
    final a = Auth(await Config.load(), vault: vault, client: MockClient((_) async {
      posts++;
      return http.Response('{}', 500);
    }));
    expect(a.loggedIn, isFalse);
    await a.restore();
    expect(a.loggedIn, isTrue);
    expect(vault.restored, {
      'tokenUrl': 'https://pf.example/auth/realms/placeframe-dev/protocol/openid-connect/token',
      'clientId': 'placeframe-mobile',
      'user': 'ann',
      'mapperUrl': 'https://pf.example/mapper/api',
    });
    expect(await Future.wait([a.token(), a.token(), a.token()]), ['at1', 'at1', 'at1']);
    expect(vault.tokenCalls, 1);
    expect(await a.token(), 'at1'); // the access token is used until it is about to expire
    expect(vault.tokenCalls, 1);
    expect(posts, 0);
  });

  test('a sign-in gives the tokens to the store and keeps no refresh token in the preferences', () async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.example', 'pf_refresh_token': 'old', 'pf_refresh_expiry': 1});
    final c = await Config.load();
    final vault = FakeVault();
    final access = jwt({'preferred_username': 'someone@example.com'});
    final a = Auth(c,
        vault: vault,
        appAuth: FakeAppAuth(Completer()..complete(const AuthorizationResponse(authorizationCode: 'c', codeVerifier: 'v'))),
        client: MockClient((_) async => http.Response(
            jsonEncode({'access_token': access, 'refresh_token': 'rt9', 'expires_in': 300, 'refresh_expires_in': 1800}), 200)));
    await a.restore();
    expect(a.loggedIn, isFalse);
    await a.signIn('google');
    expect(a.loggedIn, isTrue);
    expect(vault.lastSet, {
      'access': access,
      'refresh': 'rt9',
      'tokenUrl': c.tokenUrl,
      'clientId': 'placeframe-mobile',
      'user': 'someone@example.com',
      'mapperUrl': 'https://pf.example/mapper/api',
    });
    final p = await SharedPreferences.getInstance();
    expect(p.getString('pf_refresh_token'), isNull);
    expect(await a.token(), access); // from the sign-in, with no call to the store
    expect(vault.tokenCalls, 0);
  });

  test('an ended session: token() throws "sign in again" and the app is signed out; no connection keeps the session', () async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.example'});
    final vault = FakeVault()
      ..refresh = 'rt'
      ..refreshExpiryMs = later;
    final a = Auth(await Config.load(), vault: vault);
    await a.restore();
    vault.offline = true;
    await expectLater(a.token(), throwsA(isA<AuthException>().having((e) => e.message, 'message', contains('Cannot reach'))));
    expect(a.loggedIn, isTrue);
    vault.offline = false;
    vault.ended = true;
    await expectLater(a.token(), throwsA(isA<AuthException>().having((e) => e.message, 'message', 'Session expired: sign in again')));
    expect(a.loggedIn, isFalse);
    await expectLater(a.token(), throwsA(isA<AuthException>()));
    expect(vault.tokenCalls, 2); // signed out: the store is not asked again
  });

  test('sign-out clears the store and ends the session on the server with the store\'s refresh token', () async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.example'});
    final vault = FakeVault()
      ..refresh = 'rt7'
      ..refreshExpiryMs = later;
    Map<String, String>? form;
    final a = Auth(await Config.load(), vault: vault, client: MockClient((req) async {
      form = req.bodyFields;
      return http.Response('', 204);
    }));
    await a.restore();
    await a.logout();
    expect(a.loggedIn, isFalse);
    expect(vault.refresh, isNull);
    expect(form, {'client_id': 'placeframe-mobile', 'refresh_token': 'rt7'});
  });
}
