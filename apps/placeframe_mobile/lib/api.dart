import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'auth.dart';
import 'config.dart';
import 'floorplan.dart';
import 'geo.dart';
import 'phone_device.dart';
import 'region_block.dart';

class MapInfo {
  MapInfo(this.json);
  final Map<String, dynamic> json;
  String get id => json['id'] as String;
  String get name => (json['name'] as String?) ?? id.substring(0, 8);
  bool get active => json['active'] == true;
  String get createdAt => (json['created_at'] as String?) ?? '';
  // Where the map is listed in the map picker ("a/b"), from the optional map-updater; empty: top level.
  String folder = '';
  // Placed on the globe (from the capture's GPS); unplaced maps keep their position at the Earth's centre.
  bool get placed => ['position_x', 'position_y', 'position_z'].any((k) => ((json[k] as num?) ?? 0) != 0);
  String get reconstructionId => json['reconstruction_id'] as String;
  List<double> get position => [for (final k in ['position_x', 'position_y', 'position_z']) (json[k] as num?)?.toDouble() ?? 0];

  // The active map of the same place as [old] (an inactive map, for example one that a rebuild replaced): the
  // newest active map placed within 150 m of it, else the newest active map whose name starts with the same word.
  // Null when there is none (task #283: the phone kept an inactive lakehouse map selected).
  static MapInfo? activeReplacement(MapInfo old, List<MapInfo> maps) {
    final active = maps.where((m) => m.active && m.id != old.id).toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    if (old.placed) {
      final p = old.position;
      for (final m in active) {
        if (!m.placed) continue;
        final q = m.position;
        final d2 = [for (var i = 0; i < 3; i++) (p[i] - q[i]) * (p[i] - q[i])].reduce((a, b) => a + b);
        if (d2 < 150 * 150) return m;
      }
    }
    String word(String n) => n.trim().split(RegExp(r'\s+')).first.toLowerCase();
    final w = word(old.name);
    return active.where((m) => w.isNotEmpty && word(m.name) == w).firstOrNull;
  }
}

// The server's tracked estimate for a localization session (POST /localize/track): the most probable place after
// the latest frame, with the alignment that turns any later odometry pose into a map pose.
class TrackedLocalization {
  TrackedLocalization(this.json);

  // From a single-frame result (POST /localize, for servers without /localize/track): the frame's best match gives
  // the alignment (odometry pose of the camera × its map pose inverted), and its confidence stands in for the
  // tracker's probability.
  factory TrackedLocalization.fromSingleFrame(Pose odomFromCamera, List<Localization> found) {
    if (found.isEmpty) {
      return TrackedLocalization(
          {'probability': 0.0, 'fixes': 0, 'hypotheses': 0, 'unknown': 1.0, 'frame_candidates': 0, 'frame_agreed': false});
    }
    final best = found.reduce((a, b) => a.confidence >= b.confidence ? a : b);
    return TrackedLocalization({
      'map_id': best.mapId,
      'probability': best.confidence,
      'fixes': 1,
      'hypotheses': found.length,
      'unknown': 1 - best.confidence,
      'odometry_from_map_transform': (odomFromCamera * best.mapFromCamera.inverse()).toTransformJson(),
      'frame_candidates': found.length,
      'frame_agreed': true,
      'frame_confidence': best.confidence,
      'frame_inliers': best.metrics['num_inliers'] as int?,
      'frame_source': 'single frame',
    });
  }

  final Map<String, dynamic> json;
  String? get mapId => json['map_id'] as String?;
  double get probability => (json['probability'] as num).toDouble();
  double? get sigmaM => (json['sigma_m'] as num?)?.toDouble();
  int get fixes => json['fixes'] as int;
  int get hypotheses => json['hypotheses'] as int;
  double get unknown => (json['unknown'] as num).toDouble();
  Pose? get odomFromMap => _pose('odometry_from_map_transform');
  int get frameCandidates => json['frame_candidates'] as int;
  bool get frameAgreed => json['frame_agreed'] as bool;
  double? get frameConfidence => (json['frame_confidence'] as num?)?.toDouble();
  int? get frameInliers => json['frame_inliers'] as int?;
  String? get frameSource => json['frame_source'] as String?;

  Pose? _pose(String key) {
    final j = json[key] as Map<String, dynamic>?;
    return j == null ? null : Pose.fromTransformJson(j);
  }
}

