import 'package:material_ui/material_ui.dart';

import 'guidance.dart';
import 'devices.dart';
import 'navigate.dart';
import 'poi.dart';
import 'poi_view.dart';
import 'sim.dart';

// The big microphone button at the top of the Localize tab (task #318): one button for every spoken request. The
// user says a command in their own words; "help" (and many other ways to ask, "what can you do?", "what can I say?")
// says the list of commands. Voice feedback ("feedback, ...") is handled by Voice.listen before this.
enum VoiceCommandKind { help, whereAmI, getDirections, goTo, stopDirections, repeat, listPoints, addPoint, deletePoint,
  renamePoint, pairDevice, importFromCamera, importStatus, unknown }

class VoiceCommand {
  const VoiceCommand(this.kind, [this.text = '', this.newName = '']);
  final VoiceCommandKind kind;
  final String text; // goTo: the place; addPoint, deletePoint, renamePoint: the point name; unknown: the phrase
  final String newName; // renamePoint

  // The words the commands say aloud (simple English, short).
  static const helpText = 'You can say: Where am I. Take me to the kitchen, or to one of your points. '
      'Stop directions. Repeat. Add a point, and then its name. List points. Delete a point. '
      'Rename a room or a point, for example: rename bedroom 2 to office. '
      'Link a device. Import from camera. Import status. Or say feedback, and then what to report. The buttons below the microphone do the same.';
  static const notUnderstoodHint = 'Say help to hear what you can say.';
  static String notUnderstood(String phrase) =>
      phrase.isEmpty ? 'I did not understand. $notUnderstoodHint' : 'I did not understand: $phrase. $notUnderstoodHint';

  // Ways to ask for help: "help", "help me", "what can you do", "what can I say", "what are the commands", "how does
  // this work", "how do I use this app", "what are my options", "tell me the commands", "instructions", "menu".
  static final _help = RegExp(
      r"^(?:(?:please|hey|ok|okay)\s+)?(?:"
      r"help(?:\s+me)?(?:\s+please)?|i\s+need\s+help|can\s+you\s+help(?:\s+me)?|"
      r"(?:what|which)\s+(?:can|could|do|does|should)\s+(?:you|i|we|it|this(?:\s+app)?)\s+(?:do|say|ask|use)\b.*|"
      r"what\s+(?:are|is)\s+(?:the|my|your|all\s+the)?\s*(?:commands?|options?|choices|features?|instructions?|things\s+i\s+can\s+(?:say|do))\b.*|"
      r"what\s+(?:commands?|options?|features?)\b.*|"
      r"(?:tell|show|give|read)\s+(?:me\s+)?(?:the\s+|your\s+|all\s+)?(?:commands?|options?|features?|instructions?|help)\b.*|"
      r"(?:tell|show)\s+me\s+what\s+(?:you|i)\s+can\s+(?:do|say)\b.*|"
      r"how\s+(?:does|do)\s+(?:this|it|the\s+app|this\s+app|i\s+use\s+(?:this|it|the\s+app|this\s+app))(?:\s+work)?\b.*|"
      r"how\s+(?:can|do)\s+(?:you|i)\s+(?:help|use)\b.*|"
      r"(?:list|say)\s+(?:the\s+|all\s+)?commands?|commands?|options?|instructions?|menu|"
      r"what\s+do\s+i\s+do(?:\s+now)?|what\s+now|i\s+am\s+lost\s+how\s+does\s+this\s+work"
      r")\s*$");

  static final _where = RegExp(r"^(?:(?:please|hey|ok|okay)\s+)?(?:"
      r"where\s+am\s+i(?:\s+now)?|where\s+are\s+we(?:\s+now)?|what\s+room\s+(?:am\s+i|is\s+this|are\s+we)\s*(?:in)?|"
      r"(?:tell|say)\s+(?:me\s+)?where\s+i\s+am|my\s+(?:location|position)|(?:what\s+is\s+|what's\s+)?my\s+(?:location|position)|"
      r"where\s+is\s+(?:this|here)|what\s+is\s+(?:around|near)\s+me|what's\s+(?:around|near)\s+me|location|position"
      r")\s*$");

