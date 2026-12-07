import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'region_block.dart';

// Points of interest (task #78): named map points that the user drops by voice ("kitchen sink"), kept per map on the
// phone and on the map-updater (GET/POST <mapper>/maps/<map id>/pois, PATCH/DELETE .../pois/<poi id>, schema
// placeframe.pois/1). The phone keeps its own list and a queue of changes that are not uploaded yet, so points can be
// added, renamed and deleted without a connection; the queue uploads in order when the server answers again.
//
// For spoken directions (task #43): PoiStore.forMap(mapId).pois are the destinations, match(phrases) finds the point
// that a spoken phrase names, and poi.routeGoal is the route goal for POST <mapper>/maps/<map id>/route.

class Poi {
  Poi({required this.id, required this.name, required this.p3, this.level, this.created = ''});

  factory Poi.fromJson(Map<String, dynamic> j) => Poi(
        id: j['id'] as String,
        name: (j['name'] as String?) ?? '',
        p3: [for (final v in (j['p3'] as List)) (v as num).toDouble()],
        level: (j['level'] as num?)?.toInt(),
        created: (j['created'] as String?) ?? '',
      );

  final String id;
  final String name;
  final List<double> p3; // the map point [x, y, z] (OpenCV axes): where the phone was when the point was dropped
  final int? level; // index into the floor plan's levels; null when the map has no floor plan
  final String created;

  double get x => p3[0];
  double get y => p3[1];
  double get z => p3[2];
  // The point on its level as the route service reads it ([x, z] of the map frame).
  List<double> get p => [p3[0], p3[2]];
  // The route goal: the point and its level. The map-updater also accepts {"poi": id}; the point works with every
  // route service and with points that are not uploaded yet.
  Map<String, dynamic> get routeGoal => level == null ? {'p3': p3} : {'level': level, 'p': p};

  Poi renamed(String n) => Poi(id: id, name: n, p3: p3, level: level, created: created);

  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'p3': p3, 'level': level, 'created': created};

  // Straight-line distance on the floor plane (x, z), metres.
  double distanceTo(List<double> q) => math.sqrt(math.pow(q[0] - x, 2) + math.pow(q[2] - z, 2));
}

// The map-updater calls for points of interest. A failure throws PoiServerException (with the HTTP status) or the
// client's network error.
abstract class PoiClient {
  bool get available; // false: no server is set, so the points stay on the phone
  Future<List<Poi>> list(String mapId);
  Future<Poi> create(String mapId, Poi poi);
  Future<Poi> rename(String mapId, String id, String name);
  Future<void> delete(String mapId, String id);
}

class PoiServerException implements Exception {
  PoiServerException(this.status, this.body);
  final int status;
  final String body;
  // The server will refuse the same request again (bad input, gone): drop it instead of retrying.
  bool get permanent => status == 400 || status == 404 || status == 409 || status == 422;
  @override
  String toString() => 'HTTP $status: $body';
}

class MapperPoiClient implements PoiClient {
  MapperPoiClient({required this.baseUrl, required this.token, http.Client? client}) : _client = client ?? newHttpClient();

  final String Function() baseUrl; // Config.mapperUrl, e.g. https://host/mapper/api
  final Future<String> Function() token;
  final http.Client _client;
  static const timeout = Duration(seconds: 20);

  @override
  bool get available => baseUrl().isNotEmpty;

  @override
  Future<List<Poi>> list(String mapId) async {
    final r = await _client.get(_uri(mapId), headers: await _headers()).timeout(timeout);
    final j = _check(r);
    final list = j is Map ? j['pois'] : j;
    return [for (final p in (list is List ? list : const [])) if (p is Map<String, dynamic>) Poi.fromJson(p)];
  }

