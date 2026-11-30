import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'config.dart';
import 'sim.dart';

// Sign-in with Google or Apple through Keycloak: the authorization code flow with PKCE in the system browser
// (flutter_appauth), public client placeframe-mobile, back to the app at org.outernet.placeframe:/oauth2redirect.
// kc_idp_hint skips Keycloak's own page and opens the provider directly. People have no Placeframe passwords.
// The refresh token is kept on the device (app-private preferences), so the app stays signed in between runs; the
// access token is renewed with it when it is about to expire. Sign-out ends the Keycloak session.
class Auth {
  Auth(this.config, {FlutterAppAuth? appAuth, http.Client? client})
      : _appAuth = appAuth ?? const FlutterAppAuth(),
        _http = client ?? http.Client();

  static const redirectUrl = 'org.outernet.placeframe:/oauth2redirect';
  static const _refreshKey = 'pf_refresh_token', _refreshExpiryKey = 'pf_refresh_expiry';

  final Config config;
  final FlutterAppAuth _appAuth;
  final http.Client _http;
  String? _accessToken;
  String? _refreshToken;
  DateTime _accessExpiry = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _refreshExpiry = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void>? _refreshing;

  bool get loggedIn => _refreshToken != null && DateTime.now().isBefore(_refreshExpiry);

  // The session of the last run, if its refresh token is still valid.
  Future<void> restore() async {
    final p = await SharedPreferences.getInstance();
    final rt = p.getString(_refreshKey);
    final exp = p.getInt(_refreshExpiryKey) ?? 0;
    if (rt != null && DateTime.now().millisecondsSinceEpoch < exp) {
      _refreshToken = rt;
      _refreshExpiry = DateTime.fromMillisecondsSinceEpoch(exp);
    }
  }

  // idp: 'google' or 'apple' (Keycloak's provider alias).
  // Two steps (task #301), so the screen can tell the user what happens: the provider's login in the browser
  // (authorize), then "Signing in…" while this app exchanges the code for tokens (here, with a time limit). onStep
  // tells the caller each step. resumed: an event each time the app comes to the front again; when the app is in
  // front and the browser has not given an answer after [limit], the sign-in fails with a clear message (the user
  // can try again) and does not wait for ever.
  Future<void> signIn(String idp,
      {void Function(SignInStep step)? onStep, Stream<void>? resumed, Duration limit = const Duration(seconds: 30)}) async {
    onStep?.call(SignInStep.browser);
    final AuthorizationResponse r;
    try {
      r = await _authorize(idp, onStep, resumed, limit);
    } on FlutterAppAuthUserCancelledException {
      throw const AuthException('Sign-in was cancelled');
    } on FlutterAppAuthPlatformException catch (e) {
      throw AuthException('Sign-in failed: ${e.platformErrorDetails.errorDescription ?? e.message}');
    }
    final code = r.authorizationCode;
    if (code == null) throw const AuthException('Sign-in failed: the provider sent no code');
    onStep?.call(SignInStep.exchanging);
    try {
      await _token({
        'grant_type': 'authorization_code',
        'code': code,
        'redirect_uri': redirectUrl,
        if (r.codeVerifier != null) 'code_verifier': r.codeVerifier!,
      }).timeout(limit);
    } on TimeoutException {
      throw AuthException('Sign-in took more than ${limit.inSeconds} s: the server did not answer. Try again.');
    } on AuthException {
      rethrow;
    } catch (e) {
      throw AuthException('Sign-in failed: cannot reach the server ($e)');
    }
    config.username = _claim(_accessToken!, 'preferred_username') ?? '';
  }

  // The browser step. The answer usually comes when the browser sends the user back to the app. If the app is in
  // front again but no answer comes in [limit], stop waiting.
  Future<AuthorizationResponse> _authorize(
      String idp, void Function(SignInStep)? onStep, Stream<void>? resumed, Duration limit) {
    final done = Completer<AuthorizationResponse>();
    Timer? timer;
    StreamSubscription<void>? sub;
    void finish() {
      timer?.cancel();
      sub?.cancel();
    }

    sub = resumed?.listen((_) {
      if (done.isCompleted) return;
      onStep?.call(SignInStep.returned);
      timer?.cancel();
      timer = Timer(limit, () {
        if (done.isCompleted) return;
        finish();
        done.completeError(AuthException(
            'Sign-in did not finish: no answer from the browser in ${limit.inSeconds} s. Try again.'));
      });
    });
    _appAuth
        .authorize(AuthorizationRequest(
          config.clientId,
          redirectUrl,
          serviceConfiguration: AuthorizationServiceConfiguration(
              authorizationEndpoint: config.authorizeUrl,
              tokenEndpoint: config.tokenUrl,
              endSessionEndpoint: config.logoutUrl),
          scopes: const ['openid'],
          additionalParameters: {'kc_idp_hint': idp},
          externalUserAgent: ExternalUserAgent.ephemeralAsWebAuthenticationSession,
        ))
        .then((r) {
      finish();
      if (!done.isCompleted) done.complete(r);
    }, onError: (Object e, StackTrace st) {
      finish();
      if (!done.isCompleted) done.completeError(e, st);
    });
    return done.future;
  }

