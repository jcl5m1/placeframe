import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/semantics.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';

import 'api.dart';
import 'config.dart';
import 'geo.dart';
import 'guidance.dart';
import 'poi.dart';
import 'poi_view.dart';
import 'server_wait.dart';
import 'sim.dart';
import 'spoken_place.dart';
import 'voice.dart';
import 'voice_feedback.dart';
import 'voice_tools.dart';

// A place to walk to: a room of the floor plan (task #61) or a point of interest the user dropped by voice (#78).
class Destination {
  Destination({required this.label, required this.spoken, required this.level, required this.goal,
      required this.goalSpec, this.distance, this.kind = 'room', this.room, this.name = '', this.poiId});

  factory Destination.room(RoomTarget t) => Destination(
      label: t.areaName != null ? '${t.areaName} area of ${t.room.label}' : t.room.label,
      spoken: t.spoken,
      level: t.room.level,
      goal: t.goal,
      goalSpec: t.areaName != null ? {'level': t.room.level, 'p': [t.goal.x, t.goal.z]} : {'room': t.room.id},
      distance: t.distance,
      room: t.room,
      name: t.room.name);

  final String label, spoken, kind, name;
  final int level;
  final P2 goal;
  final Map<String, dynamic> goalSpec; // the route's goal
  final double? distance;
  final NavRoom? room;
  final String? poiId; // a point of interest: its id (for Rename)
  bool get unsure => room?.unsure ?? false;
}

// A point's name in a sentence: "To the stove, 11 metres", "You have arrived at the stove" (the user says "stove");
// names with their own article or an owner stay as they are ("my bed", "the old desk", "Anna's desk").
String spokenPoi(String name) {
  final n = name.trim();
  if (RegExp(r"^(the|my|our|your|a|an|his|her|their)\b", caseSensitive: false).hasMatch(n) ||
      RegExp(r"'s\b").hasMatch(n)) {
    return n;
  }
  return 'the $n';
}

// Spoken walking directions on the Localize screen (task #43). The controller gets the same poses and tracked
// localizations as the top-down view, asks the map-updater for a route to the chosen room, and speaks the
// engine's cues (lib/guidance.dart). The panel and the destination list are made for TalkBack: every control is a
// labelled button of at least 48 dp, the state line is a live region, nothing needs a gesture or the map.
// Task #345: the camera points at the floor. Of the 1,612 tracked frames of 11-29 (map 43f3fe81), the share with a
// strong match (confidence 0.5 or more) was 25-31 % with the camera 20-35° below the horizon, 4-8 % at 35-60° and
// about 1 % at more than 60°. After an app restart on 11-29 22:23Z the camera was 60-65° down for 2 minutes and no
// frame matched. The camera is "low" after more than [lowDegrees] down for [lowSeconds], and stays low until it is
// less than [raisedDegrees] down.
class LowCamera {
  static const lowDegrees = 45.0, raisedDegrees = 35.0, lowSeconds = 3.0;
  bool low = false;
  double down = 0; // the latest angle, degrees below the horizon
  double? _since;

  // The angle of the camera's optical axis below the horizon, degrees: AR world (y up), OpenCV camera axes (the
  // camera looks along +z).
  static double degreesDown(Pose worldFromCamera) {
    final forwardY = worldFromCamera.rotationMatrix[5];
    return math.asin((-forwardY).clamp(-1.0, 1.0)) * 180 / math.pi;
  }

  bool update(double t, double degreesDown) {
    down = degreesDown;
    if (degreesDown < raisedDegrees) {
      low = false;
      _since = null;
    } else if (degreesDown > lowDegrees) {
      _since ??= t;
      if (t - _since! >= lowSeconds) low = true;
    } else if (!low) {
      _since = null;
    }
    return low;
  }
}

class NavigationController extends ChangeNotifier {
  NavigationController({required this.api, required this.config, Voice? voice}) : voice = voice ?? Voice() {
    speaker = Speaker(this.voice, rate: config.speechRate, progress: () => session?.engine.s);
    speaker.verboseSetting = () => config.verboseSpeech;
    speaker.onBarge = _onBarge; // on after the microphone permission (_ensureMic)
    // The reassurance ("On route, ...") counts the silence from the last text said, also the texts of other screens.
    speaker.onStart = (_) => session?.engine.heard(speaker.now);
    feedback = VoiceFeedback(say: (text) => speaker.say(Cue(speaker.now, CueKind.info, text, priority: 3)));
    this.voice.onFeedback = feedback.handle;
    // Which voice speaks (in the log, for device reports and the emulator tests); the engine needs a moment to bind.
    Timer(const Duration(seconds: 2), () async => Sim.event({'ev': 'tts_info', ...await this.voice.ttsInfo()}));
  }

  final PlaceframeApi api;
  final Config config;
  final Voice voice;
  late final Speaker speaker;
  late final VoiceFeedback feedback;
  String? mapId;
  NavPlan? plan;
  GuidanceSession? session;
  Destination? destination;
  Map<String, dynamic>? _goal;
  bool busy = false; // a route request in flight
  String? error;
  double _t = 0, _lastPoseEvent = -1;
  bool _certain = false; // for the log: when the position becomes certain or uncertain, and the guidance state
  String _state = '';

  bool get ready => session != null;
  bool get guiding => destination != null && session?.engine.route != null;
  GuidanceEngine? get engine => session?.engine;

  // The floor plan of the map the phone is localized in (a new map: a new session). [mapInfo]: the localization map
  // (GET /localization-maps), for the compass directions when the map is placed on the globe.
  void setPlan(String id, Map<String, dynamic> json, {Map<String, dynamic>? mapInfo}) {
    if (id == mapId) return;
    stopRoute(say: false);
    mapId = id;
    plan = NavPlan.fromJson(json);
    session = GuidanceSession(plan!);
    session!.engine.compass = Compass.fromMap(mapInfo, plan!.up);
    Sim.event({'ev': 'plan', 'map_id': id, 'levels': plan!.levels.length});
    loadPois();
    notifyListeners();
  }

  // The user's points of interest (lib/poi.dart): the phone's own list of the map, which also has the points that
  // are not uploaded yet (a point just added, or added offline), refreshed from the map-updater.
  Future<void> loadPois() async {
    final id = mapId;
    if (id == null) return;
    final store = PoiStore.forMap(id);
    await store.refresh();
    if (id == mapId) {
      Sim.event({'ev': 'pois', 'map_id': id, 'names': [for (final p in store.pois) p.name]});
      notifyListeners();
    }
  }

  // The user's points of interest as destinations (the route goal is their point on their level).
  List<Destination> poiDestinations() {
    final p = plan, h = here, id = mapId;
    if (p == null || id == null) return const [];
    final out = <Destination>[];
    for (final poi in PoiStore.forMap(id).pois) {
      if (poi.name.isEmpty) continue;
      final q = P2(poi.x, poi.z);
      final k = poi.level ?? session?.levelOf(poi.p3) ?? 0;
      out.add(Destination(
          label: poi.name, spoken: spokenPoi(poi.name), level: k, goal: q, kind: 'poi', name: normalizePoiName(poi.name),
          poiId: poi.id,
          // The point itself: works with any route service, and with points that are not uploaded yet.
          goalSpec: {'level': k, 'p': [q.x, q.z]},
          distance: h == null ? null : p.distance(h.$1, h.$2, k, q)));
    }
    out.sort((a, b) => (a.distance ?? 0).compareTo(b.distance ?? 0));
    return out;
  }