  @override
  Future<Poi> create(String mapId, Poi poi) async {
    final r = await _client
        .post(_uri(mapId), headers: await _headers(json: true),
            body: jsonEncode({'id': poi.id, 'name': poi.name, 'p3': poi.p3, 'level': poi.level}))
        .timeout(timeout);
    return Poi.fromJson(_check(r) as Map<String, dynamic>);
  }

  @override
  Future<Poi> rename(String mapId, String id, String name) async {
    final r = await _client
        .patch(_uri(mapId, id), headers: await _headers(json: true), body: jsonEncode({'name': name}))
        .timeout(timeout);
    return Poi.fromJson(_check(r) as Map<String, dynamic>);
  }

  @override
  Future<void> delete(String mapId, String id) async {
    _check(await _client.delete(_uri(mapId, id), headers: await _headers()).timeout(timeout));
  }

  Uri _uri(String mapId, [String? id]) =>
      Uri.parse('${baseUrl()}/maps/${Uri.encodeComponent(mapId)}/pois${id == null ? '' : '/${Uri.encodeComponent(id)}'}');

  Future<Map<String, String>> _headers({bool json = false}) async =>
      {'Authorization': 'Bearer ${await token()}', if (json) 'Content-Type': 'application/json'};

  dynamic _check(http.Response r) {
    if (r.statusCode >= 400) throw PoiServerException(r.statusCode, r.body);
    return r.body.isEmpty ? null : jsonDecode(r.body);
  }
}

// Where the phone keeps each map's points and change queue (a JSON string per key).
abstract class PoiStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

class PrefsPoiStorage implements PoiStorage {
  @override
  Future<String?> read(String key) async => (await SharedPreferences.getInstance()).getString(key);
  @override
  Future<void> write(String key, String value) async => (await SharedPreferences.getInstance()).setString(key, value);
}

class MemoryPoiStorage implements PoiStorage {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
}

// Upload state of a map's points, for the screen and the spoken notices.
enum PoiSync { idle, uploading, offline }

class PoiStore extends ChangeNotifier {
  PoiStore(this.mapId, {required this.client, required this.storage, this.autoRetry = true}) {
    ready = _load();
  }

  // The app sets these once (lib/main.dart); forMap gives one store per map that uses them.
  static PoiClient? defaultClient;
  static PoiStorage defaultStorage = PrefsPoiStorage();
  static final Map<String, PoiStore> _stores = {};

  static PoiStore forMap(String mapId) => _stores.putIfAbsent(
      mapId, () => PoiStore(mapId, client: defaultClient, storage: defaultStorage)..refresh());

  // Forgets the stores of forMap (tests, or a new login).
  static void resetAll() {
    for (final s in _stores.values) {
      s.dispose();
    }
    _stores.clear();
  }

  final String mapId;
  final PoiClient? client; // null: the phone keeps the points only (no map-updater configured)
  final PoiStorage storage;
  final bool autoRetry;
  late final Future<void> ready; // the saved points are loaded
  List<Poi> _pois = [];
  final List<Map<String, dynamic>> _queue = []; // {op: create|rename|delete, ...}, oldest first
  Map<String, dynamic>? _current; // the change being uploaded
  PoiSync sync = PoiSync.idle;
  String? lastError;
  // Called when the queue could not upload (once per run of failures) and when it uploaded after failures.
  void Function(bool online)? onConnectionChange;
  Timer? _retry;
  Duration _retryDelay = _firstRetry;
  Future<bool>? _flushing;
  bool _disposed = false;
  static const _firstRetry = Duration(seconds: 5), _maxRetry = Duration(minutes: 5);

  List<Poi> get pois => List.unmodifiable(_pois);
  bool get uploads => client?.available ?? false;
  int get pendingUploads => _queue.length;
  String get _key => 'pois/$mapId';

  Future<void> _load() async {
    final s = await storage.read(_key);
    if (s == null) return;
    final j = jsonDecode(s) as Map<String, dynamic>;
    _pois = [for (final p in (j['pois'] as List? ?? const [])) Poi.fromJson(p as Map<String, dynamic>)];
    _queue.addAll([for (final q in (j['queue'] as List? ?? const [])) Map<String, dynamic>.from(q as Map)]);
    if (_queue.isNotEmpty) unawaited(flush());
  }

