import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
}
