import 'package:material_ui/material_ui.dart';

import 'dart:async';

import 'api.dart';
import 'devices.dart';
import 'guidance.dart';
import 'navigate.dart';
import 'place_services.dart';
import 'poi.dart';
import 'poi_view.dart';
import 'sim.dart';
import 'voice.dart';
import 'voice_llm.dart';
import 'voice_tools.dart';

// The big microphone button at the top of the Localize tab (task #318): one button for every spoken request. The
// user says a command in their own words; "help" (and many other ways to ask, "what can you do?", "what can I say?")
// says the list of commands. Voice feedback ("feedback, ...") is handled by Voice.listen before this.
// #567, #568: findPlace ("where is the fridge"), routeStatus ("how much further"), describeSurroundings ("what is
// around me"), mapInfo ("which map is this"), setSpeech ("speak slower"), cannotHelp ("is my way clear").
enum VoiceCommandKind { help, whereAmI, getDirections, goTo, findPlace, stopDirections, repeat, listPoints, addPoint,
  deletePoint, renamePoint, pairDevice, importFromCamera, importStatus, routeStatus, describeSurroundings, mapInfo,
  setSpeech, cannotHelp, unknown }

class VoiceCommand {
  const VoiceCommand(this.kind, [this.text = '', this.newName = '']);
  final VoiceCommandKind kind;
  // goTo, findPlace: the place; addPoint, deletePoint, renamePoint: the point name; setSpeech: slower, faster, brief or
  // verbose; cannotHelp: the reason (cannot_see); unknown: the phrase
  final String text;
  final String newName; // renamePoint