  Future<void> _save() => storage.write(_key, jsonEncode({'pois': _pois, 'queue': _queue}));

  Poi? byId(String id) => _pois.where((p) => p.id == id).firstOrNull;

  // A new point at [p3] on [level]. Saved on the phone at once; uploaded in the background.
  Future<Poi> add(String name, List<double> p3, {int? level}) async {
    await ready;
    final poi = Poi(id: newPoiId(), name: cleanPoiName(name), p3: List.of(p3), level: level,
        created: DateTime.now().toUtc().toIso8601String());
    _pois.add(poi);
    _queue.add({'op': 'create', 'poi': poi.toJson()});
    await _changed();
    return poi;
  }

  Future<Poi?> rename(String id, String name) async {
    await ready;
    final i = _pois.indexWhere((p) => p.id == id);
    if (i < 0) return null;
    final poi = _pois[i] = _pois[i].renamed(cleanPoiName(name));
    final create = _pendingCreate(id);
    if (create != null) {
      create['poi'] = poi.toJson(); // not uploaded yet: upload it with the new name
    } else {
      _queue.removeWhere((q) => !identical(q, _current) && q['op'] == 'rename' && q['id'] == id);
      _queue.add({'op': 'rename', 'id': id, 'name': poi.name});
    }
    await _changed();
    return poi;
  }

  Future<Poi?> remove(String id) async {
    await ready;
    final poi = byId(id);
    if (poi == null) return null;
    _pois.removeWhere((p) => p.id == id);
    final uploaded = _pendingCreate(id) == null;
    _queue.removeWhere((q) => !identical(q, _current) && _opId(q) == id);
    if (uploaded) _queue.add({'op': 'delete', 'id': id});
    await _changed();
    return poi;
  }

  // The queued create of [id] that is not uploading now (a change to it can still go into the same upload).
  Map<String, dynamic>? _pendingCreate(String id) =>
      _queue.where((q) => !identical(q, _current) && q['op'] == 'create' && _opId(q) == id).firstOrNull;

  static String _opId(Map<String, dynamic> q) => q['op'] == 'create' ? (q['poi'] as Map)['id'] as String : q['id'] as String;

  Future<void> _changed() async {
    await _save();
    if (!_disposed) notifyListeners();
    unawaited(flush());
  }

  // The server's list, with the changes not uploaded yet applied on top. Keeps the phone's list when offline.
  Future<void> refresh() async {
    await ready;
    final c = client;
    if (c == null || !c.available) return;
    await flush();
    try {
      final server = await c.list(mapId);
      if (_queue.isNotEmpty) return; // a change came in meanwhile; the next refresh merges it
      _pois = server;
      await _save();
      if (!_disposed) notifyListeners();
    } catch (e) {
      lastError = '$e';
    }
  }

  // Uploads the queued changes in order. True when nothing is left to upload.
  Future<bool> flush() => _flushing ??= _flush().whenComplete(() => _flushing = null);

  Future<bool> _flush() async {
    await ready;
    final c = client;
    if (c == null || !c.available || _disposed) return _queue.isEmpty;
    final wasOffline = sync == PoiSync.offline;
    if (_queue.isNotEmpty) _setSync(PoiSync.uploading);
    while (_queue.isNotEmpty && !_disposed) {
      final op = _current = _queue.first;
      try {
        switch (op['op']) {
          case 'create':
            await c.create(mapId, Poi.fromJson(Map<String, dynamic>.from(op['poi'] as Map)));
          case 'rename':
            await c.rename(mapId, op['id'] as String, op['name'] as String);
          case 'delete':
            await c.delete(mapId, op['id'] as String);
        }
      } on PoiServerException catch (e) {
        if (!e.permanent) return _failed(e, wasOffline);
        lastError = '$e'; // refused for good (for example a point deleted elsewhere): drop the change
      } catch (e) {
        return _failed(e, wasOffline);
      } finally {
        _current = null;
      }
      _queue.remove(op);
      await _save();
    }
    _retry?.cancel();
    _retryDelay = _firstRetry;
    _setSync(PoiSync.idle);
    if (wasOffline) onConnectionChange?.call(true);
    return true;
  }

