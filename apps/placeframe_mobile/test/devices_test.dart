import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/devices.dart';
import 'package:placeframe_mobile/voice_command.dart';

import 'devices_fake.dart';

// Task #362: the devices API client and the pairing state machine against the #360 API in memory.
void main() {
  late FakeDevicesServer server;
  late DateTime t;
  late List<(String, String)> said;
  late List<Map<String, dynamic>> events;
  late int vibrations;

  PairingController controller({List<String> maps = const ['map-1']}) => PairingController(
        api: server.api(),
        mapIds: () => maps,
        mapName: (id) => {'map-1': 'Lakehouse', 'map-2': 'Garage'}[id],
        say: (text, key) => said.add((text, key)),
        vibrate: () => vibrations++,
        onEvent: events.add,
        now: () => t,
        autoTimer: false,
      );

  // [n] seconds of the screen's 1 s timer.
  Future<void> seconds(PairingController c, int n) async {
    for (var i = 0; i < n; i++) {
      t = t.add(const Duration(seconds: 1));
      await c.tick();
    }
  }

  setUp(() {
    server = FakeDevicesServer();
    t = DateTime(2026, 11, 30, 10, 15);
    said = [];
    events = [];
    vibrations = 0;
  });

  test('waiting -> paired: says Found and Paired with the maps, vibrates, polls every 2 s', () async {
    final c = controller();
    await c.start();
    expect(c.state, PairState.waiting);
    expect(said.single.$1, PairTexts.ready);
    expect(server.bodies.first, contains('map-1')); // the maps that localization uses now
    expect(c.secondsLeft, 300);
    await seconds(c, 4);
    expect(server.calls.where((x) => x.startsWith('GET /devices/pairings/')).length, 2);
    expect(c.secondsLeft, 296);
    server.deviceReads();
    await seconds(c, 2);
    expect(c.state, PairState.paired);
    expect(c.device!.name, 'Hall camera');
    expect(said.last.$1, 'Found. Paired: Hall camera. It localizes in Lakehouse.');
    expect(vibrations, 1);
    // Paired stops the polls.
    final polls = server.calls.length;
    await seconds(c, 6);
    expect(server.calls.length, polls);
  });

  test('Undo removes the device at once', () async {
    final c = controller();
    await c.start();
    final d = server.deviceReads();
    await seconds(c, 2);
    await c.undo();
    expect(c.state, PairState.undone);
    expect(server.calls.last, 'DELETE /devices/${d['id']}');
    expect(d['revoked_at'], isNotNull);
    expect(said.last.$1, 'Removed: Hall camera.');
    expect(await server.api().list(), isEmpty);
  });

  test('a failed Undo says that the device is still paired', () async {
    final c = controller();
    await c.start();
    server.deviceReads();
    await seconds(c, 2);
    server.failWith = 0;
    await c.undo();
    expect(c.state, PairState.paired);
    expect(said.last.$1, 'No connection to the server. The device is still paired.');
  });

  test('expired: the server says so, or the countdown ends; New code makes a new code', () async {
    final c = controller();
    await c.start();
    server.expireAll();
    await seconds(c, 2);
    expect(c.state, PairState.expired);
    expect(said.last.$1, PairTexts.expired);
    await c.start();
    expect(c.state, PairState.waiting);
    expect(server.pairings.length, 2);
    // No answer from the server at the end of the 5 minutes: expired on the phone.
    t = t.add(const Duration(seconds: 299));
    server.failWith = 0;
    await seconds(c, 1);
    expect(c.secondsLeft, 0);
    expect(c.state, PairState.expired);
  });

  test('hints every 15 s, One minute left, never the code in speech or events', () async {
    final c = controller();
    await c.start();
    await seconds(c, 45);
    final hints = said.where((s) => s.$2 == 'pair:hint').map((s) => s.$1).toList();
    expect(hints, PairTexts.hints);
    await seconds(c, 200);
    expect(said.map((s) => s.$1), contains(PairTexts.oneMinute));
    final code = c.pairing!.code;
    for (final s in said) {
      expect(s.$1.contains(code), isFalse);
    }
    for (final e in events) {
      expect(e.toString().contains(code), isFalse);
    }
    expect(c.pairing.toString().contains(code), isFalse);
    expect(events.first, {'ev': 'pair', 'name': 'starting'});
    expect(events[1], {'ev': 'pair', 'name': 'waiting'});
  });

  test('leaving the screen cancels a waiting code, not a paired one', () async {
    final c = controller();
    await c.start();
    final id = c.pairing!.id;
    c.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(server.calls.last, 'DELETE /devices/pairings/$id');
    expect(server.pairings[id]!['state'], 'cancelled');

    final c2 = controller();
    await c2.start();
    server.deviceReads();
    await seconds(c2, 2);
    final n = server.calls.length;
    c2.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(server.calls.length, n);
  });

  test('a code cancelled by a newer code', () async {
    final c = controller();
    await c.start();
    await server.api().createPairing(const []); // another screen, or another phone of the user
    await seconds(c, 2);
    expect(c.state, PairState.cancelled);
    expect(said.last.$1, PairTexts.cancelled);
  });

  test('errors are said: 503 devices_off, 429, no connection', () async {
    for (final (status, text) in [
      (503, 'This server cannot pair devices yet.'),
      (429, 'Too many codes. Try again later.'),
      (0, 'No connection to the server.'),
    ]) {
      server.failWith = status;
      final c = controller();
      await c.start();
      expect(c.state, PairState.error);
      expect(c.error, text);
      expect(said.last.$1, text);
    }
  });

  test('list: active devices only; rename and maps; remove', () async {
    final api = server.api();
    final a = server.addDevice('Hall camera', maps: ['map-1'], lastSeen: '2026-11-30T10:13:00Z');
    server.addDevice('Old board', revoked: true);
    final list = await api.list();
    expect(list.map((d) => d.name), ['Hall camera']);
    expect(list.single.mapIds, ['map-1']);
    final renamed = await api.update(a['id'] as String, name: 'Kitchen camera');
    expect(renamed.name, 'Kitchen camera');
    expect(server.bodies.last, '{"name":"Kitchen camera"}');
    await api.update(a['id'] as String, mapIds: ['map-2']);
    expect(server.bodies.last, '{"map_ids":["map-2"]}');
    expect((await api.list()).single.mapIds, ['map-2']);
    await api.remove(a['id'] as String);
    expect(await api.list(), isEmpty);
  });

  test('texts: last seen, countdown, the code for the eye and the voice, maps', () {
    final now = DateTime.utc(2026, 11, 30, 10, 15);
    expect(lastSeenText(null, now), 'Not seen yet');
    expect(lastSeenText(now.subtract(const Duration(seconds: 20)), now), 'Last seen just now');
    expect(lastSeenText(now.subtract(const Duration(minutes: 2)), now), 'Last seen 2 minutes ago');
    expect(lastSeenText(now.subtract(const Duration(minutes: 61)), now), 'Last seen 1 hour ago');
    expect(lastSeenText(now.subtract(const Duration(days: 3)), now), 'Last seen 3 days ago');
    expect(countdownText(272), '4:32');
    expect(countdownText(9), '0:09');
    expect(groupedCode('K7Q29XHM'), 'K7Q2 9XHM');
    expect(spokenCode('K7Q29XHM'), 'K, 7, Q, 2. 9, X, H, M.');
    expect(PairTexts.paired('Cam', []), 'Found. Paired: Cam.');
    expect(PairTexts.paired('Cam', ['A', 'B', 'C']), 'Found. Paired: Cam. It localizes in A, B and C.');
  });

  test('the voice command "pair a device"', () {
    for (final s in ['pair a device', 'link a device', 'linked devices', 'Pair a device.', 'please pair my camera', 'add a new device', 'connect a device',
      'devices', 'open devices', 'show me my paired devices', 'pairing', 'set up a board']) {
      expect(isPairCommand(s), isTrue, reason: s);
    }
    for (final s in ['take me to the kitchen', 'pair of shoes', 'where am i', 'add a point', 'repair the device']) {
      expect(isPairCommand(s), isFalse, reason: s);
    }
    expect(VoiceCommand.parse('Pair a device').kind, VoiceCommandKind.pairDevice);
    expect(VoiceCommand.parse('add a device').kind, VoiceCommandKind.pairDevice);
    expect(VoiceCommand.parse('add a point').kind, VoiceCommandKind.addPoint);
    expect(VoiceCommand.parse('add a point called front door').kind, VoiceCommandKind.addPoint);
    expect(VoiceCommand.helpText, contains('Link a device'));
  });
}
