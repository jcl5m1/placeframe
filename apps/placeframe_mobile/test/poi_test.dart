import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:placeframe_mobile/poi.dart';

// A map-updater in memory, with the same rules as mapper/server.py: idempotent create by id, 404 for unknown ids.
class FakeServer implements PoiClient {
  final Map<String, Map<String, Poi>> maps = {};
  bool down = false;
  @override
  bool available = true;
  final List<String> calls = [];

  Map<String, Poi> _m(String id) => maps.putIfAbsent(id, () => {});

  void _check(String what) {
    calls.add(what);
    if (down) throw const SocketException('no network');
  }

  @override
  Future<List<Poi>> list(String mapId) async {
    _check('list');
    return _m(mapId).values.toList();
  }

  @override
  Future<Poi> create(String mapId, Poi poi) async {
    _check('create ${poi.name}');
    return _m(mapId).putIfAbsent(poi.id, () => poi);
  }

  @override
  Future<Poi> rename(String mapId, String id, String name) async {
    _check('rename $name');
    final p = _m(mapId)[id];
    if (p == null) throw PoiServerException(404, 'no such point of interest');
    return _m(mapId)[id] = p.renamed(name);
  }

  @override
  Future<void> delete(String mapId, String id) async {
    _check('delete');
    if (_m(mapId).remove(id) == null) throw PoiServerException(404, 'no such point of interest');
  }
}