  bool _failed(Object e, bool wasOffline) {
    lastError = '$e';
    _setSync(PoiSync.offline);
    if (!wasOffline) onConnectionChange?.call(false);
    if (autoRetry && !_disposed) {
      _retry?.cancel();
      _retry = Timer(_retryDelay, flush);
      _retryDelay = _retryDelay * 2 > _maxRetry ? _maxRetry : _retryDelay * 2;
    }
    return false;
  }

  void _setSync(PoiSync s) {
    if (sync == s) return;
    sync = s;
    if (!_disposed) notifyListeners();
  }

  // The point that a spoken phrase names (the recognizer's phrases, best first): the same name, then a name inside
  // the phrase or the phrase inside a name ("take me to the kitchen sink"), then the closest spelling.
  Poi? match(List<String> phrases) {
    final named = [for (final p in _pois) (p, normalizePoiName(p.name))]..sort((a, b) => b.$2.length.compareTo(a.$2.length));
    for (final phrase in phrases) {
      final q = normalizePoiName(phrase);
      if (q.isEmpty) continue;
      final exact = named.where((n) => n.$2 == q).firstOrNull;
      if (exact != null) return exact.$1;
    }
    for (final phrase in phrases) {
      final q = normalizePoiName(phrase);
      if (q.isEmpty) continue;
      final inside = named.where((n) => n.$2.isNotEmpty && (' $q '.contains(' ${n.$2} ') || ' ${n.$2} '.contains(' $q ')));
      if (inside.isNotEmpty) return inside.first.$1;
    }
    (Poi, double)? best;
    for (final phrase in phrases) {
      final q = normalizePoiName(phrase);
      for (final (p, n) in named) {
        final s = similarity(q, n);
        if (s >= 0.75 && (best == null || s > best.$2)) best = (p, s);
      }
    }
    return best?.$1;
  }

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    super.dispose();
  }
}

// A random id (128 bits, hex): the phone picks it, so a retried upload creates the point only once.
String newPoiId() {
  final r = math.Random.secure();
  return [for (var i = 0; i < 16; i++) r.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
}

String cleanPoiName(String s) {
  final t = s.trim().split(RegExp(r'\s+')).join(' ');
  return t.length > 80 ? t.substring(0, 80) : t;
}

// Lower case, no punctuation, no leading "the", "my", "a" or "an".
String normalizePoiName(String s) {
  final words = s.toLowerCase().replaceAll(RegExp(r"[^\p{L}\p{N}\s']", unicode: true), ' ').split(RegExp(r'\s+'))
    ..removeWhere((w) => w.isEmpty);
  while (words.isNotEmpty && const {'the', 'my', 'a', 'an'}.contains(words.first)) {
    words.removeAt(0);
  }
  return words.join(' ');
}

// 1 - edit distance / longer length.
double similarity(String a, String b) {
  if (a.isEmpty || b.isEmpty) return 0;
  var prev = List<int>.generate(b.length + 1, (j) => j);
  for (var i = 1; i <= a.length; i++) {
    final cur = List<int>.filled(b.length + 1, 0)..[0] = i;
    for (var j = 1; j <= b.length; j++) {
      cur[j] = math.min(math.min(cur[j - 1] + 1, prev[j] + 1), prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1));
    }
    prev = cur;
  }
  return 1 - prev[b.length] / math.max(a.length, b.length);
}