  // The words the commands say aloud (simple English, short).
  static const helpText = PlaceServices.helpText;
  static const notUnderstoodHint = PlaceServices.notUnderstoodHint;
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
      r"where\s+is\s+(?:this|here)|location|position"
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
      r"how\s+do\s+i\s+get\s+to|how\s+can\s+i\s+get\s+to|show\s+me\s+(?:the\s+way\s+to)?"
      r")\s+(.+?)(?:\s+please)?\s*$");

  // #567: "where is the fridge", "find the bathroom", "is there a kitchen", "how far is the sofa": the app says where
  // it is and asks "Do you want directions?".
  static final _find = RegExp(r"^(?:(?:please|ok|okay|can\s+you|could\s+you)\s+)?(?:"
      r"where\s+is|where's|wheres|where\s+are|where\s+can\s+i\s+find|find|locate|is\s+there\s+(?:a|an|any)|"
      r"how\s+far\s+(?:away\s+)?is|show\s+me\s+where\s+(?:is)?"
      r")\s+(.+?)(?:\s+(?:is|please))?\s*$");

  // #568: the new answers.
  static final _routeStatus = RegExp(r"^(?:(?:please|ok|okay|so)\s+)?(?:"
      r"how\s+(?:much\s+)?(?:further|farther)(?:\s+(?:is\s+it|to\s+go|now|still|left|do\s+i\s+(?:have\s+to\s+)?(?:go|walk)))*|"
      r"how\s+far\s+(?:is\s+it|away\s+is\s+it|to\s+go|now|still|left)(?:\s+(?:now|still|left))*|"
      r"how\s+(?:much\s+)?(?:longer|long\s+(?:is\s+it|to\s+go|still))|how\s+much\s+is\s+left|"
      r"are\s+we\s+(?:there|close)\s+yet|(?:what(?:'s|\s+is)\s+)?(?:the\s+)?next(?:\s+(?:step|instruction|turn))?|"
      r"what\s+(?:do\s+i\s+do|now)\s+next|(?:distance|metres|meters)\s+(?:left|remaining|to\s+go)|route\s+status"
      r")\s*$");
  static final _around = RegExp(r"^(?:(?:please|ok|okay)\s+)?(?:"
      r"what(?:'s|\s+is|\s+are)\s+(?:around|near|nearby|close\s+to|close\s+by|next\s+to)(?:\s+(?:me|here|us))?|"
      r"what(?:'s|\s+is)\s+(?:here|nearby|close\s+by)|(?:describe|tell\s+me)\s+(?:my|the|about\s+the)\s+(?:surroundings|area|room)|"
      r"what\s+(?:places|rooms|things|points)\s+are\s+(?:around|near|nearby|close)(?:\s+(?:me|here))?|"
      r"(?:look\s+)?around\s+me|surroundings|nearby|what\s+can\s+i\s+find\s+(?:around|near)\s+(?:me|here)"
      r")\s*$");
  static final _mapInfo = RegExp(r"^(?:(?:please|ok|okay)\s+)?(?:"
      r"(?:which|what)\s+(?:map|building)(?:\s+(?:is\s+this|am\s+i\s+in|are\s+we\s+in|is\s+it|is\s+in\s+use))?|"
      r"what(?:'s|\s+is)\s+(?:the\s+)?(?:name\s+of\s+(?:the|this)\s+)?(?:map|building)(?:\s+name)?|"
      r"(?:map|building)\s+(?:name|info)|where\s+is\s+this\s+map"
      r")\s*$");
  static final _speech = {
    'slower': RegExp(r"^(?:(?:please|ok|okay|can\s+you|could\s+you)\s+)?(?:(?:speak|talk|say\s+it|go)\s+)?(?:a\s+(?:bit|little)\s+)?"
        r"(?:slower|more\s+slowly|slowly)(?:\s+please)?$|^(?:please\s+)?slow\s+down(?:\s+please)?$|^(?:you(?:'re|\s+are)\s+)?(?:talking\s+|speaking\s+)?too\s+fast$"),
    'faster': RegExp(r"^(?:(?:please|ok|okay|can\s+you|could\s+you)\s+)?(?:(?:speak|talk|say\s+it|go)\s+)?(?:a\s+(?:bit|little)\s+)?"
        r"(?:faster|quicker|more\s+quickly)(?:\s+please)?$|^(?:please\s+)?speed\s+up(?:\s+please)?$|^(?:you(?:'re|\s+are)\s+)?(?:talking\s+|speaking\s+)?too\s+slow(?:ly)?$"),
    'brief': RegExp(r"^(?:(?:please|ok|okay)\s+)?(?:be\s+(?:brief|briefer|quiet|quieter|short|shorter)|less\s+(?:talking|speech|detail|details)|"
        r"(?:you\s+)?talk\s+too\s+much|brief\s+(?:speech|mode)|(?:turn\s+)?(?:off|stop)\s+verbose(?:\s+speech)?)(?:\s+please)?$"),
    'verbose': RegExp(r"^(?:(?:please|ok|okay)\s+)?(?:(?:be\s+)?(?:more\s+)?verbose(?:\s+(?:speech|mode))?|more\s+(?:detail|details|talking|speech)|"
        r"(?:turn\s+)?on\s+verbose(?:\s+speech)?)(?:\s+please)?$"),
  };
  // "Is my way clear?": the app cannot see; a fixed answer, never a guess.
  static final _cannotSee = RegExp(r"^(?:(?:please|ok|okay|hey)\s+)?(?:"
      r"is\s+(?:my|the)\s+(?:way|path)\s+(?:clear|free|safe)|(?:is\s+there\s+)?anything\s+in\s+(?:my|the)\s+way|"
      r"what(?:'s|\s+is)\s+in\s+front\s+of\s+me|(?:are\s+there\s+|any\s+)(?:any\s+)?obstacles?\b.*|"
      r"read\s+(?:this|the|that)\b.*|what\s+does\s+(?:the|this|that)\s+sign\s+say|is\s+it\s+safe\s+to\s+(?:cross|walk|go)\b.*|"
      r"what\s+colou?r\s+is\b.*|can\s+you\s+see\b.*"
      r")\s*$");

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
    if (_cannotSee.hasMatch(s)) return const VoiceCommand(VoiceCommandKind.cannotHelp, 'cannot_see');
    if (_routeStatus.hasMatch(s)) return const VoiceCommand(VoiceCommandKind.routeStatus);
    if (_around.hasMatch(s)) return const VoiceCommand(VoiceCommandKind.describeSurroundings);
    if (_mapInfo.hasMatch(s)) return const VoiceCommand(VoiceCommandKind.mapInfo);
    for (final e in _speech.entries) {
      if (e.value.hasMatch(s)) return VoiceCommand(VoiceCommandKind.setSpeech, e.key);
    }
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
    final f = _find.firstMatch(s);
    if (f != null) return VoiceCommand(VoiceCommandKind.findPlace, f.group(1)!.trim());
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

