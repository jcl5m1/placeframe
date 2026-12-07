import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'region_block.dart';

// Settings > Devices and Pair a device (task #362): the API client and the pairing state machine (pure Dart, no
// widgets). The screens are in lib/devices_screen.dart. Design: placeframe-insta360 docs/client_api.md 2.3 and 3.5.
//
// The phone shows a one-time code as a QR code; the device camera reads it and redeems it at the server
// (POST /devices/pair). The app only makes the code, asks its state every 2 s, and shows "Paired" with Undo. There is
// no "Allow this device?" step (user decision 11-30). The app never logs the code.

// A paired device (GET /devices).
class PairedDevice {
  PairedDevice(this.json);
  final Map<String, dynamic> json;
  String get id => json['id'] as String;
  String get name => (json['name'] as String?) ?? 'Device';
  String get model => (json['model'] as String?) ?? '';
  DateTime? get lastSeenAt => _time(json['last_seen_at']);
  DateTime? get createdAt => _time(json['created_at']);
  List<String> get mapIds => [for (final m in json['map_ids'] as List? ?? const []) m as String];
  bool get active => json['revoked_at'] == null;

  static DateTime? _time(Object? v) => v is String ? DateTime.tryParse(v) : null;
}

// A new pairing code (POST /devices/pairings). [code] and [qrText] are secret for 5 minutes: never log them.
class Pairing {
  Pairing(Map<String, dynamic> j)
      : id = j['id'] as String,
        code = j['code'] as String,
        qrText = j['qr_text'] as String,
        expiresIn = (j['expires_in'] as num?)?.toInt() ?? 300;
  final String id, code, qrText;
  final int expiresIn;

  @override
  String toString() => 'Pairing($id)'; // no code
}

// An error answer of the devices API: status, extra.code and detail.
class DevicesException implements Exception {
  DevicesException(this.status, String body)
      : code = _field(body, (j) => (j['extra'] as Map?)?['code']),
        detail = _field(body, (j) => j['detail']);
  DevicesException.offline()
      : status = 0,
        code = null,
        detail = null;
  final int status;
  final String? code, detail;

  static String? _field(String body, Object? Function(Map<String, dynamic>) f) {
    try {
      final v = f(jsonDecode(body) as Map<String, dynamic>);
      return v is String ? v : null;
    } catch (_) {
      return null;
    }
  }

  // A short sentence for the user (shown and said).
  String get message => switch (status) {
        0 => 'No connection to the server.',
        401 => 'You are signed out. Sign in again.',
        403 => 'This account cannot pair devices.',
        404 => code == 'map_not_found' ? 'A map is not found. Choose the maps again.' : 'The device is not found.',
        409 => 'Too many open codes. Try again in a minute.',
        429 => 'Too many codes. Try again later.',
        503 => 'This server cannot pair devices yet.',
        _ => 'The server had a problem. Try again later.',
      };

  @override
  String toString() => 'DevicesException($status, $code)';
}

class DevicesApi {
  DevicesApi({required this.baseUrl, required this.token, http.Client? client, this.headers})
      : _client = client ?? newHttpClient();
  final String Function() baseUrl;
  final Future<String> Function() token;
  final Future<Map<String, String>> Function()? headers; // extra headers (User-Agent)
  final http.Client _client;
  static const timeout = Duration(seconds: 15);

  Future<dynamic> _send(String method, String path, [Map<String, dynamic>? body]) async {
    final req = http.Request(method, Uri.parse('${baseUrl()}$path'));
    req.headers.addAll({...?await headers?.call(), 'Authorization': 'Bearer ${await token()}'});
    if (body != null) {
      req.headers['Content-Type'] = 'application/json';
      req.body = jsonEncode(body);
    }
    http.Response r;
    try {
      r = await http.Response.fromStream(await _client.send(req).timeout(timeout));
    } on TimeoutException {
      throw DevicesException.offline();
    } on http.ClientException {
      throw DevicesException.offline();
    } catch (e) {
      if (e is DevicesException) rethrow;
      throw DevicesException.offline(); // SocketException, HandshakeException
    }
    if (r.statusCode >= 400) throw DevicesException(r.statusCode, r.body);
    return r.body.isEmpty ? null : jsonDecode(r.body);
  }

  // The active devices, oldest first.
  Future<List<PairedDevice>> list() async => [
        for (final d in await _send('GET', '/devices') as List) PairedDevice(Map<String, dynamic>.from(d as Map))
      ].where((d) => d.active).toList();

  Future<Pairing> createPairing(List<String> mapIds) async =>
      Pairing(await _send('POST', '/devices/pairings', {'map_ids': mapIds}) as Map<String, dynamic>);

