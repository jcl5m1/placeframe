// Task #344 (user issue 20261129-190905-8cca42: "it's not clear how to rename a room"): Rename for rooms and points in
// the list of places (pencil button, long press, TalkBack action), a text dialog that shows a failure, and the voice
// command "rename <room> to <new name>" with a spoken confirmation.
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:placeframe_mobile/floorplan.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/navigate.dart';
import 'package:placeframe_mobile/poi.dart';
import 'package:placeframe_mobile/poi_view.dart';
import 'package:placeframe_mobile/voice.dart';
import 'package:placeframe_mobile/voice_command.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'guidance_test.dart' show planJson;

class _Voice extends Voice {
  final spoken = <String>[];
  @override
  Future<bool> speak(String text, String id, {double rate = 1.0}) async {
    spoken.add(text);
    onDone?.call(id); // every text ends at once
    return true;
  }

  @override
  Future<void> stop() async {}
  @override
  Future<void> vibrate(List<int> pattern) async {}
  @override
  Future<Map<String, dynamic>> ttsInfo() async => const {};
  @override
  Future<void> keepScreenOn(bool on) async {}
}

class _Rig {
  _Rig(this.nav, this.voice);
  final NavigationController nav;
  final _Voice voice;
  final requests = <(String, String, String)>[];
  Object? fail; // the next rename request throws this
  final renamed = <(String, String, String)>[];
}