  // ---------------------------------------------------------------------------------------------- rename (#344)
  // A room's new name goes to the map-updater (for every user of the map); a point's name to the phone's list (it
  // uploads in the background). Both return null when the name is saved, else the problem (also said).
  late Future<Map<String, dynamic>> Function(String mapId, String roomId, String name) roomRenamer = api.renameRoom;
  // After a room rename: the top-down view shows the new name ([mapId], room id, name).
  void Function(String mapId, String roomId, String name)? onRoomRenamed;

  Future<String?> renameRoom(NavRoom room, String name) async {
    final id = mapId, clean = cleanPoiName(name), before = room.spoken;
    if (id == null) return _renameProblem(PoiSpeech.noMap);
    if (clean.isEmpty) return _renameProblem(renameNoName);
    try {
      final r = await roomRenamer(id, room.id, clean);
      room
        ..label = (r['label'] as String?) ?? clean
        ..userNamed = true;
    } on ApiException catch (e) {
      Sim.event({'ev': 'rename_room_failed', 'room': room.id, 'status': e.status});
      return _renameProblem(renameFailed(before, e.status == 0 ? e.detail : _renameReason(e)));
    } catch (e) {
      Sim.event({'ev': 'rename_room_failed', 'room': room.id, 'error': '$e'});
      return _renameProblem(renameFailed(before, 'There is no connection to the map server. Try again later.'));
    }
    Sim.event({'ev': 'rename_room', 'room': room.id, 'label': room.label});
    onRoomRenamed?.call(id, room.id, room.label);
    _sayRenamed(PoiSpeech.renamed(before, room.spoken));
    notifyListeners();
    return null;
  }

  Future<String?> renamePoi(String poiId, String name) async {
    final id = mapId, clean = cleanPoiName(name);
    if (id == null) return _renameProblem(PoiSpeech.noMap);
    if (clean.isEmpty) return _renameProblem(renameNoName);
    final store = PoiStore.forMap(id), before = store.byId(poiId)?.name;
    final poi = await store.rename(poiId, clean);
    if (poi == null) return _renameProblem('This point is gone. It was deleted.');
    Sim.event({'ev': 'rename_poi', 'id': poiId, 'name': poi.name});
    _sayRenamed(PoiSpeech.renamed(before ?? poi.name, poi.name));
    notifyListeners();
    return null;
  }

  // The room a spoken rename means: "this room" or "here" is the room the user is in; else the room whose spoken
  // name is the phrase ("kitchen", "bedroom 2", "the office"), or the only room of that type. Null room: the problem.
  ({NavRoom? room, String? problem}) roomToRename(String phrase) {
    final p = plan;
    if (p == null) return (room: null, problem: 'Renaming a room needs the floor plan of this map.');
    final said = spokenPlace(phrase), q = said.replaceFirst(RegExp(r'^room\s+(?!\d)'), '');
    if (RegExp(r"^(?:the\s+)?(?:this(?:\s+room)?|here|current\s+room|room\s+(?:i\s+am|i'm|we\s+are)\s+in)$").hasMatch(said)) {
      final h = here;
      final r = h == null ? null : p.roomAt(h.$1, h.$2).room;
      return r == null
          ? (room: null, problem: 'I do not know which room you are in. Say the name of the room.')
          : (room: r, problem: null);
    }
    final rooms = [for (final l in p.levels) ...l.rooms];
    final plain = normalizePoiName(q);
    final byLabel = rooms.where((r) => normalizePoiName(r.label) == plain).toList();
    if (byLabel.length == 1) return (room: byLabel.first, problem: null);
    final byName = byLabel.isNotEmpty ? byLabel : rooms.where((r) => normalizePoiName(r.name) == plain).toList();
    if (byName.length == 1) return (room: byName.first, problem: null);
    if (byName.length > 1) {
      final ex = byName.take(2).map((r) => r.label).join(' or ');
      return (room: null, problem: 'There are ${byName.length} rooms called $plain. Say the full name, for example $ex.');
    }
    return (room: null, problem: null); // not a room
  }

  static const renameNoName = 'Write a name first.';
  static String renameFailed(String what, String why) => 'Could not rename $what. $why';

  static String _renameReason(ApiException e) => switch (e.status) {
        400 => e.detail.endsWith('.') ? e.detail : '${e.detail}.',
        401 || 403 => 'You cannot change this map.',
        404 => 'The map server does not know this room. The floor plan was perhaps built again.',
        _ => 'The map server had a problem. Try again later.',
      };

  String _renameProblem(String text) {
    _sayRenamed(text);
    return text;
  }

  void _sayRenamed(String text) => speaker.say(Cue(speaker.now, CueKind.info, text, priority: 3, key: 'rename'));

  // A /localize/track answer for the frame taken at [t] (AR clock).
  double _probability = 0; // the latest tracker probability (the map confidence, said with verbose speech)
  static const _verboseFound = 'loc:verbose_found';
  void onTracked(double t, {required double probability, double? sigmaM, bool frameAgreed = false, Pose? odomFromMap}) {
    _probability = probability;
    session?.onResponse(t, probability: probability, sigmaM: sigmaM, frameAgreed: frameAgreed, odomFromMap: odomFromMap);
  }

  // An AR odometry pose (10 Hz).
  // The AR session started again (a new odometry world): the old alignment does not apply to its poses.
  void arRestarted() {
    session?.resetAlignment();
    Sim.event({'ev': 'ar_restarted', 't': _t});
  }

  // The phone was picked up again (task #288): "Position found." follows the next agreed fix.
  // Quiet (#288 change): nothing is said until the user asks for something that needs the position.
  void relocalize() {
    session?.engine.relocalize(_t, quiet: true);
    Sim.event({'ev': 'relocalize', 't': _t});
  }

  // An action that needs the position (Where am I?, directions) while it is not known (#288 change, user issue
  // 20261129-210952-50d967): say so and guide, again every [findingRepeatSeconds], until the position is certain;
  // then the action runs. Gives up after [findingGiveUpSeconds]. A newer request replaces an older one.
  static const findingRepeatSeconds = 10.0, findingGiveUpSeconds = 90.0;
  static const findingText = 'Still finding your position. Hold the phone up at chest height and turn slowly.';
  void Function()? _pending;
  String _pendingWhat = '';
  double _pendingSince = 0, _pendingSaidAt = 0;

  // Task #345: the camera points at the floor while an action needs the position (the #288 rule: nothing is said
  // otherwise). Said at once when the camera is low (LowCamera), then again every [findingRepeatSeconds] instead of
  // [findingText].
  static const raiseText = 'Raise the phone to chest height, camera forward.';
  final lowCamera = LowCamera();
  double _raiseSaidAt = -1e9;

  // An action needs the position now: a request waits for it, or the directions run and the position is not certain.
  bool get needsPosition => waitingForPosition || (guiding && !(engine?.certain ?? false));

