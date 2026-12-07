import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'guidance.dart';
import 'navigate.dart';
import 'poi.dart';
import 'poi_view.dart';
import 'sim.dart';
import 'voice_tools.dart';

// The services of the voice tools (work items #561, #568): one function for each tool of assets/voice/tools.json.
// The string matcher (lib/voice_command.dart), a language model back end (lib/voice_llm.dart), the buttons and the
// tests call the same functions. Every sentence is made here or by the guidance engine, never by a model: numbers
// come from the engine, the floor plan and the points.
class PlaceServices {
  PlaceServices({required this.nav, required this.pois, this.pairDevice, this.importFromCamera, this.importStatus,
      this.openSettings, this.currentMap});

  final NavigationController nav;
  final PoiActions pois;
  final void Function(BuildContext context)? pairDevice; // opens Pair a device (#362)
  final void Function(BuildContext context)? importFromCamera; // opens Import from camera
  final void Function(BuildContext context)? importStatus; // opens Import status
  final void Function(BuildContext context)? openSettings;
  final MapInfo? Function()? currentMap; // the map the phone is localized in, with its name and folder

  // Runs one call that the code rules accepted (or that the string matcher made). [said]: the recognizer's texts,
  // for the place matcher. Calls of the string matcher may leave a name empty: then the app asks for it, as the
  // buttons do (navigate_to: "Where would you like to go?", add_point: "Name this point").
  Future<void> run(BuildContext context, ToolCall c, {List<String> said = const []}) async {
    switch (c.name) {
      case 'where_am_i':
        nav.whereAmI();
      case 'describe_surroundings':
        describeSurroundings();
      case 'navigate_to':
        if (!nav.ready) return say(noPlan);
        final place = c.arg('place');
        if (place.isEmpty) {
          await nav.speakDestination();
        } else {
          await nav.resolveSpoken([place, ...said]);
        }
      case 'find_place':
        if (!nav.ready) return say(noPlan);
        await nav.findPlace([c.arg('place'), ...said]);
      case 'stop_navigation':
        stopNavigation();
      case 'repeat':
        repeat();
      case 'route_status':
        routeStatus();
      case 'list_places':
        listPlaces(pointsOnly: c.args['only'] == 'points');
      case 'add_point':
        final name = c.arg('name');
        await pois.add(context, name.isEmpty ? null : name);
      case 'rename_place':
        await rename(context, c.arg('place'), c.arg('new_name'));
      case 'delete_point':
        await pois.handle(context, PoiCommand(PoiCommandKind.delete, c.arg('place')));
      case 'map_info':
        mapInfo();
      case 'set_speech':
        setSpeech(c.arg('change'));
      case 'open_screen':
        openScreen(context, c.arg('screen'));
      case 'help':
        say(helpText);
      case 'cannot_help':
        say(cannotHelpText(c.arg('reason')));
      default:
        // ask_user is the voice command router's (it listens for the answer); an unknown name never gets here.
        Sim.event({'ev': 'tool_not_run', 'tool': c.name});
    }
  }

  void stopNavigation() {
    if (nav.destination == null) return say('There are no directions to stop.');
    // An answer to a command, so always said (the Stop directions button's confirmation is verbose only).
    nav.stopRoute(say: false);
    say('Directions stopped.');
  }

  void repeat() {
    if (nav.guiding) return nav.repeat();
    final last = nav.speaker.history.firstOrNull;
    say(last ?? 'There is nothing to repeat. $notUnderstoodHint');
  }

  // "How much further?": the distance left and the next step, from the guidance engine.
  void routeStatus() {
    final e = nav.engine, r = e?.route;
    Sim.event({'ev': 'route_status', 'guiding': nav.guiding});
    if (e == null || r == null || nav.destination == null) return say('No directions are running.');
    if (e.state == GuidanceState.arrived) return say(e.nextInstruction());
    if (!e.certain) return say('Position uncertain. Stop, and point the phone forward.');
    say('${metres(r.totalM - e.s)} left. ${e.nextInstruction()}');
  }

  // "What is around me?": the room, then up to 3 rooms or points near the user, nearest first, with the distance and
  // the clock direction (when the phone's facing is known).
  void describeSurroundings() {
    final e = nav.engine, h = nav.here, plan = nav.plan;
    if (e == null || plan == null) return say(noPlan);
    if (h == null || !e.certain) {
      Sim.event({'ev': 'describe_surroundings', 'known': false});
      return say('Position unknown. Hold the phone up, with the camera to the front.');
    }
    final here = plan.roomAt(h.$1, h.$2).room;
    final near = <Destination>[
      ...nav.poiDestinations(),
      ...nav.destinations().where((d) => d.room == null || d.room!.id != here?.id),
    ].where((d) => d.distance != null && d.distance! <= maxNearMetres && d.level == h.$1).toList()
      ..sort((a, b) => a.distance!.compareTo(b.distance!));
    final room = here == null ? 'You are not in a named room.' : 'You are in ${here.spoken}.';
    // Up to 3 places, nearest first, while the answer stays short (at most [maxWords] words).
    final parts = <String>[], said = <String>[];
    for (final d in near.take(3)) {
      final dir = e.clockTo(d.goal);
      final part = '${d.spoken}, ${metres(d.distance!)}${dir == null ? '' : ', $dir'}';
      if ('$room Near you: ${[...parts, part].join('; ')}.'.split(' ').length > maxWords) break;
      parts.add(part);
      said.add(d.label);
    }
    Sim.event({'ev': 'describe_surroundings', 'known': true, 'room': here?.label, 'near': said});
    say(parts.isEmpty ? '$room Nothing else is near.' : '$room Near you: ${parts.join('; ')}.');
  }

