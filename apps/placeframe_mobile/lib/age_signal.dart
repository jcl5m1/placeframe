import 'dart:io';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api.dart';

// The age category for the Terms' adults-only rule (work item #610). The phone platform's age signal (Google Play
// Age Signals on Android, Apple Declared Age Range on iOS 26 and later; android AgeSignals.kt, ios AppDelegate.swift)
// becomes one category, 'adult', 'minor' or 'unknown', which the app sends to the server (PUT /account/age-signal).
// The server refuses uploads and localization for 'minor' (403 account_minor) and shows its own text; the app keeps
// nothing but the time of the last report. Sign-in through Google or Apple carries no age.
class AgeSignal {
  AgeSignal._();

  static const _channel = MethodChannel('placeframe/age');
  static const _lastKey = 'age_signal_reported_at';
  // The platforms ask the person (or the parent) to share: ask again at most once in this time, and at each sign-in.
  static const interval = Duration(days: 30);

  // Reads the platform signal and reports it, when the last report is older than [interval] or [force] is set (a new
  // sign-in). Returns the server's category, or null when nothing was sent. Errors are not shown: the server's
  // refusal is the place where a minor sees the reason.
  static Future<String?> report(PlaceframeApi api, {bool force = false, DateTime? now}) async {
    final source = platformSource();
    if (source == null) return null;
    final prefs = await SharedPreferences.getInstance();
    final t = now ?? DateTime.now();
    final last = prefs.getInt(_lastKey);
    if (!force && last != null && t.difference(DateTime.fromMillisecondsSinceEpoch(last)) < interval) return null;
    try {
      final stored = await api.putAgeSignal(category(await read()), source);
      await prefs.setInt(_lastKey, t.millisecondsSinceEpoch);
      return stored;
    } catch (_) {
      return null;
    }
  }

  static String? platformSource() {
    if (Platform.isAndroid) return 'google_play_age_signals';
    if (Platform.isIOS) return 'apple_declared_age_range';
    return null;
  }

  static Future<Map<Object?, Object?>> read() async {
    try {
      return await _channel.invokeMethod<Map<Object?, Object?>>('read') ?? const {'status': 'error'};
    } on PlatformException catch (e) {
      return {'status': 'error', 'error': e.message};
    } on MissingPluginException {
      return const {'status': 'unsupported'};
    }
  }

  // The category of a platform answer: {"status": "shared", "lower": int?, "upper": int?} (the age band; upper is
  // left out or null for an open band such as 18+). A band that is all under 18 is 'minor', a band from 18 up is
  // 'adult'; a band that crosses 18 (custom bands), no answer, not shared and errors are 'unknown'.
  static String category(Map<Object?, Object?> answer) {
    if (answer['status'] != 'shared') return 'unknown';
    final lower = answer['lower'], upper = answer['upper'];
    if (lower is int && lower >= 18) return 'adult';
    if (upper is int && upper < 18) return 'minor';
    return 'unknown';
  }
}