// The string matcher as tool calls (work item #561): the 'rules' back end, and the fallback of every other back end.
// Its calls are trusted (not validated as a model's): a name may be empty, and then the app asks for it, as the
// buttons do. Unknown: no call (the caller does what the app did before: a place name alone starts directions).
List<ToolCall> callsFor(VoiceCommand c) => switch (c.kind) {
      VoiceCommandKind.help => const [ToolCall('help')],
      VoiceCommandKind.whereAmI => const [ToolCall('where_am_i')],
      VoiceCommandKind.getDirections => const [ToolCall('navigate_to', {'place': ''})],
      VoiceCommandKind.goTo => [ToolCall('navigate_to', {'place': c.text})],
      VoiceCommandKind.findPlace => [ToolCall('find_place', {'place': c.text})],
      VoiceCommandKind.stopDirections => const [ToolCall('stop_navigation')],
      VoiceCommandKind.repeat => const [ToolCall('repeat')],
      VoiceCommandKind.listPoints => const [ToolCall('list_places', {'only': 'points'})],
      VoiceCommandKind.addPoint => [ToolCall('add_point', {'name': c.text})],
      VoiceCommandKind.deletePoint => [ToolCall('delete_point', {'place': c.text})],
      VoiceCommandKind.renamePoint => [ToolCall('rename_place', {'place': c.text, 'new_name': c.newName})],
      VoiceCommandKind.pairDevice => const [ToolCall('open_screen', {'screen': 'pair_device'})],
      VoiceCommandKind.importFromCamera => const [ToolCall('open_screen', {'screen': 'import_from_camera'})],
      VoiceCommandKind.importStatus => const [ToolCall('open_screen', {'screen': 'import_status'})],
      VoiceCommandKind.routeStatus => const [ToolCall('route_status')],
      VoiceCommandKind.describeSurroundings => const [ToolCall('describe_surroundings')],
      VoiceCommandKind.mapInfo => const [ToolCall('map_info')],
      VoiceCommandKind.setSpeech => [ToolCall('set_speech', {'change': c.text})],
      VoiceCommandKind.cannotHelp => [ToolCall('cannot_help', {'reason': c.text})],
      VoiceCommandKind.unknown => const [],
    };

// The string matcher behind the back end interface (lib/voice_llm.dart): always ready, offline, no time.
class RulesBackend implements LlmBackend {
  @override
  String get id => 'rules';
  @override
  bool get offline => true;
  @override
  Future<bool> ready() async => true;
  @override
  Future<LlmReply> route(LlmRequest request, {required Duration timeout}) async {
    final c = VoiceCommand.parse(request.userText);
    return LlmReply(callsFor(c), backendId: id, raw: c.kind.name);
  }
}