  // The server loads the map (503 map_loading on a frame, lib/server_wait.dart; set by LocalizationSession). Not an
  // error and not a lost position: "Loading the map." is said one time for each load, and only when an action needs
  // the position (the directions run, or a request waits). Until the load is over, the "Still finding your
  // position" repeats, the "Raise the phone" hint, the give-up of a waiting request and the "Tracking lost" warning
  // wait: none of them is true while the server has no map. An explicit request in this time gets "Loading the
  // map." as its answer.
  bool _mapLoading = false, _loadingSaid = false;
  bool get mapLoading => _mapLoading;
  set mapLoading(bool on) {
    if (on == _mapLoading) return;
    _mapLoading = on;
    Sim.event({'ev': on ? 'map_loading' : 'map_loading_over', 't': _t});
    if (on) return;
    _loadingSaid = false;
    // A waiting request gets its full time after the load.
    if (_pending != null) _pendingSince = _pendingSaidAt = _t;
  }

  void _checkMapLoading() {
    if (!_mapLoading || _loadingSaid || !needsPosition) return;
    _loadingSaid = true;
    speaker.say(_loadingCue(ServerWait.loadingSpoken, priority: 1));
  }

  // Tagged as a position cue that is not good news: the cue of a found position cancels it when it is still queued.
  Cue _loadingCue(String text, {int priority = 3}) =>
      GuidanceEngine.bad(_t, text, key: 'loading', priority: priority, haptic: Haptic.none);

  void _checkLowCamera() {
    if (_mapLoading) return;
    if (!lowCamera.low || !needsPosition || _t - _raiseSaidAt < findingRepeatSeconds) return;
    _raiseSaidAt = _pendingSaidAt = _t;
    Sim.event({'ev': 'camera_low', 't': _t, 'down': lowCamera.down.round()});
    speaker.say(GuidanceEngine.bad(_t, raiseText, key: 'finding', priority: 2));
  }

  void whenLocalized(String what, void Function() action, {String then = ''}) {
    _pending = action;
    _pendingWhat = what;
    _pendingSince = _pendingSaidAt = _t;
    session?.engine.quiet = false;
    Sim.event({'ev': 'waiting_for_position', 'for': what, 't': _t});
    if (_mapLoading) {
      _loadingSaid = true;
      speaker.say(_loadingCue(then.isEmpty ? ServerWait.loadingSpoken : '${ServerWait.loadingSpoken} $then'));
      return;
    }
    final first = lowCamera.low ? raiseText : findingText;
    if (lowCamera.low) _raiseSaidAt = _t;
    speaker.say(GuidanceEngine.bad(_t, then.isEmpty ? first : '$first $then', key: 'finding'));
  }

  // The user asked for something else: a remembered request is forgotten.
  void cancelWaiting() {
    if (_pending == null) return;
    Sim.event({'ev': 'waiting_cancelled', 'for': _pendingWhat, 't': _t});
    _pending = null;
  }

  String get waitingFor => _pending == null ? '' : _pendingWhat;

  bool get waitingForPosition => _pending != null;

  void _checkPending() {
    final a = _pending;
    if (a == null) return;
    if (engine?.certain ?? false) {
      _pending = null;
      Sim.event({'ev': 'position_ready', 'for': _pendingWhat, 't': _t});
      a();
    } else if (_mapLoading) {
      return;
    } else if (_t - _pendingSince >= findingGiveUpSeconds) {
      _pending = null;
      speaker.say(GuidanceEngine.bad(_t, 'Position not found. Try again later, or in a room that is better lit.',
          key: 'finding'));
    } else if (_t - _pendingSaidAt >= findingRepeatSeconds && !lowCamera.low) {
      _pendingSaidAt = _t;
      speaker.say(GuidanceEngine.bad(_t, findingText, key: 'finding', priority: 2));
    }
  }

  void onPose(double t, Pose odomFromCamera, bool tracking) {
    final s = session;
    if (s == null) return;
    _t = t;
    speaker.now = t;
    if (tracking) lowCamera.update(t, LowCamera.degreesDown(odomFromCamera));
    s.engine.waitingForMap = _mapLoading;
    final cues = s.onPose(t, odomFromCamera, tracking: tracking);
    if (s.engine.certain != _certain) {
      _certain = s.engine.certain;
      final q = s.engine.position;
      Sim.event({'ev': 'certain', 't': t, 'certain': _certain, 'level': s.engine.level, 'p': q == null ? null : [q.x, q.z]});
      // Verbose speech only (lib/speech_level.dart): every change, with the map confidence. A newer change cancels
      // the older one.
      final sure = '${(_probability * 100).round()} percent sure.';
      speaker.say(_certain
          ? Cue(t, CueKind.position, 'Position found. $sure', priority: 1, key: 'tracking', tag: _verboseFound,
              cancels: const {locBad})
          : Cue(t, CueKind.position, 'Position uncertain. $sure', priority: 1, key: 'tracking', tag: locBad,
              cancels: const {_verboseFound}));
    }
    final q = s.engine.position;
    if (Sim.enabled && q != null && t - _lastPoseEvent >= 0.5) {
      // Simulation builds only: the position for the demo video's map (tool/sim_test/demo_video.py).
      _lastPoseEvent = t;
      Sim.event({'ev': 'pose', 't': t, 'p': [q.x, q.z], 'level': s.engine.level, 'certain': s.engine.certain});
    }
    final st = s.engine.state.name;
    if (st != _state) {
      _state = st;
      Sim.event({'ev': 'state', 't': t, 'state': st});
    }
    for (final c in cues) {
      speaker.say(c);
    }
    final rq = s.engine.takeReroute();
    if (rq != null) {
      Sim.event({'ev': 'reroute', 't': t, 'reason': rq.reason, 'level': rq.level, 'p': [rq.at.x, rq.at.z]});
      _reroute(rq);
    }
    if (destination != null && !busy && s.engine.route == null && s.engine.state == GuidanceState.idle) {
      // Arrived and walked away: the directions are over.
      destination = null;
      _goal = null;
      voice.keepScreenOn(false);
      Sim.event({'ev': 'directions_over', 't': t});
      notifyListeners();
    }
    _checkMapLoading();
    _checkLowCamera();
    _checkPending();
    if (cues.isNotEmpty) notifyListeners();
  }

  // Where the user is, for the destination list: level and plan point, or null before the first localization.
  (int, P2)? get here {
    final e = engine;
    final p = e?.position, k = e?.level;
    return p == null || k == null ? null : (k, p);
  }

  List<Destination> destinations() {
    final h = here;
    return [for (final t in plan?.destinations(level: h?.$1, at: h?.$2) ?? const <RoomTarget>[]) Destination.room(t)];
  }

  // The rooms the floor plan could not name ("room"), to give them a name (task #344); nearest first.
  List<Destination> unnamedRooms() {
    final p = plan, h = here;
    if (p == null) return const [];
    final out = [
      for (final l in p.levels)
        for (final r in l.rooms)
          if (r.name == 'room' && !r.userNamed)
            Destination.room(RoomTarget(r, r.goal ?? r.center, 'label',
                h == null ? null : p.distance(h.$1, h.$2, r.level, r.goal ?? r.center), null))
    ];
    out.sort((a, b) => (a.distance ?? a.level.toDouble()).compareTo(b.distance ?? b.level.toDouble()));
    return out;
  }

  // Before directions start (the app sets it): false = do not start.
  Future<bool> Function()? beforeDirections;