  // Emulator tests only (lib/sim.dart, debug builds with PF_SIM): the test server issues a token for any name. Release
  // builds have no such path (Sim.enabled is a compile-time false there).
  Future<void> simSignIn(String username) async {
    if (!Sim.enabled) throw const AuthException('Not available in this build');
    await _token({'grant_type': 'password', 'username': username, 'password': 'sim'});
    config.username = username;
  }

  Future<void> logout() async {
    final rt = _refreshToken;
    _accessToken = _refreshToken = null;
    _accessExpiry = _refreshExpiry = DateTime.fromMillisecondsSinceEpoch(0);
    final p = await SharedPreferences.getInstance();
    await p.remove(_refreshKey);
    await p.remove(_refreshExpiryKey);
    if (rt != null && !Sim.enabled) {
      // End the Keycloak session (the next sign-in asks the provider again); best effort when offline.
      await _http
          .post(Uri.parse(config.logoutUrl), body: {'client_id': config.clientId, 'refresh_token': rt})
          .timeout(const Duration(seconds: 10))
          .then((_) {}, onError: (_) {});
    }
  }

  // A valid access token, refreshing it when it is about to expire.
  Future<String> token() async {
    final skew = const Duration(seconds: 30);
    if (_accessToken != null && DateTime.now().add(skew).isBefore(_accessExpiry)) return _accessToken!;
    if (_refreshToken != null && DateTime.now().add(skew).isBefore(_refreshExpiry)) {
      // One refresh at a time: requests that start together share it (two refreshes with the same refresh token
      // can end the session when Keycloak revokes used refresh tokens).
      final f = _refreshing ??= _token({'grant_type': 'refresh_token', 'refresh_token': _refreshToken!})
          .whenComplete(() => _refreshing = null);
      await f;
      return _accessToken!;
    }
    throw const AuthException('Session expired: sign in again');
  }

  Future<void> _token(Map<String, String> form) async {
    final r = await _http.post(Uri.parse(config.tokenUrl), body: {...form, 'client_id': config.clientId, 'scope': 'openid'});
    if (r.statusCode != 200) {
      if (form['grant_type'] == 'refresh_token' && (r.statusCode == 400 || r.statusCode == 401)) {
        await logout();
        throw const AuthException('Session expired: sign in again');
      }
      String? why;
      try {
        why = (jsonDecode(r.body) as Map<String, dynamic>)['error_description'] as String?;
      } catch (_) {}
      throw AuthException('Sign-in failed (${r.statusCode}${why == null ? '' : ': $why'})');
    }
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    final now = DateTime.now();
    await _keep(
        access: j['access_token'] as String,
        refresh: j['refresh_token'] as String?,
        accessExpiry: now.add(Duration(seconds: (j['expires_in'] as num?)?.toInt() ?? 300)),
        refreshSeconds: (j['refresh_expires_in'] as num?)?.toInt());
  }

  Future<void> _keep({required String access, String? refresh, required DateTime accessExpiry, int? refreshSeconds}) async {
    _accessToken = access;
    _accessExpiry = accessExpiry;
    if (refresh != null) {
      _refreshToken = refresh;
      // 0 = an offline token or no limit set in Keycloak: valid until revoked.
      _refreshExpiry = DateTime.now().add(Duration(seconds: refreshSeconds == null ? 1800 : refreshSeconds == 0 ? 365 * 86400 : refreshSeconds));
      final p = await SharedPreferences.getInstance();
      await p.setString(_refreshKey, refresh);
      await p.setInt(_refreshExpiryKey, _refreshExpiry.millisecondsSinceEpoch);
    }
  }

  // A claim of a JWT (not verified here: the server checks the token).
  @visibleForTesting
  static String? claim(String jwt, String name) => _claim(jwt, name);

  static String? _claim(String jwt, String name) {
    final parts = jwt.split('.');
    if (parts.length < 2) return null;
    try {
      final j = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1])))) as Map<String, dynamic>;
      return j[name]?.toString();
    } catch (_) {
      return null;
    }
  }
}

// The steps of a sign-in, for the sign-in screen: the provider's page in the browser; the app is in front again and
// waits for the browser's answer; the app exchanges the code for tokens ("Signing in…").
enum SignInStep { browser, returned, exchanging }

class AuthException implements Exception {
  const AuthException(this.message);
  final String message;
  @override
  String toString() => message;
}