class Localization {
  Localization(this.mapId, this.mapFromCamera, this.confidence, this.latencyMs, this.metrics);
  final String mapId;
  final Pose mapFromCamera; // OpenCV camera axes (x right, y down, z forward) in the map's frame
  final double confidence;
  final int latencyMs;
  final Map<String, dynamic> metrics;
}

// The Placeframe API calls this app uses (same endpoints as the Unity client and the Python tools).
class PlaceframeApi {
  PlaceframeApi(this.config, this.auth, {http.Client? client}) : _client = client ?? newHttpClient();

  final Config config;
  final Auth auth;
  final http.Client _client;

  // The User-Agent names the phone's make, model and OS version; the localization recorder keeps it in the query logs.
  Future<Map<String, String>> _headers() async =>
      {'Authorization': 'Bearer ${await auth.token()}', 'User-Agent': (await PhoneDevice.current()).userAgent()};

  // The sign-in headers, for a client of the map-updater that is not in this class (lib/voice_cloud.dart).
  Future<Map<String, String>> authHeaders() => _headers();

  Uri _uri(String path, [Map<String, String>? query]) => Uri.parse('${config.serverUrl}$path').replace(queryParameters: query);

  Future<dynamic> _get(String path, [Map<String, String>? query]) async {
    final r = await _client.get(_uri(path, query), headers: await _headers());
    return _check(r);
  }

  Future<dynamic> _postJson(String path, Map<String, dynamic> body) async {
    final r = await _client.post(_uri(path),
        headers: {...await _headers(), 'Content-Type': 'application/json'}, body: jsonEncode(body));
    return _check(r);
  }

  dynamic _check(http.Response r) {
    if (r.statusCode >= 400) throw ApiException(r.statusCode, r.body);
    return r.body.isEmpty ? null : jsonDecode(r.body);
  }

  // The account's age category from the phone platform (age_signal.dart): 'adult', 'minor' or 'unknown'. Returns
  // the category that the server keeps (a report of 'unknown' does not change a known one).
  Future<String> putAgeSignal(String category, String source) async {
    final r = await _client.put(_uri('/account/age-signal'),
        headers: {...await _headers(), 'Content-Type': 'application/json'},
        body: jsonEncode({'category': category, 'source': source}));
    return (_check(r) as Map<String, dynamic>)['category'] as String;
  }

  // All maps, or (with a location) the maps with a camera within [radiusMeters] of it.
  Future<List<MapInfo>> maps({double? latitude, double? longitude, double altitude = 0, double? radiusMeters}) async {
    Map<String, String>? query;
    if (latitude != null && longitude != null) {
      final p = ecefFromGeodetic(latitude, longitude, altitude);
      query = {
        'position_x': '${p[0]}',
        'position_y': '${p[1]}',
        'position_z': '${p[2]}',
        'radius': '${radiusMeters ?? config.mapRadiusMeters}',
      };
    }
    final list = await _get('/localization-maps', query) as List<dynamic>;
    final maps = list.map((m) => MapInfo(m as Map<String, dynamic>)).toList();
    final folders = await _folders();
    for (final m in maps) {
      m.folder = folders[m.id] ?? '';
    }
    return maps;
  }

  // Map folders from the optional map-updater (see Config.mapperUrl); none when it is unset or unreachable.
  Future<Map<String, String>> _folders() async {
    if (config.mapperUrl.isEmpty) return {};
    try {
      final r = await _client.get(Uri.parse('${config.mapperUrl}/maps'), headers: await _headers());
      if (r.statusCode != 200) return {};
      return {
        for (final m in (jsonDecode(r.body) as List<dynamic>).cast<Map<String, dynamic>>())
          if (m['id'] is String) m['id'] as String: (m['folder'] as String?) ?? ''
      };
    } catch (_) {
      return {};
    }
  }