  // Starts directions to [target] from the current position.
  // [resumed]: the destination was asked for before the position was known, and is started now (user request 11-29).
  Future<void> go(Destination target, {bool resumed = false}) async {
    final h = here, id = mapId, p = plan;
    if (id == null || p == null) return;
    // The navigation safety confirmation (lib/consent.dart): one time each day, before the first directions. A
    // destination that waited for the position was confirmed when it was asked for.
    final confirm = beforeDirections;
    if (!resumed && confirm != null && !await confirm()) {
      suggestions = const [];
      Sim.event({'ev': 'directions_refused', 'label': target.label});
      notifyListeners();
      return;
    }
    suggestions = const [];
    if (h == null || !(engine?.certain ?? false)) {
      // Remembered: the directions start by themselves when the position is found; a newer request cancels it.
      return whenLocalized('directions', () => go(target, resumed: true),
          then: 'Then I start directions to ${target.spoken}.');
    }
    _pending = null;
    destination = target;
    _goal = target.goalSpec;
    // At once, for a tap and for a spoken destination alike (device test poi-navigate 11-29): the route and its
    // first instruction follow when the route service answers.
    speaker.say(Cue(_t, CueKind.info, '${resumed ? 'Found your position. ' : ''}Starting directions to ${target.spoken}.',
        priority: 3, key: 'go', tag: locGood, cancels: const {locBad}));
    Sim.event({'ev': 'destination', 'label': target.label, 'kind': target.kind, 'goal': target.goalSpec});
    voice.keepScreenOn(true);
    await _plan(h.$1, h.$2, 'start');
  }

  Future<void> _reroute(RerouteRequest rq) => _plan(rq.level, rq.at, 'reroute');