// Listens once and does what was said (#562, design section 6.1):
//  1. voice feedback ("feedback, ...") is handled by Voice.listen before this;
//  2. fast path: stop, repeat, where am I and help use the string matcher and never wait for a model;
//  3. other text goes to the language model back end ([backend]) with a time limit, with a short vibration as the
//     "working" signal; its calls are validated and go through the code rules (lib/voice_tools.dart);
//  4. no back end, the policy 'off', the time limit, an error, or no valid call: the string matcher does what the
//     app did before, with no error message.
// The app keeps the state: a question of the model (ask_user) is said, and the answer is the next request, with the
// question in its context. Every request writes a Sim event 'llm_route'.
class VoiceCommands {
  VoiceCommands({required this.nav, required this.pois, this.pairDevice, this.importFromCamera, this.importStatus,
      this.openSettings, this.currentMap, this.backend, this.fallback, this.assets, VoicePolicy Function()? policy,
      this.timeout = defaultTimeout, this.notice})
      : policy = policy ?? (() => VoicePolicy.off) {
    services = PlaceServices(nav: nav, pois: pois, pairDevice: pairDevice, importFromCamera: importFromCamera,
        importStatus: importStatus, openSettings: openSettings, currentMap: currentMap);
    nav.onOtherCommand = _otherCommand;
  }

  final NavigationController nav;
  final PoiActions pois;
  final void Function(BuildContext context)? pairDevice; // opens Pair a device (#362)
  final void Function(BuildContext context)? importFromCamera; // opens Import from camera
  final void Function(BuildContext context)? importStatus; // opens Import status
  final void Function(BuildContext context)? openSettings;
  final MapInfo? Function()? currentMap;
  late final PlaceServices services;

  // The language model back end for the policy 'cloud' (or 'device'); null: the string matcher only.
  final LlmBackend? backend;
  // The on-device back end, used when [backend] is not ready or does not answer in time (#573); null: none.
  final LlmBackend? fallback;
  final VoiceAssets? assets; // the tool list and the prompt version (assets/voice/)
  final VoicePolicy Function() policy;
  final Duration timeout;
  // Said once before the first request that leaves the phone (VoiceNotice); null: no notice.
  final VoiceNotice? notice;

  // The time limit of a back end request (design section 6.1; Haiku from the lab: 1.8 s for 90 % of the requests).
  static const defaultTimeout = Duration(seconds: 4);
  static const prompt = 'Say a command, or say help';
  static const fastPath = {VoiceCommandKind.stopDirections, VoiceCommandKind.repeat, VoiceCommandKind.whereAmI,
      VoiceCommandKind.help};