// A spoken command for the points: "add kitchen sink", "list points", "delete kitchen sink",
// "rename kitchen sink to sink". Anything else is a name for a new point.
enum PoiCommandKind { add, list, delete, rename, unknown }

class PoiCommand {
  const PoiCommand(this.kind, [this.name = '', this.newName = '']);
  final PoiCommandKind kind;
  final String name, newName;

  static PoiCommand parse(String phrase) {
    final s = phrase.trim().toLowerCase().replaceAll(RegExp(r'[.!?]+$'), '');
    // 'list' is often heard as 'least', 'lists' or 'listed'.
    if (RegExp(r'^(list|lists|listed|least|read|say|what are|which are|tell me)\b.*\b(points?|places?)\b').hasMatch(s) ||
        const {'list', 'my points', 'points', 'list points', 'list my points'}.contains(s)) {
      return const PoiCommand(PoiCommandKind.list);
    }
    var m = RegExp(r'^(?:rename|change)\s+(?:point\s+)?(.+?)\s+(?:to|as|into)\s+(.+)$').firstMatch(s);
    if (m != null) return PoiCommand(PoiCommandKind.rename, m.group(1)!, m.group(2)!);
    m = RegExp(r'^(?:delete|remove|forget|erase)\s+(?:point\s+)?(.+)$').firstMatch(s);
    if (m != null) return PoiCommand(PoiCommandKind.delete, m.group(1)!);
    // A point is added only with an add word: a misheard command must not become a point (user feedback 11-29).
    m = RegExp(r'^(?:add|save|mark|new point|drop)\s+(?:a\s+)?(?:point\s+)?(?:called\s+|named\s+)?(.+)$').firstMatch(s);
    return m != null ? PoiCommand(PoiCommandKind.add, m.group(1)!) : PoiCommand(PoiCommandKind.unknown, phrase.trim());
  }
}

// What the app says about points: short, friendly sentences.
class PoiSpeech {
  static String count(int n) => n == 0
      ? 'You have no points here.'
      : n == 1
          ? 'You have 1 point here.'
          : 'You have $n points here.';

  static String saved(String name, int n, {String? room}) =>
      'Saved: $name${room == null || room.isEmpty ? '' : ', in $room'}. ${count(n)}';
  static String renamed(String from, String to) => 'Renamed $from to $to.';
  static String deleted(String name, int n) => 'Deleted: $name. ${count(n)}';
  static String notUnderstood(String phrase) => 'I did not understand: $phrase. Say: list points, add and a name, '
      'delete and a name, or rename a name to a new name.';
  static String notFound(String name) => 'I did not find a point called $name. Say "list points" to hear them.';
  static const noName = 'I could not hear a name. Please try again.';
  static const notLocalized = 'Not localized yet, so I cannot place the point. Hold the phone up, and turn slowly.';
  static const noMap = 'Not localized in a map yet. Start localizing first.';
  static const noSpeech = 'Speech recognition is not available on this phone. Please type the name.';
  static const offline = 'No connection. Your points are safe on the phone. I will upload them later.';
  static const online = 'Your points are uploaded.';

  // "You have 2 points: kitchen sink, 3 metres away; front door, 12 metres away."
  static String list(List<Poi> pois, {List<double>? here}) {
    if (pois.isEmpty) return '${count(0)} Tap "Add a point" to save one.';
    final sorted = List.of(pois);
    if (here != null) sorted.sort((a, b) => a.distanceTo(here).compareTo(b.distanceTo(here)));
    final items = [
      for (final p in sorted) here == null ? p.name : '${p.name}, ${away(p.distanceTo(here))}',
    ];
    return '${pois.length == 1 ? 'You have 1 point' : 'You have ${pois.length} points'}: ${items.join('; ')}.';
  }

  static String away(double d) {
    final m = d < 1 ? 1 : d.round();
    return m == 1 ? '1 metre away' : '$m metres away';
  }
}