  Future<void> _plan(int level, P2 at, String reason) async {
    final id = mapId, p = plan, s = session, goal = _goal, dest = destination;
    if (id == null || p == null || s == null || goal == null || dest == null) return;
    busy = true;
    error = null;
    notifyListeners();
    final start = {'level': level, 'p': [at.x, at.z]};
    Sim.event({'ev': 'route_request', 't': _t, 'reason': reason, 'start': start, 'goal': goal, 'style': config.directionsStyle});
    try {
      final json = await api.route(id, start, goal, config.directionsStyle);
      if (destination != dest) return; // stopped or changed meanwhile
      final route = NavRoute.fromJson(json, p);
      Sim.event({'ev': 'route', 't': _t, 'reason': reason, 'length_m': json['length_m'],
          'stairs': route.stairsPieces.length, 'goal': json['goal'],
          if (Sim.enabled) 'polyline': [for (final pt in route.points) [pt.p.x, pt.p.z]]});
      s.engine.setRoute(route, _t, reason: reason, goal: dest.spoken, announced: reason == 'start');
    } on ApiException catch (e) {
      Sim.event({'ev': 'route_error', 'reason': reason, 'status': e.status, 'detail': e.detail});
      error = e.detail;
      for (final c in s.engine.rerouteFailed(_t, e.detail)) {
        speaker.say(c);
      }
    } catch (e) {
      error = '$e';
      speaker.say(Cue(_t, CueKind.offRoute, 'No connection to the route service. Stop, and try again.',
          priority: 3, haptic: Haptic.alert));
      s.engine.rerouteFailed(_t, '$e');
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  void stopRoute({bool say = true}) {
    cancelWaiting();
    if (destination == null) return;
    destination = null;
    _goal = null;
    session?.engine.stop();
    speaker.stop();
    voice.keepScreenOn(false);
    if (say) speaker.say(Cue(_t, CueKind.info, 'Directions stopped.', priority: 3, key: 'confirm'));
    notifyListeners();
  }

  void whereAmI() {
    unawaited(_ensureMic());
    final e = engine;
    Sim.event({'ev': 'where_am_i', 't': _t, 'level': e?.level, 'p': e?.position == null ? null : [e!.position!.x, e.position!.z]});
    if (e == null) {
      // No floor plan before the first fix: while the server loads the map, that is the reason.
      speaker.say(_mapLoading
          ? _loadingCue('${ServerWait.loadingSpoken} Ask again in a moment.')
          : Cue(_t, CueKind.position, 'No floor plan for this map.', priority: 3));
      return;
    }
    if (!e.certain) return whenLocalized('where am I', _sayWhere);
    cancelWaiting();
    _sayWhere();
  }

  void _sayWhere() {
    final e = engine;
    if (e == null) return;
    for (final c in e.whereAmI(_t)) {
      speaker.say(Cue(c.t, c.kind, c.text, priority: 3, key: c.key));
    }
  }

  void repeat() {
    final e = engine;
    if (e == null) return;
    for (final c in e.repeat(_t)) {
      speaker.say(Cue(c.t, c.kind, c.text, priority: 3, key: c.key));
    }
  }

  // A spoken destination: a point of interest the phrase names ("the fridge", "take me to my desk"), then a room
  // (synonyms, "bathroom" = the nearest), then a point whose name contains the phrase or sounds alike ("sink" for
  // "kitchen sink"); null when nothing matches. A room comes before a longer point name, so "kitchen" is the
  // kitchen, not the point "kitchen sink".
  Destination? match(List<String> said) {
    final p = plan, h = here, id = mapId;
    if (p == null || id == null) return null;
    // The place the request names ("I'd like to go to bedroom two" -> "bedroom 2"), then the words as said.
    final phrases = spokenPlaces(said);
    final pois = poiDestinations();
    Destination? dest(Poi? poi) => poi == null ? null : pois.where((d) => d.label == poi.name).firstOrNull;
    final named = [for (final d in pois) if (d.name.isNotEmpty) d]..sort((a, b) => b.name.length.compareTo(a.name.length));
    for (final phrase in phrases) {
      final q = ' ${normalizePoiName(phrase)} ';
      final hit = named.where((d) => q.trim() == d.name).firstOrNull ?? named.where((d) => q.contains(' ${d.name} ')).firstOrNull;
      if (hit != null) return _matched(phrases, hit, 'poi');
    }
    for (final q in phrases) {
      final hits = p.findRooms(q, level: h?.$1, at: h?.$2);
      if (hits.isNotEmpty) return _matched(phrases, Destination.room(hits.first), 'room');
    }
    final near = dest(PoiStore.forMap(id).match(phrases));
    return near == null ? _matched(phrases, null, 'none') : _matched(phrases, near, 'poi_similar');
  }

  Destination? _matched(List<String> phrases, Destination? d, String how) {
    Sim.event({'ev': 'match', 'phrases': phrases, 'how': how, 'label': d?.label, 'kind': d?.kind});
    return d;
  }

  // The user spoke over a question, the suggestions or "Where am I?" (barge-in): the speech stopped. A question or
  // the suggestions listen next anyway (sayAndWait ends with the cut); after "Where am I?" the app listens for a
  // destination at once.
  void _onBarge(Cue c) {
    Sim.event({'ev': 'barge', 'key': c.key});
    if (c.key == 'where') unawaited(_listenNow());
  }

  Future<void> _listenNow() async {
    List<String> said;
    try {
      said = await voice.listen(prompt: 'Yes?');
    } catch (_) {
      return;
    }
    if (said.isNotEmpty) await _resolve(said, retry: true);
  }

  // The microphone permission for barge-in, asked once (Config.bargeIn).
  bool? _micOk;
  Future<void> _ensureMic() async {
    if (!config.bargeIn || Sim.enabled) {
      speaker.bargeIn = false;
      return;
    }
    try {
      _micOk ??= await Permission.microphone.request().isGranted;
    } catch (_) {
      _micOk = false;
    }
    speaker.bargeIn = _micOk!;
  }

  // "Speak a destination" (on the Localize tab, task #285, and on the destination screen): asks, listens, and
  // starts directions to what was said. Null when directions start; otherwise the message for the screen (empty:
  // nothing heard, or the phrase was voice feedback, which was answered already).
  Future<String?> speakDestination() async {
    await _ensureMic();
    List<String> said;
    try {
      // The prompt first, then the dialog: the dialog takes the audio focus (the prompt was ducked and cut on the
      // emulator), and the microphone must not hear the prompt.
      said = await speaker.ask(Cue(speaker.now, CueKind.info, 'Where would you like to go?', priority: 3, key: 'ask'),
          prompt: 'Where would you like to go?');
    } catch (_) {
      const text = NavigationButtons.noRecognizer;
      speaker.say(Cue(speaker.now, CueKind.info, text, priority: 3));
      return text;
    }
    if (said.isEmpty) return '';
    return _resolve(said, retry: true);
  }

  // A spoken destination from another voice input (the microphone button, lib/voice_command.dart).
  Future<String?> resolveSpoken(List<String> said) => _resolve(said, retry: true);

  // "Where is the fridge?" (#567, decision E): says where the place is and asks "Do you want directions?"; "yes"
  // starts them. Several places fit: asks which one first.
  Future<String?> findPlace(List<String> said) => _resolve(said, retry: true, find: true);

  // A full command said as the answer to a question of this controller ("take me to the kitchen", "where am I"): the
  // question ends and the command runs (set by lib/voice_command.dart). Returns false when the answer is not a
  // command.
  Future<bool> Function(List<String> said)? onOtherCommand;

  // Natural language first (lib/spoken_place.dart), then an exact name, then the clearly best fuzzy match; else 2-3
  // spoken suggestions and the answer at once, by voice; nothing here needs the screen (user, device tests
  // poi-navigate and destination-suggest 11-29). The buttons on the screen are extra, for sighted users.
  // Several places fit the words ("the bathroom" with bathroom 1 and bathroom 2): the user chooses (#567).
  // [find]: say where the place is and ask before directions start.
  Future<String?> _resolve(List<String> said, {bool retry = false, bool find = false}) async {
    final which = ambiguousIn(said);
    if (which != null) return askWhich(which, find: find);
    final hit = match(said) ?? clearBest(said);
    if (hit != null) return _chosen(hit, find);
    final close = suggest(said);
    if (close.isEmpty) {
      final text = notFoundText();
      Sim.event({'ev': 'suggest', 'phrase': spokenPlace(said.first), 'labels': const []});
      if (!retry) {
        speaker.say(Cue(speaker.now, CueKind.info, text, priority: 3, key: 'suggest'));
        return text;
      }
      final again = await _ask(text, 'A room name, or one of your points');
      return again == null || again.isEmpty ? text : _resolve(again, find: find);
    }
    suggestions = close;
    notifyListeners();
    final text = suggestionText(said.first, close);
    Sim.event({'ev': 'suggest', 'phrase': spokenPlace(said.first), 'labels': [for (final d in close) d.label]});
    final answer = await _ask(text, close.length == 1 ? 'Yes, or a name' : 'The first one, the second one, or a name');
    if (answer == null || answer.isEmpty) return text;
    final pick = pickSuggestion(answer, close) ?? match(answer) ?? clearBest(answer);
    if (pick != null) return _chosen(pick, find);
    if (answer.any((a) => RegExp(r'\b(no|cancel|neither|none|stop)\b').hasMatch(a.toLowerCase()))) {
      suggestions = const [];
      notifyListeners();
      speaker.say(Cue(speaker.now, CueKind.info, 'OK.', priority: 3, key: 'confirm'));
      return '';
    }
    return retry ? _resolve(answer, find: find) : text;
  }

  Future<String?> _chosen(Destination d, bool find) async {
    if (!find) {
      go(d);
      return null;
    }
    return sayWhereIs(d);
  }

  // ------------------------------------------------------------------------------------- ask which, where is (#567)

  // The places that the first phrase fits when it fits several and names none of them in full: rooms of one type
  // ("bathroom", "toilet" with bathroom 1 and bathroom 2), points that share a word ("sink" with kitchen sink and
  // bathroom sink), "room 2" with bedroom 2 and bathroom 2. Nearest first, at most 3. Null: not ambiguous.
  List<Destination>? ambiguousIn(List<String> said) {
    final p = plan;
    if (p == null || said.isEmpty) return null;
    final phrase = spokenPlace(said.first);
    if (phrase.isEmpty) return null;
    final rooms = destinations(), points = poiDestinations();
    final all = [...points, ...rooms];
    final names = [for (final d in all) d.label];
    final rules = CodeRules(names, rooms: {for (final d in rooms) d.label});
    // A place named in full, by a point name or a room label ("bathroom 2", "kitchen sink"), is not ambiguous.
    if (names.any((n) => CodeRules.norm(n) == CodeRules.norm(phrase))) return null;
    var picked = <Destination>[];
    final byWords = rules.ambiguous(phrase);
    if (byWords != null) {
      picked = [for (final n in byWords.$1) all.firstWhere((d) => d.label == n)];
    } else {
      final h = here;
      final hits = p.findRooms(phrase, level: h?.$1, at: h?.$2, includePossible: false)
          .where((t) => t.match == 'name' && t.areaName == null)
          .toList();
      final labels = <String>{for (final t in hits) t.room.label};
      if (labels.length < 2) return null;
      picked = [for (final l in labels) rooms.firstWhere((d) => d.label == l)];
    }
    if (picked.length < 2 && byWords?.$2 != 'room_number') return null;
    picked.sort((a, b) => (a.distance ?? 1e9).compareTo(b.distance ?? 1e9));
    return picked.take(maxChoices).toList();
  }

  static const maxChoices = 3;
  static const cancelled = 'OK, cancelled.';

  // "Bathroom 1, or bathroom 2? Or say the name.": the answers "the first", "the second one", "the nearest", a number
  // or the name choose; "stop", "cancel" or "no" end the question; a full command ends it and runs; after
  // [askTries] answers that choose nothing (or silence): "OK, cancelled." Directions start to the choice, or with
  // [find] the app says where it is.
  Future<String?> askWhich(List<Destination> options, {bool find = false}) async {
    final question = options.length == 1
        ? 'Do you mean ${options.first.spoken}?'
        : '${whichQuestion([for (final d in options) d.spoken])} Or say the name.';
    Sim.event({'ev': 'ask_which', 'labels': [for (final d in options) d.label], 'find': find});
    suggestions = options;
    notifyListeners();
    try {
      for (var tries = 0; tries < askTries; tries++) {
        final answer = await _ask(question, 'The first one, the second one, the nearest, or a name');
        if (answer == null) return question; // no speech recognition: the buttons show the choices
        Sim.event({'ev': 'ask_answer', 'phrases': answer});
        if (answer.isEmpty) continue;
        if (_cancels(answer)) {
          _sayAnswer(cancelled);
          return '';
        }
        final pick = pickChoice(answer, options);
        if (pick != null) return await _chosen(pick, find);
        if (await onOtherCommand?.call(answer) ?? false) return '';
      }
      _sayAnswer(cancelled);
      return '';
    } finally {
      suggestions = const [];
      notifyListeners();
    }
  }

  static const askTries = 2;

  // "The fridge is in the kitchen, 4 metres, to 2 o'clock. Do you want directions?"; "yes" starts them.
  Future<String?> sayWhereIs(Destination d) async {
    final text = '${whereIsText(d)} Do you want directions?';
    Sim.event({'ev': 'find_place', 'label': d.label, 'kind': d.kind, 'distance_m': d.distance?.round()});
    final answer = await _askYesNo(text);
    if (answer == null) return text;
    if (answer) {
      go(d);
      return null;
    }
    return '';
  }

  // Where [d] is, made from the floor plan and the engine: its room (for a point), level, distance, clock direction.
  String whereIsText(Destination d) {
    final p = plan, h = here, e = engine;
    final name = d.spoken[0].toUpperCase() + d.spoken.substring(1);
    final room = d.kind == 'poi' && p != null ? p.roomAt(d.level, d.goal).room : null;
    final parts = <String>[];
    if (room != null) parts.add('in ${room.spoken}');
    if (p != null && (p.levels.length > 1 && (h == null || h.$1 != d.level))) parts.add('on the ${p.levelName(d.level)} level');
    final known = h != null && (e?.certain ?? false) && d.distance != null;
    if (known) {
      parts.add(d.distance! < 1.5 ? 'here, within 1 metre' : '${metres(d.distance!)} away');
      final dir = h.$1 == d.level ? e!.clockTo(d.goal) : null;
      if (dir != null && d.distance! >= 1.5) parts.add(dir);
    }
    return parts.isEmpty ? '$name is in this map.' : '$name is ${parts.join(', ')}.';
  }

  // A yes/no question: true for yes, false for no, silence or an unclear answer (the question is over), null without
  // speech recognition. A full command as the answer runs (false).
  Future<bool?> _askYesNo(String question) async {
    final answer = await _ask(question, 'Yes or no');
    if (answer == null) return null;
    Sim.event({'ev': 'yes_no', 'question': question, 'phrases': answer});
    if (answer.isEmpty) return false;
    if (isYes(answer)) return true;
    if (isNo(answer)) {
      _sayAnswer('OK.');
      return false;
    }
    if (await onOtherCommand?.call(answer) ?? false) return false;
    _sayAnswer(cancelled);
    return false;
  }

  // A yes/no question that other parts of the app ask with this controller's voice (lib/voice_command.dart).
  Future<bool?> askYesNo(String question) => _askYesNo(question);

  static bool isYes(List<String> answer) {
    final a = answer.first.toLowerCase();
    return RegExp(r"\b(yes|yeah|yep|yup|sure|ok|okay|please|do it|go ahead|correct|right|of course|start)\b").hasMatch(a) &&
        !RegExp(r"\b(no|not|don't|dont|cancel|stop)\b").hasMatch(a);
  }

  static bool isNo(List<String> answer) =>
      RegExp(r"\b(no|nope|not now|don't|dont|cancel|stop|never mind|nevermind|neither|none)\b").hasMatch(answer.first.toLowerCase());

  static bool _cancels(List<String> answer) =>
      RegExp(r"^(?:(?:no|ok|okay)\s+)?(?:stop|cancel|no|never mind|nevermind|neither|none|forget it)(?:\s+(?:it|that|please))?$")
          .hasMatch(normalizePoiName(answer.first));

  // The end of a question ("OK.", "OK, cancelled."): always said, so the user knows that the app does not listen.
  void _sayAnswer(String text) => speaker.say(Cue(speaker.now, CueKind.info, text, priority: 3, key: 'answer'));

  // The answer to "Bathroom 1, or bathroom 2?": the name (exact, then close), "the nearest", an ordinal or a number.
  static Destination? pickChoice(List<String> answer, List<Destination> options) {
    const ordinals = {'first': 0, '1st': 0, 'second': 1, '2nd': 1, 'third': 2, '3rd': 2};
    for (final a in answer) {
      final q = CodeRules.norm(spokenPlace(a));
      for (final d in options) {
        if (CodeRules.norm(d.label) == q || CodeRules.norm(d.label).replaceAll(' ', '') == q.replaceAll(' ', '')) return d;
      }
      final w = CodeRules.norm(a).split(' ');
      if (w.any((x) => const {'nearest', 'closest', 'nearer', 'closer'}.contains(x))) return options.first;
      for (final x in w) {
        final i = ordinals[x];
        if (i != null && i < options.length) return options[i];
      }
      if (w.contains('last') && options.length > 1) return options.last;
      // A number ("2", "two", "number two") is the number in a name: bathroom 2.
      const numbers = {'one': '1', 'two': '2', 'three': '3', 'four': '4', 'five': '5'};
      final num = w.map((x) => numbers[x] ?? x).where((x) => RegExp(r'^\d+$').hasMatch(x)).firstOrNull;
      if (num != null) {
        final named = options.where((d) => CodeRules.norm(d.label).split(' ').contains(num)).toList();
        if (named.length == 1) return named.first;
      }
    }
    return pickSuggestion(answer, options);
  }

  // Says [question] and listens at once; null without speech recognition.
  Future<List<String>?> _ask(String question, String prompt) async {
    try {
      return await speaker.ask(Cue(speaker.now, CueKind.info, question, priority: 3, key: 'suggest'), prompt: prompt);
    } catch (_) {
      return null;
    }
  }

  // Destinations offered after a spoken name with no match (tap one to start).
  List<Destination> suggestions = const [];


  // The closest destinations to the phrases: by name similarity (edit distance on the whole name and per word) and by
  // room type (synonyms: "lounge" -> the living room); one per label, best first.
  List<Destination> suggest(List<String> phrases, {int max = 3}) => [for (final x in scored(phrases).take(max)) x.$2];

  // The best match when it is clearly ahead of the others (score >= 0.8 and 0.15 more than the next), else null.
  Destination? clearBest(List<String> phrases) {
    final s = scored(phrases);
    if (s.isEmpty || s.first.$1 < 0.8 || s.length > 1 && s.first.$1 - s[1].$1 < 0.15) return null;
    return s.first.$2;
  }

  // Every destination with its fuzzy score (name, words, room type), best first; at least 0.55.
  List<(double, Destination)> scored(List<String> said) {
    final p = plan;
    if (p == null) return const [];
    final phrases = spokenPlaces(said);
    final cands = <String, Destination>{};
    for (final d in [...poiDestinations(), ...destinations()]) {
      cands.putIfAbsent(d.label.toLowerCase(), () => d);
    }
    final vocab = {for (final l in p.levels) for (final r in l.rooms) r.name};
    double score(Destination d, String q) {
      final label = normalizePoiName(d.label), name = normalizePoiName(d.name);
      var best = math.max(similarity(q, label), name.isEmpty ? 0.0 : similarity(q, name));
      final qw = q.split(' ').where((w) => w.length >= 3).toList();
      final lw = '$label $name'.split(' ').where((w) => w.length >= 3).toList();
      final words = qw.isEmpty || lw.isEmpty
          ? 0.0
          : qw.map((a) => lw.map((b) => similarity(a, b)).reduce(math.max)).reduce((a, b) => a + b) / qw.length;
      best = math.max(best, 0.9 * words);
      if (d.room != null && canonicalRoomNames(q, vocab).contains(d.room!.name)) best = math.max(best, 0.85);
      // Every word of a point's name was said ('kitchen sink' -> the point 'sink'): a strong match.
      final nameWords = name.split(' ').where((w) => w.isNotEmpty).toSet();
      if (d.kind == 'poi' && nameWords.isNotEmpty && nameWords.every(q.split(' ').contains)) best = math.max(best, 0.95);
      return best;
    }
    final scored = <(double, Destination)>[];
    for (final d in cands.values) {
      var s0 = 0.0;
      for (final ph in phrases) {
        final q = normalizePoiName(ph);
        if (q.isNotEmpty) s0 = math.max(s0, score(d, q));
      }
      // A point of interest is named (or reviewed) by a person, rooms by the floor plan: on a close call the point
      // comes first (user feedback 11-29: 'kitchen sink' should offer the point 'sink' before 'kitchen 1').
      if (s0 >= 0.55) scored.add((d.kind == 'poi' ? s0 + poiBonus : s0, d));
    }
    scored.sort((a, b) => b.$1.compareTo(a.$1));
    return scored;
  }

  static const poiBonus = 0.15;

  // "I could not find kitchen 4. Did you mean kitchen 1, or the kitchenette?": only the name that was extracted
  // from what was said, never the whole sentence (user, device test destination-suggest 11-29).
  static String suggestionText(String said, List<Destination> s) {
    final names = [for (final d in s) d.spoken];
    final list = names.length == 1 ? names.first : '${names.sublist(0, names.length - 1).join(', ')}, or ${names.last}';
    final place = spokenPlace(said);
    return place.isEmpty || place.split(' ').length > 4 ? 'Did you mean $list?' : 'I could not find $place. Did you mean $list?';
  }

  // Nothing close: room names of this map as examples (spoken, no screen needed).
  String notFoundText() {
    final names = <String>{for (final l in plan?.levels ?? const <NavLevel>[]) for (final r in l.rooms) if (r.name != 'room') r.name};
    final ex = names.take(2).toList();
    return ex.isEmpty
        ? 'I could not find that. You can say a room name, or one of your points.'
        : 'I could not find that. You can say a room name, for example ${ex.join(' or ')}.';
  }

  // "the first one", "second", "yes" (one suggestion), or a name close to one of them; null: none of them.
  static Destination? pickSuggestion(List<String> answer, List<Destination> s) {
    const ordinals = {'first': 0, 'one': 0, '1': 0, 'second': 1, 'two': 1, '2': 1, 'third': 2, 'three': 2, '3': 2};
    for (final a in answer) {
      final w = normalizePoiName(a).split(' ');
      if (w.any((x) => const {'no', 'cancel', 'neither', 'none'}.contains(x))) return null;
      for (final x in w) {
        final i = ordinals[x];
        if (i != null && i < s.length && (x != 'one' || w.length > 1 || s.length == 1)) return s[i];
      }
      if (s.length == 1 && w.any((x) => const {'yes', 'yeah', 'yep', 'ok', 'okay', 'sure'}.contains(x))) return s.first;
      Destination? best;
      var bs = 0.6;
      for (final d in s) {
        final v = similarity(normalizePoiName(a), normalizePoiName(d.label));
        if (v >= bs) {
          bs = v;
          best = d;
        }
      }
      if (best != null) return best;
    }
    return null;
  }

  // One line for the screen: the state, then the remaining distance.
  String get status {
    final e = engine;
    if (e == null) return 'Spoken directions: no floor plan for this map yet.';
    if (!e.certain) return 'Position uncertain.';
    if (busy) return 'Finding a route…';
    final d = destination;
    if (d == null) return 'Ready. Choose a destination.';
    return switch (e.state) {
      GuidanceState.arrived => 'Arrived at ${d.spoken}.',
      GuidanceState.rerouting => 'Off the route. Finding a new route…',
      _ => 'Directions to ${d.spoken}.',
    };
  }

  String get remaining {
    final e = engine, r = e?.route;
    if (e == null || r == null || e.state != GuidanceState.guiding) return '';
    return '${metres(r.totalM - e.s)} left';
  }

  @override
  void dispose() {
    voice.keepScreenOn(false);
    voice.dispose();
    super.dispose();
  }
}

// The directions on the Localize tab (task #318): the state lines below the tracking status ([NavigationStatus]),
// and the big buttons below the microphone ([NavigationButtons]): "Where am I?", and "Get directions", which is
// "Stop directions" while there is a destination. "Get directions" asks by voice; when nothing is heard (the
// dialog was closed, or no speech recognition) the list of rooms and points opens.
class NavigationStatus extends StatelessWidget {
  const NavigationStatus({super.key, required this.nav});
  final NavigationController nav;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: nav,
      builder: (context, _) {
        final last = nav.speaker.history.firstOrNull;
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          // The state changes rarely; TalkBack reads it when it changes.
          Semantics(liveRegion: true, child: Text(nav.status, style: theme.textTheme.titleMedium)),
          if (nav.remaining.isNotEmpty) Text(nav.remaining, style: theme.textTheme.titleMedium),
          if (last != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Semantics(label: 'Last instruction: $last', excludeSemantics: true,
                  child: Text(last, style: theme.textTheme.bodyLarge)),
            ),
          if (nav.error != null) Text(nav.error!, style: TextStyle(color: theme.colorScheme.error)),
        ]);
      },
    );
  }
}

