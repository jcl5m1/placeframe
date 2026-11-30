import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:placeframe_mobile/devices.dart';

// The devices API of #360 in memory (docker/api/src/routers/devices.py): pairings, the device's redeem, the list,
// rename, maps and remove. [deviceReads] lets a test pair a device as the device camera would.
class FakeDevicesServer {
  final Map<String, Map<String, dynamic>> pairings = {};
  final Map<String, Map<String, dynamic>> devices = {};
  final List<String> calls = []; // "POST /devices/pairings", ...
  final List<String> bodies = [];
  int? failWith; // the next request answers this status (0: no connection)
  String failCode = '';
  int _n = 0;

  DevicesApi api() => DevicesApi(baseUrl: () => 'https://pf.test', token: () async => 'user-token', client: client());

  http.Client client() => MockClient((req) async {
        final path = req.url.path;
        calls.add('${req.method} $path');
        bodies.add(req.body);
        if (req.headers['Authorization'] != 'Bearer user-token') return _json(401, {'detail': 'no token'});
        final f = failWith;
        if (f != null) {
          failWith = null;
          if (f == 0) throw http.ClientException('no connection');
          return _json(f, {'status_code': f, 'detail': 'failed', 'extra': {'code': failCode}});
        }
        final body = req.body.isEmpty ? <String, dynamic>{} : jsonDecode(req.body) as Map<String, dynamic>;
        final parts = path.split('/').where((p) => p.isNotEmpty).toList();
        if (req.method == 'POST' && path == '/devices/pairings') {
          for (final p in pairings.values) {
            if (p['state'] == 'waiting') p['state'] = 'cancelled';
          }
          final id = 'pairing-${++_n}', code = 'K7Q29XH${_n % 10}';
          pairings[id] = {'id': id, 'code': code, 'state': 'waiting', 'map_ids': body['map_ids'] ?? [], 'device_id': null};
          return _json(201, {'id': id, 'code': code, 'qr_text': 'HTTPS://PF.TEST/PAIR/$code', 'expires_at': '2026-11-30T10:20:00Z',
              'expires_in': 300});
        }
        if (parts.length == 3 && parts[1] == 'pairings') {
          final p = pairings[parts[2]];
          if (p == null) return _json(404, {'detail': 'no pairing'});
          if (req.method == 'GET') {
            final d = devices[p['device_id']];
            return _json(200, {'id': p['id'], 'state': p['state'], 'expires_at': '2026-11-30T10:20:00Z', 'device': d});
          }
          if (req.method == 'DELETE') {
            if (p['state'] == 'waiting') p['state'] = 'cancelled';
            return http.Response('', 204);
          }
        }
        if (req.method == 'GET' && path == '/devices') return _json(200, devices.values.toList());
        if (parts.length == 2 && parts[0] == 'devices') {
          final d = devices[parts[1]];
          if (d == null) return _json(404, {'detail': 'no device'});
          if (req.method == 'DELETE') {
            d['revoked_at'] ??= '2026-11-30T10:30:00Z';
            return http.Response('', 204);
          }
          if (req.method == 'PATCH') {
            if (body['name'] != null) d['name'] = body['name'];
            if (body['map_ids'] != null) d['map_ids'] = body['map_ids'];
            return _json(200, d);
          }
        }
        return _json(404, {'detail': 'no route'});
      });

  // The device camera read the QR code of the open pairing and redeemed it (POST /devices/pair).
  Map<String, dynamic> deviceReads({String name = 'Hall camera'}) {
    final p = pairings.values.firstWhere((p) => p['state'] == 'waiting');
    final id = 'device-${++_n}';
    devices[id] = {'id': id, 'name': name, 'model': 'ESP32-P4 fisheye', 'hardware_id': 'f4:12', 'firmware': '1.0.0',
        'created_at': '2026-11-30T10:16:31Z', 'last_seen_at': null, 'requests_today': 0, 'map_ids': p['map_ids'],
        'camera_profile_id': null, 'revoked_at': null};
    p['state'] = 'paired';
    p['device_id'] = id;
    return devices[id]!;
  }

  void expireAll() {
    for (final p in pairings.values) {
      if (p['state'] == 'waiting') p['state'] = 'expired';
    }
  }

  Map<String, dynamic> addDevice(String name, {List<String> maps = const [], String? lastSeen, bool revoked = false}) {
    final id = 'device-${++_n}';
    return devices[id] = {'id': id, 'name': name, 'model': 'ESP32-P4 fisheye', 'created_at': '2026-11-30T09:00:00Z',
        'last_seen_at': lastSeen, 'requests_today': 3, 'map_ids': maps, 'camera_profile_id': null,
        'revoked_at': revoked ? '2026-11-30T09:30:00Z' : null};
  }

  static http.Response _json(int status, Object body) =>
      http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});
}
