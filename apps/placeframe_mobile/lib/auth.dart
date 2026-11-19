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
  Future<void> signIn(String idp) async {
    final AuthorizationTokenResponse r;
    try {
      r = await _appAuth.authorizeAndExchangeCode(AuthorizationTokenRequest(
        config.clientId,
        redirectUrl,
        serviceConfiguration: AuthorizationServiceConfiguration(
            authorizationEndpoint: config.authorizeUrl,
            tokenEndpoint: config.tokenUrl,
            endSessionEndpoint: config.logoutUrl),
        scopes: const ['openid'],
        additionalParameters: {'kc_idp_hint': idp},
        externalUserAgent: ExternalUserAgent.ephemeralAsWebAuthenticationSession,
      ));
    } on FlutterAppAuthUserCancelledException {
      throw const AuthException('Sign-in was cancelled');
    } on FlutterAppAuthPlatformException catch (e) {
      throw AuthException('Sign-in failed: ${e.platformErrorDetails.errorDescription ?? e.message}');
    }
    final now = DateTime.now();
    await _keep(
        access: r.accessToken!,
        refresh: r.refreshToken,
        accessExpiry: r.accessTokenExpirationDateTime ?? now.add(const Duration(minutes: 5)),
        refreshSeconds: _refreshSeconds(r.tokenAdditionalParameters));
    config.username = _claim(r.accessToken!, 'preferred_username') ?? '';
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
      await _token({'grant_type': 'refresh_token', 'refresh_token': _refreshToken!});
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
      throw AuthException('Sign-in failed (${r.statusCode})');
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

  static int? _refreshSeconds(Map<String, dynamic>? extra) {
    final v = extra?['refresh_expires_in'];
    return v is num ? v.toInt() : v is String ? int.tryParse(v) : null;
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

class AuthException implements Exception {
  const AuthException(this.message);
  final String message;
  @override
  String toString() => message;
}