  // A reconstruction's 3D points in the map frame (OpenCV axes): x, y, z per point, at most [limit] points (evenly
  // spaced through the list). The response is a little-endian uint32 count, then float32 positions, then colours.
  Future<Float32List?> mapPoints(String reconstructionId, {int limit = 80000}) async {
    final r = await _client.get(_uri('/reconstructions/$reconstructionId/points', {'axis_convention': 'OPENCV'}),
        headers: await _headers());
    if (r.statusCode != 200 || r.bodyBytes.length < 4) return null;
    final b = ByteData.sublistView(r.bodyBytes);
    final count = b.getUint32(0, Endian.little);
    if (r.bodyBytes.length < 4 + count * 12) return null;
    final n = count < limit ? count : limit;
    final out = <double>[];
    for (var k = 0; k < n; k++) {
      final o = 4 + (k * count ~/ n) * 12; // evenly spaced through the list
      out..add(b.getFloat32(o, Endian.little))..add(b.getFloat32(o + 4, Endian.little))..add(b.getFloat32(o + 8, Endian.little));
    }
    return Float32List.fromList(out);
  }

  // One frame of a tracked session: the image, its camera and its odometry pose (OpenCV camera axes, sensor image
  // orientation; the server turns the image upright and accounts for it). [positionHint]: the phone's GPS fix
  // ({latitude, longitude, altitude, horizontal_accuracy}, see positionHint in localization.dart), or none.
  Future<TrackedLocalization> localizeTracked(Uint8List jpeg, Map<String, dynamic> cameraConfig, List<String> mapIds,
      String sessionId, Pose odomFromCamera, {Map<String, dynamic>? positionHint}) async {
    final req = http.MultipartRequest('POST', _uri('/localize/track'))
      ..headers.addAll(await _headers())
      ..fields['map_ids'] = jsonEncode(mapIds)
      ..fields['camera_config'] = jsonEncode(cameraConfig)
      ..fields['session_id'] = sessionId
      ..fields['odometry_from_camera'] = jsonEncode(odomFromCamera.toTransformJson())
      ..files.add(http.MultipartFile.fromBytes('image', jpeg, filename: 'frame.jpg'));
    if (positionHint != null) req.fields['position_hint'] = jsonEncode(positionHint);
    final r = await http.Response.fromStream(await _client.send(req));
    if (r.statusCode >= 400) throw ApiException(r.statusCode, r.body, headers: r.headers);
    return TrackedLocalization(jsonDecode(r.body) as Map<String, dynamic>);
  }

  // [uprightFromCamera]: the turn the server applied to the image (see camera_config orientation); the returned poses
  // are of the turned camera, so composing with it gives the pose of the camera that took the image.
  Future<List<Localization>> localize(Uint8List jpeg, Map<String, dynamic> cameraConfig, List<String> mapIds,
      {Pose uprightFromCamera = const Pose([0, 0, 0, 1], [0, 0, 0])}) async {
    final t = Stopwatch()..start();
    final req = http.MultipartRequest('POST', _uri('/localize'))
      ..headers.addAll(await _headers())
      ..fields['map_ids'] = jsonEncode(mapIds)
      ..fields['camera_config'] = jsonEncode(cameraConfig)
      ..fields['axis_convention'] = 'OPENCV'
      ..files.add(http.MultipartFile.fromBytes('image', jpeg, filename: 'frame.jpg'));
    final r = await http.Response.fromStream(await _client.send(req));
    final latency = t.elapsedMilliseconds;
    if (r.statusCode >= 400) throw ApiException(r.statusCode, r.body, headers: r.headers);
    final list = (jsonDecode(r.body) as List<dynamic>).cast<Map<String, dynamic>>();
    return list.map((m) {
      final tr = m['camera_from_map_transform'] as Map<String, dynamic>;
      final metrics = (m['metrics'] as Map<String, dynamic>?) ?? {};
      return Localization(m['id'] as String, Pose.fromTransformJson(tr).inverse() * uprightFromCamera,
          ((metrics['confidence_loose'] as num?) ?? 0).toDouble(), latency, metrics);
    }).toList();
  }

  // The map-updater's upload API (Config.mapperUrl), the same as the web upload page uses (#728): a phone capture
  // goes up as a tar, then the server checks it, builds a new map or merges it into the user's map nearest to its GPS,
  // publishes the map and serves it for localization. lib/capture_upload.dart sends the pieces.
  //   POST {mapper}/uploads             start or resume: {id, offset, size, resumed, r2: {url, grant, exp}}
  //   PATCH r2.url                      one piece (X-Upload-Grant, Upload-Offset, X-Chunk-SHA256)
  //   GET  {mapper}/uploads?ids=a,b     the status of uploads and of their jobs: {uploads: [...], held}
  Future<Map<String, dynamic>> startUpload(Map<String, dynamic> body) async {
    final r = await _client
        .post(_mapperUri('/uploads'), headers: {...await _headers(), 'Content-Type': 'application/json'}, body: jsonEncode(body))
        .timeout(const Duration(seconds: 60));
    return _check(r) as Map<String, dynamic>;
  }