Future<_Rig> _rig() async {
  SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.invalid'});
  final config = await Config.load();
  PoiStore.resetAll();
  PoiStore.defaultClient = null;
  PoiStore.defaultStorage = MemoryPoiStorage();
  final v = _Voice();
  final nav = NavigationController(api: PlaceframeApi(config, Auth(config)), config: config, voice: v);
  nav.setPlan('map-${DateTime.now().microsecondsSinceEpoch}', planJson());
  final rig = _Rig(nav, v);
  nav.roomRenamer = (mapId, roomId, name) async {
    rig.requests.add((mapId, roomId, name));
    final f = rig.fail;
    if (f != null) {
      rig.fail = null;
      throw f;
    }
    return {'id': roomId, 'label': name, 'label_source': 'user'};
  };
  nav.onRoomRenamed = (m, r, n) => rig.renamed.add((m, r, n));
  return rig;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('voice commands for a rename', () {
    for (final (s, name, newName) in [
      ('rename bedroom 2 to office', 'bedroom 2', 'office'),
      ('Rename the kitchen to pantry.', 'the kitchen', 'pantry'),
      ('call this room the office', 'this room', 'the office'),
      ('name this room guest room', 'this room', 'guest room'),
    ]) {
      final c = VoiceCommand.parse(s);
      expect((c.kind, c.text, c.newName), (VoiceCommandKind.renamePoint, name, newName), reason: s);
    }
    expect(VoiceCommand.helpText, contains('Rename a room'));
  });

  test('a user name: said as written, certain, found by its words', () {
    final plan = NavPlan.fromJson(planJson());
    final room = plan.roomById('L0_room_2')!;
    expect((room.spoken, room.unsure), ('bathroom 1', false));
    room
      ..label = "Anna's bathroom"
      ..userNamed = true;
    expect(room.spoken, "Anna's bathroom");
    room.label = 'office';
    expect(room.spoken, 'the office');
    expect(plan.findRooms('the office').first.room.id, 'L0_room_2');
    room.label = 'my office';
    expect((room.spoken, plan.findRooms('my office').first.room.id), ('my office', 'L0_room_2'));
    // The room type stays: "a bathroom" still finds it.
    expect(plan.findRooms('bathroom').map((t) => t.room.id), contains('L0_room_2'));
  });

  test('the top-down view shows a user name', () {
    final json = planJson();
    ((json['levels'] as List)[0]['rooms'] as List)[0]
      ..['label'] = 'front hall'
      ..['label_source'] = 'user';
    final plan = FloorPlan.fromJson(json);
    expect(plan.levels[0].rooms[0].label, 'front hall');
    expect(PlanRoom.rename(plan, 'L0_room_1', 'pantry'), isTrue);
    expect(plan.levels[0].rooms[1].label, 'pantry');
    expect(PlanRoom.rename(plan, 'nope', 'x'), isFalse);
  });

  test('rename a room: the server, the plan, the top-down view and a spoken confirmation', () async {
    final rig = await _rig();
    final nav = rig.nav, kitchen = nav.plan!.roomById('L0_room_1')!;
    expect(await nav.renameRoom(kitchen, '  walk-in   pantry '), isNull);
    expect(rig.requests.single, (nav.mapId!, 'L0_room_1', 'walk-in pantry'));
    expect(rig.renamed.single, (nav.mapId!, 'L0_room_1', 'walk-in pantry'));
    expect((kitchen.label, kitchen.name, kitchen.userNamed), ('walk-in pantry', 'kitchen', true));
    expect(rig.voice.spoken.last, 'Renamed the kitchen to the walk-in pantry.');
    expect(nav.destinations().map((d) => d.label), contains('walk-in pantry'));
  });

  test('a failed rename keeps the name and says why', () async {
    final rig = await _rig();
    final nav = rig.nav, kitchen = nav.plan!.roomById('L0_room_1')!;
    rig.fail = ApiException(404, '{"detail": "no such room"}');
    final problem = await nav.renameRoom(kitchen, 'pantry');
    expect(problem, startsWith('Could not rename the kitchen. The map server does not know this room.'));
    expect(rig.voice.spoken.last, problem);
    expect(kitchen.label, 'kitchen');
    rig.fail = Exception('SocketException: no route');
    expect(await nav.renameRoom(kitchen, 'pantry'), contains('no connection'));
    expect(await nav.renameRoom(kitchen, '   '), NavigationController.renameNoName);
    expect(rig.renamed, isEmpty);
  });

  test('which room a spoken rename means', () async {
    final rig = await _rig();
    final nav = rig.nav;
    expect(nav.roomToRename('the kitchen').room?.id, 'L0_room_1');
    expect(nav.roomToRename('bathroom two').room?.id, 'L1_room_0');
    expect(nav.roomToRename('room bathroom 1').room?.id, 'L0_room_2');
    final two = nav.roomToRename('bathroom');
    expect(two.room, isNull);
    expect(two.problem, startsWith('There are 2 rooms called bathroom.'));
    final here = nav.roomToRename('this room');
    expect(here.room, isNull);
    expect(here.problem, startsWith('I do not know which room you are in.'));
    final none = nav.roomToRename('garage');
    expect((none.room, none.problem), (null, null));
  });

  testWidgets('voice: "rename kitchen to pantry" renames the room; a point name wins', (tester) async {
    final rig = (await tester.runAsync(_rig))!;
    final nav = rig.nav;
    final store = PoiStore.forMap(nav.mapId!);
    await tester.runAsync(() => store.add('stove', [11, -1.3, 3], level: 0));
    final pois = PoiActions(mapId: () => nav.mapId, where: () => null, listen: (_) async => const [],
        say: (t) => rig.voice.spoken.add(t));
    final commands = VoiceCommands(nav: nav, pois: pois);
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      ctx = c;
      return const SizedBox();
    })));
    await tester.runAsync(() => commands.run(ctx, ['rename kitchen to pantry']));
    expect(nav.plan!.roomById('L0_room_1')!.label, 'pantry');
    expect(rig.voice.spoken, contains('Renamed the kitchen to the pantry.'));
    await tester.runAsync(() => commands.run(ctx, ['rename stove to cooker']));
    expect(store.pois.single.name, 'cooker');
    expect(rig.requests.length, 1);
    await tester.runAsync(() => commands.run(ctx, ['rename bathroom to spa']));
    expect(rig.voice.spoken.last, startsWith('There are 2 rooms called bathroom.'));
    await tester.runAsync(() => commands.run(ctx, ['rename garage to shed']));
    expect(rig.voice.spoken.last, startsWith('I did not find a room or a point called garage.'));
  });

  testWidgets('the list of places: pencil button, dialog with the current name, Save, the new name', (tester) async {
    final rig = await tester.runAsync(_rig);
    final nav = rig!.nav;
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(home: DestinationScreen(nav: nav)));
    expect(find.bySemanticsLabel('Rename kitchen'), findsOneWidget);
    await tester.tap(find.byTooltip('Rename kitchen'));
    await tester.pumpAndSettle();
    expect(find.text('Rename kitchen'), findsOneWidget); // the dialog title
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, 'kitchen');
    await tester.enterText(find.byType(TextField), 'pantry');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.byType(RenameDialog), findsNothing);
    expect(rig.requests.single.$3, 'pantry');
    expect(find.text('pantry'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a failure shows in the dialog, which stays open; Cancel keeps the name', (tester) async {
    final rig = await tester.runAsync(_rig);
    final nav = rig!.nav;
    rig.fail = ApiException(403, 'forbidden');
    await tester.pumpWidget(MaterialApp(home: DestinationScreen(nav: nav)));
    await tester.longPress(find.text('kitchen'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'pantry');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Could not rename the kitchen. You cannot change this map.'), findsOneWidget);
    expect(find.byType(RenameDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(RenameDialog), findsNothing);
    expect(nav.plan!.roomById('L0_room_1')!.label, 'kitchen');
  });

  testWidgets('TalkBack: the place has a Rename action', (tester) async {
    final rig = await tester.runAsync(_rig);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(home: DestinationScreen(nav: rig!.nav)));
    final node = tester.getSemantics(find.bySemanticsLabel(RegExp(r'^kitchen')).first);
    final data = node.getSemanticsData();
    expect(data.hint, 'Starts directions. Long press to rename');
    expect(data.hasAction(SemanticsAction.longPress), isTrue);
    expect(data.customSemanticsActionIds, isNotEmpty);
    semantics.dispose();
  });
}