  // {state: waiting|paired|expired|cancelled, device: {...}|null}
  Future<({String state, PairedDevice? device})> pairingState(String id) async {
    final j = await _send('GET', '/devices/pairings/$id') as Map<String, dynamic>;
    final d = j['device'];
    return (state: j['state'] as String, device: d is Map ? PairedDevice(Map<String, dynamic>.from(d)) : null);
  }

  Future<void> cancelPairing(String id) => _send('DELETE', '/devices/pairings/$id');

  Future<void> remove(String id) => _send('DELETE', '/devices/$id');

  Future<PairedDevice> update(String id, {String? name, List<String>? mapIds}) async => PairedDevice(
      await _send('PATCH', '/devices/$id', {'name': ?name, 'map_ids': ?mapIds})
          as Map<String, dynamic>);
}

// "Last seen 2 minutes ago", "Not seen yet".
String lastSeenText(DateTime? seen, DateTime now) {
  if (seen == null) return 'Not seen yet';
  final s = now.difference(seen).inSeconds;
  String n(int v, String unit) => '$v $unit${v == 1 ? '' : 's'} ago';
  if (s < 60) return 'Last seen just now';
  if (s < 3600) return 'Last seen ${n(s ~/ 60, 'minute')}';
  if (s < 86400) return 'Last seen ${n(s ~/ 3600, 'hour')}';
  return 'Last seen ${n(s ~/ 86400, 'day')}';
}

// "4:32"
String countdownText(int seconds) => '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';

// The code for the eye ("K7Q2 9XHM") and for the voice ("K, 7, Q, 2. 9, X, H, M").
String groupedCode(String code) => code.length == 8 ? '${code.substring(0, 4)} ${code.substring(4)}' : code;
String spokenCode(String code) {
  String part(String s) => s.split('').join(', ');
  return code.length == 8 ? '${part(code.substring(0, 4))}. ${part(code.substring(4))}.' : '${part(code)}.';
}

// The voice command "pair a device" (voice_command.dart): "pair a device", "pair my camera", "add a device",
// "connect a new device", "devices".
final _pairCommand = RegExp(r"^(?:(?:please|ok|okay|hey)\s+)?(?:"
    r"(?:pair|add|connect|link|set\s+up)\s+(?:a\s+|an\s+|my\s+|the\s+|new\s+|a\s+new\s+)?(?:device|camera|board|sensor)s?|"
    r"(?:pair|pairing)|(?:open\s+|show\s+(?:me\s+)?)?(?:my\s+)?(?:paired\s+|linked\s+)?devices"
    r")(?:\s+please)?\s*$");
bool isPairCommand(String phrase) =>
    _pairCommand.hasMatch(phrase.trim().toLowerCase().replaceAll(RegExp(r'[.!?,]+'), '').replaceAll(RegExp(r'\s+'), ' '));

// The texts the Pair a device screen shows and says (simple English, short).
class PairTexts {
  static const qrLabel = 'Pairing code. Hold the phone screen 15 to 30 centimetres in front of the device camera.';
  static const ready = 'Pairing code ready. Hold the phone screen 15 to 30 centimetres in front of the device camera, '
      'screen to the camera. Keep it still for a few seconds.';
  static const hints = [
    'Still waiting. Move the phone slowly closer to the camera.',
    'Still waiting. Move the phone slowly away from the camera.',
    'Still waiting. Turn the screen to face the camera.',
  ];
  static const oneMinute = 'One minute left.';
  static const expired = 'The code expired. Tap New code to try again.';
  static const cancelled = 'The code was cancelled. Tap New code to try again.';
  static const making = 'Making a pairing code.';
  static String paired(String name, List<String> mapNames) {
    final maps = mapNames.isEmpty
        ? ''
        : mapNames.length == 1
            ? ' It localizes in ${mapNames.first}.'
            : ' It localizes in ${mapNames.sublist(0, mapNames.length - 1).join(', ')} and ${mapNames.last}.';
    return 'Found. Paired: $name.$maps';
  }

  static String removed(String name) => 'Removed: $name.';
}

enum PairState { starting, waiting, paired, expired, cancelled, undone, error }

// The Pair a device screen's state: makes the code, counts down, asks the state every 2 s, says each change and a
// hint every 15 s while it waits. [tick] runs once a second (a Timer; tests call it themselves with [autoTimer]
// false and their own [now]).
class PairingController extends ChangeNotifier {
  PairingController({
    required this.api,
    required this.mapIds,
    required this.say,
    this.mapName,
    this.vibrate,
    this.onEvent,
    DateTime Function()? now,
    this.autoTimer = true,
  }) : now = now ?? DateTime.now;

  final DevicesApi api;
  final List<String> Function() mapIds; // the maps that localization uses now
  final String? Function(String id)? mapName;
  final void Function(String text, String key) say; // the app's voice (also with TalkBack off)
  final void Function()? vibrate;
  final void Function(Map<String, dynamic> e)? onEvent; // Sim.event; never with the code
  final DateTime Function() now;
  final bool autoTimer;