class NavigationButtons extends StatelessWidget {
  const NavigationButtons({super.key, required this.nav});
  final NavigationController nav;

  Future<void> _getDirections(BuildContext context) async {
    final r = await nav.speakDestination();
    if (r == null || !context.mounted) return; // directions are starting
    if (r.isNotEmpty && r != noRecognizer) return; // a question was said; the suggestion buttons show
    if (r.isEmpty && nav.voice.lastWasFeedback) return;
    nav.speaker.say(Cue(nav.speaker.now, CueKind.info, 'Here is the list of places.', priority: 3, key: 'confirm'));
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => DestinationScreen(nav: nav)));
  }

  static const noRecognizer = 'Speech recognition is not available on this phone.';

  Future<void> openPlaces(BuildContext context) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => DestinationScreen(nav: nav)));

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: nav,
        builder: (context, _) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          PoiButton(icon: Icons.my_location, label: 'Where am I?', hint: 'Says the room you are in and what is ahead',
              onPressed: nav.ready ? nav.whereAmI : null, large: true),
          const SizedBox(height: 12),
          if (nav.destination != null)
            PoiButton(icon: Icons.close, label: 'Stop directions', hint: 'Stops the spoken directions',
                onPressed: nav.stopRoute, large: true)
          else
            PoiButton(icon: Icons.directions_walk, label: 'Get directions',
                hint: 'Asks where you want to go. Say a room or one of your points',
                onPressed: nav.ready ? () => _getDirections(context) : null, large: true),
          for (final d in nav.suggestions)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: PoiButton(icon: Icons.help_outline, label: 'Did you mean ${d.label}?', hint: 'Starts directions',
                  onPressed: () => nav.go(d)),
            ),
          const SizedBox(height: 12),
          // The list of rooms and points, also to rename them (task #344: users could not find how to rename a room).
          PoiButton(icon: Icons.meeting_room, label: 'Rooms and places',
              hint: 'Opens the list. Tap a place for directions, or tap its pencil button to rename it',
              onPressed: nav.plan != null ? () => openPlaces(context) : null),
        ]),
      );
}