  static final _stop = RegExp(r"^(?:(?:please|ok|okay)\s+)?(?:"
      r"stop(?:\s+the)?(?:\s+(?:directions?|navigation|navigating|guidance|route|guiding))?(?:\s+please)?|"
      r"(?:cancel|end|quit|exit)(?:\s+the)?\s+(?:directions?|navigation|route|guidance)|cancel"
      r")\s*$");

  static final _repeat = RegExp(r"^(?:(?:please|ok|okay)\s+)?(?:"
      r"repeat(?:\s+(?:that|it|the\s+(?:last\s+)?instruction|please))?|say\s+(?:that|it)\s+again|again|"
      r"what\s+(?:was\s+that|did\s+you\s+say)|(?:i\s+)?(?:didn't|did\s+not)\s+(?:hear|get)\s+(?:that|it)|pardon|sorry"
      r")\s*$");

  static final _getDirections = RegExp(r"^(?:(?:please|ok|okay)\s+)?(?:"
      r"(?:get|give\s+me|i\s+(?:want|need|would\s+like)|start)\s+(?:the\s+)?(?:directions?|navigation)|directions?|"
      r"navigate|navigation|take\s+me\s+somewhere|i\s+want\s+to\s+go\s+somewhere"
      r")\s*$");

  // "take me to the kitchen", "directions to my bed", "go to the stove", "navigate to bedroom 2", "where is the sofa",
  // "how do I get to the toilet", "find the fridge", "I want to go to the bathroom".
  static final _goTo = RegExp(r"^(?:(?:please|ok|okay|can\s+you)\s+)?(?:"
      r"(?:take|bring|guide|lead|get)\s+me\s+(?:to|into|back\s+to)|(?:get\s+|give\s+me\s+)?directions?\s+(?:to|for)|"
      r"(?:go|walk|navigate|head)\s+(?:to|into|back\s+to)|i(?:\s+want|\s+need|\s+would\s+like|'d\s+like)\s+to\s+(?:go|get|walk)\s+(?:to|into)|"
      r"where\s+is|where's|how\s+do\s+i\s+get\s+to|how\s+can\s+i\s+get\s+to|find|show\s+me\s+(?:the\s+way\s+to)?"
      r")\s+(.+?)(?:\s+please)?\s*$");

  // "import from camera", "import recordings", "import from my Insta360", "copy the recordings from the camera".
  static final _import = RegExp(r"^(?:(?:please|ok|okay)\s+)?(?:"
      r"(?:start\s+(?:the\s+|an\s+)?)?import(?:\s+(?:the\s+|my\s+)?(?:recordings?|videos?|files?))?"
      r"(?:\s+from\s+(?:the\s+|my\s+)?(?:camera|insta\s*360|insta))?|"
      r"(?:copy|get|load|download)\s+(?:the\s+|my\s+)?(?:recordings?|videos?|files?)\s+from\s+(?:the\s+|my\s+)?(?:camera|insta\s*360|insta)|"
      r"camera\s+import"
      r")(?:\s+please)?\s*$");

  // "import status", "upload status", "how is the import", "show the uploads".
  static final _importStatus = RegExp(r"^(?:(?:please|ok|okay)\s+)?(?:"
      r"(?:(?:show|open|what\s+is|what's)\s+(?:me\s+)?(?:the\s+|my\s+)?)?(?:import|upload|copy)s?\s+(?:status|state|progress|list|queue)|"
      r"how\s+is\s+(?:the\s+|my\s+)?(?:import|upload)(?:\s+going)?|"
      r"(?:show|open)\s+(?:me\s+)?(?:the\s+|my\s+)?(?:uploads|imports)|uploads|status\s+of\s+(?:the\s+|my\s+)?(?:import|upload)"
      r")(?:\s+please)?\s*$");

  static String _clean(String phrase) =>
      phrase.trim().toLowerCase().replaceAll(RegExp(r'[.!?,]+'), '').replaceAll('’', "'").replaceAll(RegExp(r'\s+'), ' ');