  static const pollEvery = 2, hintEvery = 15;

  PairState state = PairState.starting;
  Pairing? pairing;
  PairedDevice? device;
  String? error; // the error text (state error, or a failed Undo)
  String status = PairTexts.making; // the line under the QR code, also a TalkBack live region
  DateTime? _deadline, _readyAt;
  int _hint = 0, _lastHintAt = 0;
  bool _oneMinuteSaid = false, _polling = false, _disposed = false;
  Timer? _timer;
  int _ticks = 0;

  int get secondsLeft {
    final d = _deadline;
    if (d == null) return 0;
    final s = (d.difference(now()).inMilliseconds / 1000).ceil();
    return s < 0 ? 0 : s;
  }

  void _set(PairState s, String text, {String key = 'pair', bool speak = true}) {
    state = s;
    status = text;
    onEvent?.call({'ev': 'pair', 'name': s.name});
    if (speak) say(text, key);
    if (!_disposed) notifyListeners();
  }

  Future<void> start() async {
    _timer?.cancel();
    pairing = null;
    device = null;
    error = null;
    _oneMinuteSaid = false;
    _hint = 0;
    _set(PairState.starting, PairTexts.making, speak: false);
    try {
      final p = await api.createPairing(mapIds());
      if (_disposed) {
        unawaited(api.cancelPairing(p.id).catchError((_) {}));
        return;
      }
      pairing = p;
      _readyAt = now();
      _deadline = _readyAt!.add(Duration(seconds: p.expiresIn));
      _lastHintAt = 0;
      _ticks = 0;
      _set(PairState.waiting, PairTexts.ready);
      if (autoTimer) _timer = Timer.periodic(const Duration(seconds: 1), (_) => tick());
    } on DevicesException catch (e) {
      error = e.message;
      _set(PairState.error, e.message);
    }
  }

  // Once a second: the countdown, a poll every 2 s, the hints, the end of the code.
  Future<void> tick() async {
    if (state != PairState.waiting || _disposed) return;
    _ticks++;
    final left = secondsLeft;
    final waited = now().difference(_readyAt!).inSeconds;
    if (left <= 60 && !_oneMinuteSaid && pairing!.expiresIn > 60) {
      _oneMinuteSaid = true;
      say(PairTexts.oneMinute, 'pair:hint');
    } else if (waited - _lastHintAt >= hintEvery && left > 5) {
      _lastHintAt = waited;
      say(PairTexts.hints[_hint++ % PairTexts.hints.length], 'pair:hint');
    }
    if (_ticks % pollEvery == 0 || left == 0) await poll();
    if (state == PairState.waiting && !_disposed) notifyListeners(); // the countdown
  }

  Future<void> poll() async {
    final p = pairing;
    if (p == null || _polling || state != PairState.waiting) return;
    _polling = true;
    try {
      final r = await api.pairingState(p.id);
      if (_disposed || state != PairState.waiting || !identical(p, pairing)) return;
      switch (r.state) {
        case 'paired':
          _timer?.cancel();
          device = r.device;
          vibrate?.call();
          final names = [for (final id in device?.mapIds ?? const <String>[]) mapName?.call(id)].whereType<String>().toList();
          _set(PairState.paired, PairTexts.paired(device?.name ?? 'device', names));
        case 'expired':
          _timer?.cancel();
          _set(PairState.expired, PairTexts.expired);
        case 'cancelled':
          _timer?.cancel();
          _set(PairState.cancelled, PairTexts.cancelled);
        default:
          if (secondsLeft == 0) {
            _timer?.cancel();
            _set(PairState.expired, PairTexts.expired);
          }
      }
    } on DevicesException {
      // A lost poll: the next one in 2 s. At the end of the code, the code is gone anyway.
      if (secondsLeft == 0 && state == PairState.waiting) {
        _timer?.cancel();
        _set(PairState.expired, PairTexts.expired);
      }
    } finally {
      _polling = false;
    }
  }

  // Undo after "Paired": removes the device at once.
  Future<void> undo() async {
    final d = device;
    if (state != PairState.paired || d == null) return;
    try {
      await api.remove(d.id);
      _set(PairState.undone, PairTexts.removed(d.name));
    } on DevicesException catch (e) {
      error = '${e.message} The device is still paired.';
      say(error!, 'pair');
      if (!_disposed) notifyListeners();
    }
  }

  // Leaving the screen: a code that still waits is cancelled.
  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    final p = pairing;
    if (p != null && state == PairState.waiting) unawaited(api.cancelPairing(p.id).catchError((_) {}));
    super.dispose();
  }
}
