import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'config.dart';
import 'sim.dart';
import 'region_block.dart';

// Sign-in with Google or Apple through Keycloak: the authorization code flow with PKCE in the system browser
// (flutter_appauth), public client placeframe-mobile, back to the app at org.outernet.placeframe:/oauth2redirect.
// kc_idp_hint skips Keycloak's own page and opens the provider directly. People have no Placeframe passwords.
// The refresh token is kept on the device (app-private preferences), so the app stays signed in between runs; the
// access token is renewed with it when it is about to expire. Sign-out ends the Keycloak session.
//
// On Android the refresh token is in the native token store ([TokenVault], TokenStore.kt), and only that store
// refreshes: the background upload of recordings needs a token when no screen runs, and two refreshes with one
// refresh token at the same time can end the session. This class then does the sign-in, gives the tokens to the
// store, and asks the store for the access token. Without a store (iOS, unit tests) this class refreshes itself.
class Auth {
  Auth(this.config, {FlutterAppAuth? appAuth, http.Client? client, TokenVault? vault})
      : _appAuth = appAuth ?? const FlutterAppAuth(),
        _http = client ?? newHttpClient(),
        _vault = vault ?? (Platform.isAndroid ? ChannelTokenVault() : null);

  static const redirectUrl = 'org.outernet.placeframe:/oauth2redirect';
  // The OAuth scope of the sign-in and of each refresh (the same value is TokenStore.SCOPE in the Android code).
  // With 'openid' a session ends 30 days after its last use and at most 30 days after the sign-in.
  static const scope = 'openid';
  static const _refreshKey = 'pf_refresh_token', _refreshExpiryKey = 'pf_refresh_expiry';

  final Config config;
  final FlutterAppAuth _appAuth;
  final http.Client _http;
  String? _accessToken;
  String? _refreshToken;
  DateTime _accessExpiry = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _refreshExpiry = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void>? _refreshing;
  TokenVault? _vault;
  bool _vaultSession = false; // the token store has a refresh token
  Future<String>? _vaultToken;

  bool get loggedIn =>
      (_vault != null ? _vaultSession : _refreshToken != null) && DateTime.now().isBefore(_refreshExpiry);

  // The session of the last run, if its refresh token is still valid.
  Future<void> restore() async {
    final v = _vault;
    if (v != null) {
      try {
        final s = await v.restore(tokenUrl: config.tokenUrl, clientId: config.clientId, user: config.username, mapperUrl: config.mapperUrl);
        _vaultSession = s.signedIn;
        _refreshExpiry = DateTime.fromMillisecondsSinceEpoch(s.refreshExpiryMs);
        return;
      } on MissingPluginException {
        _vault = null; // a build without the native store: this class refreshes
      }
    }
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
    await _toVault();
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
          scopes: const [scope],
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
    await _toVault();
  }

  // After a sign-in: the tokens go to the native store, which refreshes from now on.
  Future<void> _toVault() async {
    final v = _vault, rt = _refreshToken;
    if (v == null || rt == null) return;
    await v.set(
        accessToken: _accessToken!,
        accessExpiryMs: _accessExpiry.millisecondsSinceEpoch,
        refreshToken: rt,
        refreshExpiryMs: _refreshExpiry.millisecondsSinceEpoch,
        tokenUrl: config.tokenUrl,
        clientId: config.clientId,
        user: config.username,
        mapperUrl: config.mapperUrl);
    _vaultSession = true;
    _refreshToken = null;
    final p = await SharedPreferences.getInstance();
    await p.remove(_refreshKey);
    await p.remove(_refreshExpiryKey);
  }

  Future<void> logout() async {
    var rt = _refreshToken;
    if (_vault != null) {
      // The store also stops the user's recordings in the upload queue until the next sign-in.
      rt = await _vault!.logout() ?? rt;
      _vaultSession = false;
    }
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
    final v = _vault;
    if (v != null) {
      if (!_vaultSession) throw const AuthException('Session expired: sign in again');
      // Requests that start together share one answer of the store.
      return _vaultToken ??= () async {
        try {
          final t = await v.token();
          _accessToken = t.token;
          _accessExpiry = DateTime.fromMillisecondsSinceEpoch(t.expiryMs);
          _refreshExpiry = DateTime.fromMillisecondsSinceEpoch(t.refreshExpiryMs); // a refresh makes the session longer
          return t.token;
        } on SessionEnded {
          _vaultSession = false;
          _accessToken = null;
          throw const AuthException('Session expired: sign in again');
        } finally {
          _vaultToken = null;
        }
      }();
    }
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
    final r = await _http.post(Uri.parse(config.tokenUrl), body: {...form, 'client_id': config.clientId, 'scope': scope});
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
      if (_vault != null) return; // _toVault gives it to the native store; it is never written to the preferences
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

// The token store ended the session: the refresh token is not valid any more.
class SessionEnded implements Exception {
  const SessionEnded();
}

class VaultState {
  const VaultState({required this.signedIn, required this.refreshExpiryMs});
  final bool signedIn;
  final int refreshExpiryMs;
}

// The native token store. It keeps the refresh token (Android: EncryptedSharedPreferences) and is the only place
// that refreshes the access token.
abstract class TokenVault {
  // At each app start: where to refresh, and whose session it is. The store takes the refresh token of an older
  // app version from the preferences one time.
  Future<VaultState> restore({required String tokenUrl, required String clientId, required String user, required String mapperUrl});

  Future<void> set(
      {required String accessToken,
      required int accessExpiryMs,
      required String refreshToken,
      required int refreshExpiryMs,
      required String tokenUrl,
      required String clientId,
      required String user,
      required String mapperUrl});

  // A valid access token with its expiry time and the session's. Throws SessionEnded, or another exception with no connection.
  Future<({String token, int expiryMs, int refreshExpiryMs})> token();

  // Clears the session and gives the refresh token back (to end the session on the server).
  Future<String?> logout();
}

class ChannelTokenVault implements TokenVault {
  ChannelTokenVault([this._channel = const MethodChannel('placeframe/transfer')]);
  final MethodChannel _channel;

  @override
  Future<VaultState> restore({required String tokenUrl, required String clientId, required String user, required String mapperUrl}) async {
    final m = await _channel.invokeMapMethod<String, dynamic>(
        'auth.restore', {'token_url': tokenUrl, 'client_id': clientId, 'user': user, 'mapper_url': mapperUrl});
    return VaultState(signedIn: m?['signed_in'] == true, refreshExpiryMs: (m?['refresh_expiry_ms'] as num?)?.toInt() ?? 0);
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
          required String mapperUrl}) =>
      _channel.invokeMethod<void>('auth.set', {
        'access_token': accessToken,
        'access_expiry_ms': accessExpiryMs,
        'refresh_token': refreshToken,
        'refresh_expiry_ms': refreshExpiryMs,
        'token_url': tokenUrl,
        'client_id': clientId,
        'user': user,
        'mapper_url': mapperUrl,
      });

  @override
  Future<({String token, int expiryMs, int refreshExpiryMs})> token() async {
    try {
      final m = await _channel.invokeMapMethod<String, dynamic>('auth.token');
      return (
        token: m!['access_token'] as String,
        expiryMs: (m['expiry_ms'] as num).toInt(),
        refreshExpiryMs: (m['refresh_expiry_ms'] as num).toInt()
      );
    } on PlatformException catch (e) {
      if (e.code == 'sign_in') throw const SessionEnded();
      throw AuthException('Cannot reach the sign-in server (${e.message ?? e.code})');
    }
  }

  @override
  Future<String?> logout() => _channel.invokeMethod<String>('auth.logout');
}