  static VoiceCommand parse(String phrase) {
    final s = _clean(phrase);
    if (s.isEmpty) return const VoiceCommand(VoiceCommandKind.unknown);
    if (_help.hasMatch(s)) return const VoiceCommand(VoiceCommandKind.help);
    if (_where.hasMatch(s)) return const VoiceCommand(VoiceCommandKind.whereAmI);
    if (_stop.hasMatch(s)) return const VoiceCommand(VoiceCommandKind.stopDirections);
    if (_repeat.hasMatch(s)) return const VoiceCommand(VoiceCommandKind.repeat);
    if (_getDirections.hasMatch(s)) return const VoiceCommand(VoiceCommandKind.getDirections);
    if (_importStatus.hasMatch(s)) return const VoiceCommand(VoiceCommandKind.importStatus);
    if (_import.hasMatch(s)) return const VoiceCommand(VoiceCommandKind.importFromCamera);
    if (isPairCommand(s)) return const VoiceCommand(VoiceCommandKind.pairDevice); // #362, before "add a point"
    // "call this room the office", "name this room office": a rename of the room the user is in (task #344).
    final here = RegExp(r"^(?:call|name)\s+(this\s+room|this|here|the\s+room\s+i(?:\s+am|'m)\s+in)\s+(.+)$").firstMatch(s);
    if (here != null) return VoiceCommand(VoiceCommandKind.renamePoint, here.group(1)!, here.group(2)!);
    // The points commands before "take me to": "add a point called front door", "list my points".
    final p = PoiCommand.parse(s);
    switch (p.kind) {
      case PoiCommandKind.list:
        return const VoiceCommand(VoiceCommandKind.listPoints);
      case PoiCommandKind.rename:
        return VoiceCommand(VoiceCommandKind.renamePoint, p.name, p.newName);
      case PoiCommandKind.delete:
        return VoiceCommand(VoiceCommandKind.deletePoint, p.name);
      case PoiCommandKind.add:
        // "add a point" alone: the name is asked next.
        final name = RegExp(r'^(?:a\s+)?(?:new\s+)?(?:point|place|spot)(?:\s+here)?$').hasMatch(p.name) ||
                p.name == 'this' || p.name == 'here' || p.name == 'this place' || p.name == 'this spot'
            ? ''
            : p.name;
        return VoiceCommand(VoiceCommandKind.addPoint, name);
      case PoiCommandKind.unknown:
        break;
    }
    if (const {'add a point', 'new point', 'add point', 'save a point', 'mark a point', 'save this place'}.contains(s)) {
      return const VoiceCommand(VoiceCommandKind.addPoint);
    }
    final m = _goTo.firstMatch(s);
    if (m != null) return VoiceCommand(VoiceCommandKind.goTo, m.group(1)!.trim());
    return VoiceCommand(VoiceCommandKind.unknown, phrase.trim());
  }

  // The first of the recognizer's alternatives that is a command; else unknown with the best alternative.
  static VoiceCommand fromAlternatives(List<String> said) {
    for (final s in said) {
      final c = parse(s);
      if (c.kind != VoiceCommandKind.unknown) return c;
    }
    return VoiceCommand(VoiceCommandKind.unknown, said.map((s) => s.trim()).where((s) => s.isNotEmpty).firstOrNull ?? '');
  }
}

// Listens once and does what was said, with the directions ([nav]) and the points ([pois]).
class VoiceCommands {
  VoiceCommands({required this.nav, required this.pois, this.pairDevice, this.importFromCamera, this.importStatus});
  final NavigationController nav;
  final PoiActions pois;
  final void Function(BuildContext context)? pairDevice; // opens Pair a device (#362)
  final void Function(BuildContext context)? importFromCamera; // opens Import from camera
  final void Function(BuildContext context)? importStatus; // opens Import status

  static const prompt = 'Say a command, or say help';

  Future<void> listen(BuildContext context) async {
    List<String> said;
    try {
      said = await nav.voice.listen(prompt: prompt);
    } catch (_) {
      return _say('Speech recognition is not available on this phone. Use the buttons below the microphone.');
    }
    if (said.isEmpty) {
      if (!nav.voice.lastWasFeedback) _say('I did not hear anything. $prompt.');
      return;
    }
    if (!context.mounted) return;
    await run(context, said);
  }