  String? pendingQuestion; // a question of the model that waits for its answer (sent as context)
  BuildContext? _context;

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
    _context = context;
    final c = VoiceCommand.fromAlternatives(said);
    final pending = pendingQuestion;
    pendingQuestion = null; // this request answers it; a new question sets it again
    final b = _backendFor(c);
    if (b == null) return _runRules(context, c, said);
    final text = said.first.trim();
    nav.voice.haptic(Haptic.tick); // working
    final sw = Stopwatch()..start();
    final ctx = _voiceContext(pending);
    LlmReply? reply;
    String? error;
    var used = b;
    for (final candidate in [b, if (fallback != null && fallback != b) fallback!]) {
      used = candidate;
      try {
        if (!await candidate.ready().timeout(const Duration(milliseconds: 300), onTimeout: () => false)) {
          error = 'not_ready';
          continue;
        }
        if (!candidate.offline) await notice?.sayOnce(nav.speaker);
        final left = timeout - sw.elapsed;
        reply = await candidate
            .route(LlmRequest(promptVersion: assets!.promptVersion, toolsVersion: assets!.tools.version,
                    context: ctx.text, userText: text), timeout: left)
            .timeout(left);
        error = reply.error;
        if (error == null) break;
      } on TimeoutException {
        error = 'timeout';
        break; // the time is over: no second back end
      } catch (e) {
        error = 'error';
      }
    }
    final v = reply == null || error != null ? const Validated([], 'no_answer') : validateCalls(reply.calls, assets!.tools);
    final actions = v.ok ? CodeRules(ctx.places, rooms: ctx.rooms.toSet()).apply(v.calls, text, pending: pending != null) : const <RuleAction>[];
    final fallbackUsed = !v.ok || actions.any((a) => a is Reject);
    Sim.event({'ev': 'llm_route', 'text': text, 'backend': reply?.backendId ?? used.id, 'policy': policy().name, 'pending': pending,
        'calls': [for (final x in reply?.calls ?? const <ToolCall>[]) x.toJson()],
        'validation': v.problem ?? 'ok', 'error': error,
        'rules': [for (final a in actions) '${a.runtimeType}:${a.call.name}'],
        'ms': sw.elapsedMilliseconds, 'fallback': fallbackUsed, if (reply != null && reply.info.isNotEmpty) 'info': reply.info});
    if (!context.mounted) return;
    if (fallbackUsed) return _runRules(context, c, said);
    for (final a in actions) {
      if (!context.mounted) return;
      if (!await _act(context, a, said)) return;
    }
  }

  // The back end for this request, or null: the string matcher (fast path, policy off, no back end).
  LlmBackend? _backendFor(VoiceCommand c) {
    if (fastPath.contains(c.kind) || assets == null) return null;
    return switch (policy()) {
      VoicePolicy.off => null,
      VoicePolicy.cloud => backend ?? fallback,
      VoicePolicy.device => fallback,
    };
  }

  VoiceContext _voiceContext(String? pending) {
    final rooms = <String>{for (final d in nav.destinations()) d.label}.toList();
    final points = [for (final d in nav.poiDestinations()) d.label];
    return VoiceContext(rooms: rooms, points: points, localized: nav.engine?.certain ?? false,
        navigatingTo: nav.destination?.label, pendingQuestion: pending);
  }

  // One action of the code rules; false: stop (a question was asked, the next call does not run).
  Future<bool> _act(BuildContext context, RuleAction a, List<String> said) async {
    final c = a.call;
    switch (a) {
      case RunCall():
        if (c.name == 'ask_user') {
          await _askUser(context, c);
          return false;
        }
        // The place as this map names it, then the user's words, for the matcher.
        final place = a.place;
        await services.run(context, place == null ? c : ToolCall(c.name, {...c.args, 'place': place}), said: said);
        if (_hintAfterTool.contains(c.name)) _hint();
        return true;
      case AskWhich():
        final options = [for (final n in a.options) ..._destination(n)];
        if (options.isEmpty) {
          await services.run(context, c, said: said);
          return false;
        }
        await nav.askWhich(options, find: c.name == 'find_place');
        return false;
      case Confirm():
        final yes = await nav.askYesNo(_confirmText(a));
        if (yes == true && context.mounted) {
          final place = a.place;
          await services.run(context, place == null ? c : ToolCall(c.name, {...c.args, 'place': place}));
        }
        return false;
      case Reject():
        return false;
    }
  }

  List<Destination> _destination(String label) =>
      [...nav.poiDestinations(), ...nav.destinations()].where((d) => d.label == label).take(1).toList();

  String _confirmText(Confirm a) {
    final c = a.call;
    final place = a.place ?? c.arg('place');
    final d = _destination(place).firstOrNull;
    final spoken = d?.spoken ?? place;
    return switch (c.name) {
      'delete_point' => 'Delete the point $place?',
      'rename_place' => 'Rename $spoken to ${c.arg('new_name')}?',
      _ => 'To $spoken?',
    };
  }

  // ask_user: the question with its options (place names of this map only), or the model's short question (fewer
  // than 15 words, no digits), else a fixed question. "Where do you want to go?" is the app's own destination dialog.
  Future<void> _askUser(BuildContext context, ToolCall c) async {
    final places = <String>{for (final d in [...nav.poiDestinations(), ...nav.destinations()]) d.label};
    final options = [for (final o in c.listArg('options')) if (places.contains(o)) o].take(3).toList();
    final q = c.arg('question');
    if (options.length >= 2) {
      await nav.askWhich([for (final o in options) ..._destination(o)]);
      return;
    }
    if (options.isEmpty && RegExp(r"^where\s+(?:do|would)\s+you\s+(?:want|like)\s+to\s+go\b", caseSensitive: false).hasMatch(q)) {
      await services.run(context, const ToolCall('navigate_to', {'place': ''}));
      return;
    }
    final words = q.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
    final question = options.length == 1
        ? 'Do you mean ${_destination(options.first).firstOrNull?.spoken ?? options.first}?'
        : words > 0 && words < 15 && !RegExp(r'\d').hasMatch(q) && q.endsWith('?')
            ? q
            : unclearQuestion;
    List<String> answer;
    try {
      answer = await nav.speaker.ask(Cue(nav.speaker.now, CueKind.info, question, priority: 3, key: 'ask'),
          prompt: question);
    } catch (_) {
      return;
    }
    Sim.event({'ev': 'ask_user', 'question': question, 'phrases': answer});
    if (answer.isEmpty || !context.mounted) return;
    pendingQuestion = question;
    await run(context, answer);
  }

  static const unclearQuestion = 'What do you want to do? Say it in other words.';

  // An answer to a question of the navigation controller that is a full command: it runs (the question ends).
  Future<bool> _otherCommand(List<String> said) async {
    final c = VoiceCommand.fromAlternatives(said);
    final context = _context;
    if (c.kind == VoiceCommandKind.unknown || context == null || !context.mounted) return false;
    await run(context, said);
    return true;
  }

  // The string matcher: what the app did before the back ends, through the same services.
  Future<void> _runRules(BuildContext context, VoiceCommand c, List<String> said) async {
    Sim.event({'ev': 'voice_command', 'kind': c.kind.name, 'text': c.text, 'phrases': said});
    final calls = callsFor(c);
    if (c.kind == VoiceCommandKind.goTo || c.kind == VoiceCommandKind.findPlace ||
        c.kind == VoiceCommandKind.getDirections) {
      if (!nav.ready) return _say(PlaceServices.noPlan);
    }
    if (calls.isEmpty) {
      // A place name alone ("kitchen", "my bed") starts directions; anything else: how to get help.
      if (nav.ready && (nav.ambiguousIn(said) != null || (nav.match(said) ?? nav.clearBest(said)) != null)) {
        await nav.resolveSpoken(said);
      } else {
        _say(VoiceCommand.notUnderstood(c.text));
      }
      return;
    }
    for (final call in calls) {
      // "take me to X": the place, then the recognizer's texts, for the matcher.
      final extra = c.kind == VoiceCommandKind.goTo || c.kind == VoiceCommandKind.findPlace ? said : const <String>[];
      await services.run(context, call, said: extra);
    }
    // Verbose speech only (lib/speech_level.dart): after a command that is done here, the way to the commands list.
    if (_hintAfter.contains(c.kind)) _hint();
  }

  void _hint() =>
      nav.speaker.say(Cue(nav.speaker.now, CueKind.info, VoiceCommand.notUnderstoodHint, priority: 1, key: 'hint'));

  // "rename <name> to <new name>" (task #344).
  Future<void> rename(BuildContext context, String name, String newName) => services.rename(context, name, newName);

  static const _hintAfter = {VoiceCommandKind.stopDirections, VoiceCommandKind.repeat, VoiceCommandKind.listPoints};
  static const _hintAfterTool = {'stop_navigation', 'repeat', 'list_places'};

  void _say(String text) => nav.speaker.say(Cue(nav.speaker.now, CueKind.info, text, priority: 3));
}

// The one-time notice before the first spoken request that goes to the cloud (the user's decision N of 2026-12-07:
// 'notice'). Said once for each install: Config.voiceNoticeGiven keeps that it was said. A request to the model on
// the phone or to the string matcher leaves the phone with nothing, so it never says the notice.
class VoiceNotice {
  VoiceNotice({required this.given, required this.setGiven, this.enabled = true});
  final bool Function() given;
  final void Function() setGiven;
  final bool enabled;

  static const text = 'Note: your spoken requests go as text to the Placeframe server and a cloud language model, '
      'with the place names of this map. Audio, images and your position are not sent.';

  Future<void> sayOnce(Speaker speaker) async {
    if (!enabled || given()) return;
    setGiven();
    Sim.event({'ev': 'voice_notice'});
    speaker.say(Cue(speaker.now, CueKind.info, text, priority: 3, key: 'notice'));
  }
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