  // One piece of an upload to the storage URL of startUpload. The grant is the sign-in for this URL: no token is sent
  // there. Returns the status code and the JSON answer (409 and 422 are answers, not errors, for the caller).
  Future<(int, Map<String, dynamic>)> uploadPiece(String url, String grant, int offset, List<int> bytes, String sha256) async {
    final r = await _client
        .patch(Uri.parse(url),
            headers: {
              'X-Upload-Grant': grant,
              'Upload-Offset': '$offset',
              'X-Chunk-SHA256': sha256,
              'Content-Type': 'application/offset+octet-stream',
            },
            body: bytes)
        .timeout(Duration(seconds: 60 + bytes.length ~/ 50000));
    Map<String, dynamic> json = const {};
    try {
      final j = jsonDecode(r.body);
      if (j is Map<String, dynamic>) json = j;
    } catch (_) {}
    return (r.statusCode, json);
  }

  // The status of the user's uploads ({uploads: [...], held}).
  Future<Map<String, dynamic>> uploadStatus(Iterable<String> ids) async {
    final r = await _client
        .get(_mapperUri('/uploads', {'ids': ids.join(',')}), headers: await _headers())
        .timeout(const Duration(seconds: 20));
    return _check(r) as Map<String, dynamic>;
  }

  // Changes the notes of an upload (the web upload page shows them): POST {mapper}/uploads/{id}/info. "" removes them.
  Future<Map<String, dynamic>> uploadInfo(String id, Map<String, dynamic> body) async {
    final r = await _client
        .post(_mapperUri('/uploads/${Uri.encodeComponent(id)}/info'),
            headers: {...await _headers(), 'Content-Type': 'application/json'}, body: jsonEncode(body))
        .timeout(const Duration(seconds: 20));
    return _check(r) as Map<String, dynamic>;
  }

  Uri _mapperUri(String path, [Map<String, String>? query]) {
    if (config.mapperUrl.isEmpty) throw ApiException(0, 'No map server is set in Settings.');
    return Uri.parse('${config.mapperUrl}$path').replace(queryParameters: query);
  }

  // Top-down slices of a map from the map-updater (Config.mapperUrl): grayscale histogram images of its points every
  // `step` metres of height (see the map-updater's mapper/slices.py). Null without a map-updater.
  Future<Map<String, dynamic>?> mapSlices(String mapId) async {
    if (config.mapperUrl.isEmpty) return null;
    final r = await _client.get(Uri.parse('${config.mapperUrl}/maps/$mapId/slices'), headers: await _headers());
    return r.statusCode == 200 ? jsonDecode(r.body) as Map<String, dynamic> : null;
  }

  // The map's vector floor plan from the map-updater (Config.mapperUrl). Null without a map-updater or when no plan
  // is built for the map (404); other failures throw, so the caller can try again.
  Future<FloorPlan?> floorPlan(String mapId) async {
    final j = await floorPlanJson(mapId);
    return j == null ? null : FloorPlan.fromJson(j);
  }

  // The same plan as JSON (the spoken directions read rooms, room links and stairs from it: lib/guidance.dart).
  Future<Map<String, dynamic>?> floorPlanJson(String mapId) async {
    if (config.mapperUrl.isEmpty) return null;
    final r = await _client.get(Uri.parse('${config.mapperUrl}/maps/$mapId/floorplan'), headers: await _headers());
    if (r.statusCode == 404) return null;
    return _check(r) as Map<String, dynamic>;
  }

  // The user's points of interest on a map (task #78, map-updater GET <mapper>/maps/<map id>/pois): a list, or
  // {"pois": [...]}, each with id, name, level and p ([x, z]) or p3. Empty without a map-updater or when the
  // service has none.
  Future<List<Map<String, dynamic>>> pois(String mapId) async {
    if (config.mapperUrl.isEmpty) return const [];
    try {
      final r = await _client.get(Uri.parse('${config.mapperUrl}/maps/$mapId/pois'), headers: await _headers());
      if (r.statusCode != 200) return const [];
      final j = jsonDecode(r.body);
      final list = j is Map ? j['pois'] : j;
      return [for (final p in (list is List ? list : const [])) if (p is Map<String, dynamic>) p];
    } catch (_) {
      return const [];
    }
  }