  Future<void> run(BuildContext context, List<String> said) async {
    final c = VoiceCommand.fromAlternatives(said);
    Sim.event({'ev': 'voice_command', 'kind': c.kind.name, 'text': c.text, 'phrases': said});
    switch (c.kind) {
      case VoiceCommandKind.help:
        _say(VoiceCommand.helpText);
      case VoiceCommandKind.whereAmI:
        nav.whereAmI();
      case VoiceCommandKind.stopDirections:
        if (nav.destination == null) return _say('There are no directions to stop.');
        // An answer to a command, so always said (the Stop directions button's confirmation is verbose only).
        nav.stopRoute(say: false);
        _say('Directions stopped.');
      case VoiceCommandKind.repeat:
        if (nav.guiding) return nav.repeat();
        final last = nav.speaker.history.firstOrNull;
        _say(last ?? 'There is nothing to repeat. ${VoiceCommand.notUnderstoodHint}');
      case VoiceCommandKind.getDirections:
        if (!nav.ready) return _say(_noPlan);
        await nav.speakDestination();
      case VoiceCommandKind.goTo:
        if (!nav.ready) return _say(_noPlan);
        await nav.resolveSpoken([c.text, ...said]);
      case VoiceCommandKind.listPoints:
        pois.sayList();
      case VoiceCommandKind.addPoint:
        await pois.add(context, c.text.isEmpty ? null : c.text);
      case VoiceCommandKind.deletePoint:
        await pois.handle(context, PoiCommand(PoiCommandKind.delete, c.text));
      case VoiceCommandKind.renamePoint:
        await rename(context, c.text, c.newName);
      case VoiceCommandKind.pairDevice:
        final open = pairDevice;
        if (open == null) return _say('Pairing is not available here. Open Settings, then Linked Devices.');
        open(context);
      case VoiceCommandKind.importFromCamera:
        final open = importFromCamera;
        if (open == null) return _say('Import from camera is not available on this device.');
        // The screen says its first step itself.
        open(context);
      case VoiceCommandKind.importStatus:
        final open = importStatus;
        if (open == null) return _say('Import is not available on this device.');
        _say('Import status.');
        open(context);
      case VoiceCommandKind.unknown:
        // A place name alone ("kitchen", "my bed") starts directions; anything else: how to get help.
        if (nav.ready && (nav.match(said) ?? nav.clearBest(said)) != null) {
          await nav.resolveSpoken(said);
        } else {
          _say(VoiceCommand.notUnderstood(c.text));
        }
    }
    // Verbose speech only (lib/speech_level.dart): after a command that is done here, the way to the commands list.
    if (_hintAfter.contains(c.kind)) {
      nav.speaker.say(Cue(nav.speaker.now, CueKind.info, VoiceCommand.notUnderstoodHint, priority: 1, key: 'hint'));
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
    if (r.problem != null) return _say(r.problem!);
    if (store != null && store.match([name]) != null) {
      return pois.handle(context, PoiCommand(PoiCommandKind.rename, name, newName));
    }
    _say('I did not find a room or a point called $name. Open Rooms and places to see the names.');
  }

  static const _hintAfter = {VoiceCommandKind.stopDirections, VoiceCommandKind.repeat, VoiceCommandKind.listPoints};

  void _say(String text) => nav.speaker.say(Cue(nav.speaker.now, CueKind.info, text, priority: 3));

  static const _noPlan = 'Directions need the floor plan of this map. Wait until the phone knows where you are.';
}

// The big microphone button (at least 120 dp high), labelled for TalkBack.
class VoiceCommandButton extends StatelessWidget {
  const VoiceCommandButton({super.key, required this.commands});
  final VoiceCommands commands;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    void tap() => commands.listen(context);
    return Semantics(
      button: true,
      label: 'Microphone. Ask or say a command',
      hint: 'Say help to hear what you can say',
      excludeSemantics: true,
      onTap: tap,
      child: SizedBox(
        height: 132,
        child: FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: theme.colorScheme.primary,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
          ),
          onPressed: tap,
          child: const Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(Icons.mic, size: 64),
            SizedBox(height: 4),
            Text('Ask or say a command', style: TextStyle(fontSize: 22), textAlign: TextAlign.center),
          ]),
        ),
      ),
    );
  }
}