// Where to: speak a room name, or pick one from the list (nearest first; one entry per room).
class DestinationScreen extends StatefulWidget {
  const DestinationScreen({super.key, required this.nav});
  final NavigationController nav;

  @override
  State<DestinationScreen> createState() => _DestinationScreenState();
}

class _DestinationScreenState extends State<DestinationScreen> {
  String? _message;
  late String _style = widget.nav.config.directionsStyle;
  late double _rate = widget.nav.config.speechRate;

  Future<void> _speak() async {
    final r = await widget.nav.speakDestination();
    if (!mounted) return;
    if (r == null) return Navigator.of(context).pop(); // directions to it are starting
    if (r.isNotEmpty) setState(() => _message = r);
  }

  void _choose(Destination t) {
    widget.nav.go(t);
    Navigator.of(context).pop();
  }

  String _describe(Destination t, NavPlan plan, int? here) {
    final level = plan.levels.length > 1 || (here != null && t.level != here) ? ', ${plan.levelName(t.level)} level' : '';
    final d = t.distance == null ? '' : ', about ${metres(t.distance!)}';
    final unsure = t.unsure ? ', name not certain' : '';
    return '${t.label}$level$d$unsure';
  }

  @override
  Widget build(BuildContext context) {
    final nav = widget.nav, plan = nav.plan;
    final theme = Theme.of(context);
    final list = nav.destinations();
    final pois = nav.poiDestinations();
    // The nearest room of each name first ("bathroom" = the nearest bathroom), then the others.
    final seen = <String>{};
    final nearest = [for (final t in list) if (seen.add(t.name)) t];
    final others = [for (final t in list) if (!nearest.contains(t)) t];
    final unnamed = nav.unnamedRooms();
    return Scaffold(
      appBar: AppBar(title: const Text('Destination')),
      body: plan == null
          ? const Center(child: Text('No floor plan for this map.'))
          : ListView(padding: const EdgeInsets.all(12), children: [
              Semantics(
                hint: 'Opens the speech dialog',
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(minimumSize: const Size(0, 64), textStyle: theme.textTheme.titleLarge),
                  onPressed: _speak,
                  icon: const Icon(Icons.mic),
                  label: const Text('Speak a destination'),
                ),
              ),
              if (_message != null)
                Semantics(liveRegion: true, child: Padding(padding: const EdgeInsets.all(8), child: Text(_message!))),
              for (final d in nav.suggestions) _tile(d, plan),
              const SizedBox(height: 12),
              Semantics(
                header: true,
                child: Text('Route style', style: theme.textTheme.titleMedium),
              ),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'direct', label: Text('Direct'), tooltip: 'Across open rooms'),
                  ButtonSegment(value: 'edges', label: Text('Along walls'), tooltip: 'Near the walls, for orientation with a cane or a hand'),
                ],
                selected: {_style},
                onSelectionChanged: (v) {
                  setState(() => _style = v.first);
                  nav.config.directionsStyle = v.first;
                },
              ),
              const SizedBox(height: 8),
              Semantics(header: true, child: Text('Speech rate', style: theme.textTheme.titleMedium)),
              Slider(
                value: _rate,
                min: 0.6,
                max: 2.5,
                divisions: 19,
                label: '${_rate.toStringAsFixed(1)}×',
                semanticFormatterCallback: (v) => 'Speech rate ${v.toStringAsFixed(1)} times',
                onChanged: (v) => setState(() => _rate = v),
                onChangeEnd: (v) {
                  nav.config.speechRate = v;
                  nav.speaker.rate = v;
                  nav.speaker.say(Cue(nav.speaker.now, CueKind.info, 'This is the speech rate.', priority: 3));
                },
              ),
              const SizedBox(height: 12),
              if (pois.isNotEmpty) ...[
                Semantics(header: true, child: Text('Your places', style: theme.textTheme.titleMedium)),
                for (final t in pois) _tile(t, plan),
                const SizedBox(height: 12),
              ],
              Semantics(header: true, child: Text('Nearest room of each kind', style: theme.textTheme.titleMedium)),
              for (final t in nearest) _tile(t, plan),
              if (others.isNotEmpty) ...[
                const SizedBox(height: 12),
                Semantics(header: true, child: Text('All other rooms', style: theme.textTheme.titleMedium)),
                for (final t in others) _tile(t, plan),
              ],
              if (unnamed.isNotEmpty) ...[
                const SizedBox(height: 12),
                Semantics(header: true, child: Text('Rooms without a name', style: theme.textTheme.titleMedium)),
                for (final t in unnamed) _tile(t, plan),
              ],
            ]),
    );
  }

  // A room (not an open-plan area of one) or a point can be renamed (task #344).
  static bool canRename(Destination t) => t.kind == 'poi' ? t.poiId != null : t.room != null && t.goalSpec.containsKey('room');

  // Rename: a text dialog with the current name; the new name is said, a problem shows in the dialog.
  Future<void> _rename(Destination t) async {
    final nav = widget.nav, room = t.room;
    final current = room != null ? room.label : t.label;
    nav.speaker.say(Cue(nav.speaker.now, CueKind.info, 'Rename $current. Write the new name, then tap Save.',
        priority: 3, key: 'confirm'));
    final saved = await showRenameDialog(context,
        title: 'Rename $current',
        current: current,
        save: (name) => room != null ? nav.renameRoom(room, name) : nav.renamePoi(t.poiId!, name));
    if (saved != null && mounted) setState(() {}); // the list shows the new name
  }

  Widget _tile(Destination t, NavPlan plan) {
    final text = _describe(t, plan, widget.nav.here?.$1);
    final rename = canRename(t);
    final tile = Semantics(
      button: true,
      label: text,
      hint: rename ? 'Starts directions. Long press to rename' : 'Starts directions',
      excludeSemantics: true,
      // The tile's own tap is excluded with its semantics: without this, TalkBack's double tap did nothing.
      onTap: () => _choose(t),
      onLongPress: rename ? () => _rename(t) : null,
      customSemanticsActions: rename ? {CustomSemanticsAction(label: 'Rename ${t.label}'): () => _rename(t)} : null,
      child: ListTile(
        minTileHeight: 56,
        leading: Icon(t.kind == 'poi' ? Icons.push_pin : Icons.meeting_room),
        title: Text(t.label),
        subtitle: Text(text.substring(t.label.length).replaceFirst(', ', '')),
        onTap: () => _choose(t),
        onLongPress: rename ? () => _rename(t) : null,
      ),
    );
    if (!rename) return tile;
    // A visible button too: a long press is hard to find.
    return Row(children: [
      Expanded(child: tile),
      Semantics(
        button: true,
        label: 'Rename ${t.label}',
        hint: 'Opens a text field with the name',
        excludeSemantics: true,
        onTap: () => _rename(t),
        child: IconButton(
          iconSize: 28,
          constraints: const BoxConstraints(minWidth: 56, minHeight: 56),
          tooltip: 'Rename ${t.label}',
          icon: const Icon(Icons.edit),
          onPressed: () => _rename(t),
        ),
      ),
    ]);
  }
}