  // A walking route on the map's floor plan (map-updater POST <mapper>/maps/<map id>/route, schema
  // placeframe.route/1): start and goal are {"level": k, "p": [x, z]}, {"room": "<room id>"} or {"room_name": name};
  // style "direct" or "edges" (along the room edges in open space). Throws ApiException (422: no route).
  Future<Map<String, dynamic>> route(String mapId, Map<String, dynamic> start, Map<String, dynamic> goal, String style) async {
    final r = await _client.post(Uri.parse('${config.mapperUrl}/maps/$mapId/route'),
        headers: {...await _headers(), 'Content-Type': 'application/json'},
        body: jsonEncode({'start': start, 'goal': goal, 'style': style}));
    return _check(r) as Map<String, dynamic>;
  }

  // Renames a room of the map's floor plan (task #344, map-updater PATCH <mapper>/maps/<map id>/rooms/<room id>):
  // the room's spoken name ("label") becomes [name] for every user of the map. Returns the room ({id, level, name,
  // label, auto_label}). Throws ApiException (400: bad name, 404: no such room or map) or a network error.
  Future<Map<String, dynamic>> renameRoom(String mapId, String roomId, String name) async {
    if (config.mapperUrl.isEmpty) throw ApiException(0, 'No map server is set in Settings.');
    final r = await _client
        .patch(Uri.parse('${config.mapperUrl}/maps/${Uri.encodeComponent(mapId)}/rooms/${Uri.encodeComponent(roomId)}'),
            headers: {...await _headers(), 'Content-Type': 'application/json'}, body: jsonEncode({'name': name}))
        .timeout(const Duration(seconds: 20));
    return _check(r) as Map<String, dynamic>;
  }

  // One slice image (PNG), or null.
  Future<Uint8List?> mapSliceImage(String mapId, int k) async {
    final r = await _client.get(Uri.parse('${config.mapperUrl}/maps/$mapId/slices/$k.png'), headers: await _headers());
    return r.statusCode == 200 ? r.bodyBytes : null;
  }

  // One consent record for the audit (lib/consent.dart, POST /consents). The server keeps the first copy of a record
  // id, so a record sent again is not counted twice.
  Future<void> postConsent(Map<String, dynamic> record) async {
    await _postJson('/consents', record);
  }

  // The contribute switch of the uploads (the account's default on the map-updater, GET {map-updater}/quota): true or
  // false (a user who never chose uploads private recordings); null when there is no map-updater.
  Future<bool?> contributeDefault() async {
    if (config.mapperUrl.isEmpty) return null;
    final r = await _client.get(Uri.parse('${config.mapperUrl}/quota'), headers: await _headers());
    final j = _check(r) as Map<String, dynamic>;
    return j['contribute_default'] == true;
  }
}

class ApiException implements Exception {
  ApiException(this.status, this.body, {this.headers = const {}});
  final int status;
  final String body;
  final Map<String, String> headers; // lower-case names (package:http)

  // The server's stable code for programs: {"detail": ..., "extra": {"code": "map_loading"}}. On a 5xx answer the
  // detail is always "Internal Server Error", so the code is the only way to tell the errors apart.
  String? get code {
    try {
      final extra = (jsonDecode(body) as Map<String, dynamic>)['extra'];
      if (extra is Map && extra['code'] is String) return extra['code'] as String;
    } catch (_) {}
    return null;
  }

  // The Retry-After header as the server sent it, or null without one.
  String? get retryAfter {
    for (final e in headers.entries) {
      if (e.key.toLowerCase() == 'retry-after') return e.value;
    }
    return null;
  }

  // The server's explanation ("detail"), or the raw body.
  String get detail {
    try {
      final d = (jsonDecode(body) as Map<String, dynamic>)['detail'];
      if (d is String) return d;
    } catch (_) {}
    return body.isEmpty ? 'HTTP $status' : body;
  }

  @override
  String toString() {
    try {
      final detail = (jsonDecode(body) as Map<String, dynamic>)['detail'];
      if (detail != null) return 'HTTP $status: $detail';
    } catch (_) {}
    return 'HTTP $status';
  }
}