  static const maxWords = 25;
  static const maxNearMetres = 15.0;

  // "List points" (the string matcher: the points only, as before); a model's list_places: the points and rooms.
  void listPlaces({bool pointsOnly = false}) {
    pois.sayList();
    if (pointsOnly) return;
    final rooms = <String>{for (final d in nav.destinations()) d.label};
    if (rooms.isNotEmpty) say('Rooms: ${rooms.take(12).join(', ')}.');
  }

  // "Which map is this?": the map's name and folder.
  void mapInfo() {
    final m = currentMap?.call();
    Sim.event({'ev': 'map_info', 'map': m?.id});
    if (m == null) return say('No map is in use. Start localizing first.');
    say(m.folder.isEmpty ? 'You are in the map ${m.name}.' : 'You are in the map ${m.name}, in the folder ${m.folder}.');
  }

  // "Speak slower", "be brief": the speech rate and the verbose speech setting, saved at once.
  void setSpeech(String change) {
    final config = nav.config;
    switch (change) {
      case 'slower':
      case 'faster':
        final before = config.speechRate;
        final rate = (before + (change == 'slower' ? -rateStep : rateStep)).clamp(minRate, maxRate).toDouble();
        config.speechRate = rate;
        nav.speaker.rate = rate;
        say(rate == before ? 'This is already the ${change == 'slower' ? 'slowest' : 'fastest'} rate.' : 'OK, $change.');
      case 'brief':
        config.verboseSpeech = false;
        say('OK, brief.');
      case 'verbose':
        config.verboseSpeech = true;
        say('OK, verbose.');
    }
    Sim.event({'ev': 'set_speech', 'change': change, 'rate': config.speechRate, 'verbose': config.verboseSpeech});
  }

  static const rateStep = 0.2, minRate = 0.6, maxRate = 2.5;

  void openScreen(BuildContext context, String screen) {
    switch (screen) {
      case 'pair_device':
        final open = pairDevice;
        if (open == null) return say('Pairing is not available here. Open Settings, then Linked Devices.');
        open(context);
      case 'import_from_camera':
        final open = importFromCamera;
        if (open == null) return say('Import from camera is not available on this device.');
        // The screen says its first step itself.
        open(context);
      case 'import_status':
        final open = importStatus;
        if (open == null) return say('Import is not available on this device.');
        say('Import status.');
        open(context);
      case 'settings':
        final open = openSettings;
        if (open == null) return say('Open Settings with the button at the top of the screen.');
        say('Settings.');
        open(context);
    }
  }

  // "rename <name> to <new name>" (task #344): a point with exactly that name, else a room ("this room" is the room
  // the user is in), else a point with a similar name. The result is said.
  Future<void> rename(BuildContext context, String name, String newName) async {
    final store = pois.current;
    final q = normalizePoiName(name);
    if (store != null && store.pois.any((p) => normalizePoiName(p.name) == q)) {
      return pois.handle(context, PoiCommand(PoiCommandKind.rename, name, newName));
    }
    final r = nav.roomToRename(name);
    final room = r.room;
    if (room != null) {
      await nav.renameRoom(room, newName);
      return;
    }
    if (r.problem != null) return say(r.problem!);
    if (store != null && store.match([name]) != null) {
      return pois.handle(context, PoiCommand(PoiCommandKind.rename, name, newName));
    }
    say('I did not find a room or a point called $name. Open Rooms and places to see the names.');
  }

  // The words the commands say aloud (simple English, short).
  static const helpText = 'You can say: Where am I. Take me to the kitchen, or to one of your points. '
      'Where is the kitchen. How much further. What is around me. Stop directions. Repeat. '
      'Add a point, and then its name. List points. Delete a point. '
      'Rename a room or a point, for example: rename bedroom 2 to office. Speak slower, or faster. '
      'Link a device. Import from camera. Import status. Or say feedback, and then what to report. The buttons below the microphone do the same.';
  static const notUnderstoodHint = 'Say help to hear what you can say.';

  static String cannotHelpText(String reason) => switch (reason) {
        'cannot_see' => 'I cannot see obstacles, traffic or text. I can tell you where you are and guide you to a place in this map.',
        'not_supported' => 'I cannot do that yet. $notUnderstoodHint',
        _ => 'I cannot help with that. I can tell you where you are and guide you to a place in this map.',
      };

  void say(String text) => nav.speaker.say(Cue(nav.speaker.now, CueKind.info, text, priority: 3));

  static const noPlan = 'Directions need the floor plan of this map. Wait until the phone knows where you are.';
}