void main() {
  group('PoiStore', () {
    test('adds points on the phone and uploads them', () async {
      final server = FakeServer(), storage = MemoryPoiStorage();
      final s = PoiStore('m1', client: server, storage: storage, autoRetry: false);
      final a = await s.add('  kitchen   sink ', [1, -1.4, 2], level: 0);
      await s.add('front door', [5, -1.4, 0], level: 0);
      expect(a.name, 'kitchen sink');
      expect(s.pois.map((p) => p.name), ['kitchen sink', 'front door']);
      expect(await s.flush(), isTrue);
      expect(s.pendingUploads, 0);
      expect(server.maps['m1']!.values.map((p) => p.name), ['kitchen sink', 'front door']);
      expect(server.maps['m1']![a.id]!.level, 0);
      expect(a.routeGoal, {'level': 0, 'p': [1.0, 2.0]});
    });

    test('queues changes while offline and uploads them in order later', () async {
      final server = FakeServer()..down = true, storage = MemoryPoiStorage();
      final events = <bool>[];
      final s = PoiStore('m1', client: server, storage: storage, autoRetry: false)..onConnectionChange = events.add;
      final a = await s.add('sink', [0, 0, 0]);
      final b = await s.add('door', [1, 0, 0]);
      await s.add('table', [2, 0, 0]);
      expect(await s.flush(), isFalse);
      expect(s.sync, PoiSync.offline);
      await s.rename(a.id, 'kitchen sink'); // not uploaded yet: goes into the create
      await s.remove(b.id); // not uploaded yet: nothing to delete on the server
      expect(s.pendingUploads, 2);
      expect(events, [false]);

      // The queue survives a restart of the app.
      final again = PoiStore('m1', client: server, storage: storage, autoRetry: false);
      await again.ready;
      expect(again.pois.map((p) => p.name), ['kitchen sink', 'table']);
      expect(again.pendingUploads, 2);

      server.down = false;
      again.onConnectionChange = events.add;
      again.sync = PoiSync.offline;
      expect(await again.flush(), isTrue);
      expect(events, [false, true]);
      expect(server.maps['m1']!.values.map((p) => p.name), ['kitchen sink', 'table']);
      expect(server.calls.where((c) => c.startsWith('delete')), isEmpty);
    });

    test('renames and deletes uploaded points on the server; a retried upload creates a point once', () async {
      final server = FakeServer(), storage = MemoryPoiStorage();
      final s = PoiStore('m1', client: server, storage: storage, autoRetry: false);
      final a = await s.add('sink', [0, 0, 0]);
      await s.flush();
      await s.flush();
      await s.rename(a.id, 'big sink');
      await s.flush();
      expect(server.maps['m1']![a.id]!.name, 'big sink');
      await s.remove(a.id);
      await s.flush();
      expect(server.maps['m1'], isEmpty);
      expect(server.calls.where((c) => c.startsWith('create')).length, 1);
    });

    test('drops a change that the server refuses for good', () async {
      final server = FakeServer(), storage = MemoryPoiStorage();
      final s = PoiStore('m1', client: server, storage: storage, autoRetry: false);
      final a = await s.add('sink', [0, 0, 0]);
      await s.flush();
      server.maps['m1']!.clear(); // deleted on another phone
      await s.rename(a.id, 'other');
      expect(await s.flush(), isTrue);
      expect(s.pendingUploads, 0);
      expect(s.lastError, contains('404'));
    });

    test('refresh takes the server list', () async {
      final server = FakeServer(), storage = MemoryPoiStorage();
      server.maps['m1'] = {'x': Poi(id: 'x', name: 'stairs', p3: [1, 2, 3], level: 1)};
      final s = PoiStore('m1', client: server, storage: storage, autoRetry: false);
      await s.refresh();
      expect(s.pois.single.name, 'stairs');
      expect(s.pois.single.routeGoal, {'level': 1, 'p': [1.0, 3.0]});
    });

    test('without a server the points stay on the phone', () async {
      final s = PoiStore('m1', client: null, storage: MemoryPoiStorage());
      await s.add('sink', [0, 0, 0]);
      expect(await s.flush(), isFalse);
      expect(s.pois.length, 1);
    });

    test('forMap gives one store per map', () async {
      PoiStore.defaultClient = FakeServer();
      PoiStore.defaultStorage = MemoryPoiStorage();
      addTearDown(PoiStore.resetAll);
      expect(identical(PoiStore.forMap('a'), PoiStore.forMap('a')), isTrue);
      expect(identical(PoiStore.forMap('a'), PoiStore.forMap('b')), isFalse);
    });
  });

  group('match', () {
    late PoiStore s;
    setUp(() async {
      s = PoiStore('m', client: null, storage: MemoryPoiStorage());
      for (final n in ['kitchen sink', 'sink', 'front door', "Anna's desk"]) {
        await s.add(n, [0, 0, 0]);
      }
    });

    String? m(List<String> said) => s.match(said)?.name;

    test('same name, a name inside the phrase, the closest spelling', () {
      expect(m(['Sink']), 'sink');
      expect(m(['the kitchen sink.']), 'kitchen sink');
      expect(m(['take me to the front door please']), 'front door');
      expect(m(["anna's desk"]), "Anna's desk");
      expect(m(['kitchen sync']), 'kitchen sink');
      expect(m(['garage']), isNull);
      expect(m(['nothing', 'front door']), 'front door'); // a later phrase of the recognizer
    });
  });

  group('PoiCommand', () {
    test('parses the spoken commands', () {
      PoiCommand c(String s) => PoiCommand.parse(s);
      expect(c('List points').kind, PoiCommandKind.list);
      expect(c('what are my points?').kind, PoiCommandKind.list);
      expect(c('delete the kitchen sink').kind, PoiCommandKind.delete);
      expect(c('delete the kitchen sink').name, 'the kitchen sink');
      final r = c('Rename kitchen sink to sink');
      expect((r.kind, r.name, r.newName), (PoiCommandKind.rename, 'kitchen sink', 'sink'));
      expect(c('add a point called back door').name, 'back door');
      expect(c('add coffee machine').kind, PoiCommandKind.add);
      expect(c('Coffee machine').kind, PoiCommandKind.unknown); // no add word: not a new point
      expect(c('least points').kind, PoiCommandKind.list);
      expect(c('lists point').kind, PoiCommandKind.list);
    });
  });

  group('PoiSpeech', () {
    test('short sentences', () {
      expect(PoiSpeech.saved('kitchen sink', 3), 'Saved: kitchen sink. You have 3 points here.');
      expect(PoiSpeech.saved('sink', 1, room: 'the kitchen'), 'Saved: sink, in the kitchen. You have 1 point here.');
      expect(PoiSpeech.deleted('sink', 0), 'Deleted: sink. You have no points here.');
      final pois = [Poi(id: 'a', name: 'door', p3: [10, 0, 0]), Poi(id: 'b', name: 'sink', p3: [0, 0, 2])];
      expect(PoiSpeech.list(pois, here: [0, 0, 0]), 'You have 2 points: sink, 2 metres away; door, 10 metres away.');
    });
  });

  group('MapperPoiClient', () {
    test('sends the map-updater requests with the token', () async {
      final seen = <http.Request>[];
      final client = MapperPoiClient(
        baseUrl: () => 'https://h/mapper/api',
        token: () async => 'tok',
        client: MockClient((r) async {
          seen.add(r);
          if (r.method == 'GET') {
            return http.Response(jsonEncode({'schema': 'placeframe.pois/1', 'pois': [
              {'id': 'a', 'name': 'sink', 'p3': [1, 2, 3], 'level': 0},
            ]}), 200);
          }
          if (r.method == 'DELETE') return http.Response(jsonEncode({'ok': true}), r.url.path.endsWith('/gone') ? 404 : 200);
          final body = jsonDecode(r.body) as Map<String, dynamic>;
          return http.Response(jsonEncode({'id': 'a', 'p3': [1, 2, 3], 'level': 0, ...body}), r.method == 'POST' ? 201 : 200);
        }),
      );
      final list = await client.list('map-1');
      expect(list.single.name, 'sink');
      final made = await client.create('map-1', Poi(id: 'a', name: 'sink', p3: [1, 2, 3], level: 0));
      expect(made.id, 'a');
      expect((await client.rename('map-1', 'a', 'big sink')).name, 'big sink');
      await client.delete('map-1', 'a');
      await expectLater(client.delete('map-1', 'gone'),
          throwsA(isA<PoiServerException>().having((e) => e.permanent, 'permanent', isTrue)));
      expect([for (final r in seen) '${r.method} ${r.url.path}'], [
        'GET /mapper/api/maps/map-1/pois',
        'POST /mapper/api/maps/map-1/pois',
        'PATCH /mapper/api/maps/map-1/pois/a',
        'DELETE /mapper/api/maps/map-1/pois/a',
        'DELETE /mapper/api/maps/map-1/pois/gone',
      ]);
      expect(seen.every((r) => r.headers['Authorization'] == 'Bearer tok'), isTrue);
      expect(jsonDecode(seen[1].body), {'id': 'a', 'name': 'sink', 'p3': [1.0, 2.0, 3.0], 'level': 0});
    });
  });
}
