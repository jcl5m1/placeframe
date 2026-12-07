// Voice understanding back ends (work item #562): one interface for every way to turn the user's words into tool
// calls (lib/voice_tools.dart). One request, one answer, no memory in the model: the app keeps the state and sends
// it in [LlmRequest.context] (the place names of the map, a state line, a pending question). The model never gets
// tool results and never writes the spoken text; the app speaks with its own sentences.
//
// Back ends: 'rules' (the string matcher of lib/voice_command.dart, always present, works offline), 'cloud:proxy'
// (lib/voice_cloud.dart: the Placeframe server, which calls the cloud model), and 'litert:<model id>' (lib/voice_local.dart:
// a model file on the phone, optional, #573).
import 'dart:async';
import 'dart:convert';

import 'voice_tools.dart';

class LlmRequest {
  const LlmRequest({required this.promptVersion, required this.toolsVersion, required this.context,
      required this.userText});
  final String promptVersion; // the version of the rules and examples (assets/voice/prompt.json)
  final String toolsVersion; // the content version of assets/voice/tools.json
  final String context; // VoiceContext.text: places and state, no identifiers, no coordinates
  final String userText; // the recognizer's best text

  Map<String, Object> toJson() =>
      {'prompt_version': promptVersion, 'tools_version': toolsVersion, 'context': context, 'text': userText};
}

class LlmReply {
  const LlmReply(this.calls, {required this.backendId, this.millis = 0, this.raw = '', this.error, this.info = const {}});
  final List<ToolCall> calls; // 0, 1 or 2 calls
  final String backendId;
  final int millis;
  final String raw; // for the log (never spoken)
  final String? error; // null: an answer came; else why not (timeout, offline, http_503, ...)
  // For the log: the on-device model's device (gpu, cpu), model id, load, prepare and request milliseconds.
  final Map<String, Object?> info;
}

abstract class LlmBackend {
  String get id; // "rules", "cloud:proxy", "litert:gemma-4-e2b", ...
  bool get offline; // works with no network
  Future<bool> ready(); // the model is loaded, or the server can be used
  Future<LlmReply> route(LlmRequest request, {required Duration timeout});
}

// The policy setting (Settings > Voice understanding). The user's decision of 2026-12-07: the cloud model through
// the Placeframe server is the default; the on-device model is optional; offline without it: the string matcher.
enum VoicePolicy {
  cloud, // the cloud model; offline or at the time limit: the on-device model when present, else the string matcher
  device, // the on-device model only (lib/voice_local.dart, when the user downloaded it); else the string matcher
  off; // the string matcher only

  static VoicePolicy parse(String? s) => values.where((v) => v.name == s).firstOrNull ?? cloud;
}

// The fixed part of every request: the tool list and the prompt (assets/voice/). Loaded once.
class VoiceAssets {
  VoiceAssets({required this.tools, required this.promptVersion, required this.rules, required this.examples});

  factory VoiceAssets.fromText({required String toolsJson, required String promptJson}) {
    final p = jsonDecode(promptJson) as Map<String, dynamic>;
    return VoiceAssets(
        tools: ToolSet.fromJsonText(toolsJson),
        promptVersion: p['version'] as String,
        rules: p['rules'] as String,
        examples: (p['examples'] as List).cast<Map<String, dynamic>>());
  }

  final ToolSet tools;
  final String promptVersion, rules;
  final List<Map<String, dynamic>> examples;
}

// The per-request part of the prompt (design section 6.2): the names of the present map and three state values.
// What is not here: map ids, coordinates, distances, the user's identity, the room the user is in.
class VoiceContext {
  const VoiceContext({this.rooms = const [], this.points = const [], this.localized = false, this.navigatingTo,
      this.pendingQuestion});
  final List<String> rooms, points;
  final bool localized;
  final String? navigatingTo; // a place name of this map, while directions run
  final String? pendingQuestion;

  // At most [maxNames] names in all (a long list makes every request slow and costly); rooms first.
  static const maxNames = 80;

  String get text {
    final r = rooms.take(maxNames).toList(), p = points.take(maxNames - r.length).toList();
    final lines = [
      'Places: rooms: ${r.join(', ')}; saved points: ${p.join(', ')}.',
      'State: ${localized ? 'position known' : 'position not known yet'}; '
          '${navigatingTo == null ? 'no directions running' : 'directions to the $navigatingTo are running'}.',
      if (pendingQuestion != null) 'Pending question to the user: "$pendingQuestion"',
    ];
    return lines.join('\n');
  }

  List<String> get places => [...rooms, ...points];
}

// A back end for tests: fixed answers, a delay, an error. [calls] counts the requests.
class FakeLlmBackend implements LlmBackend {
  FakeLlmBackend(this.answer, {this.delay = Duration.zero, this.id = 'fake', this.offline = true, this.isReady = true});
  final List<ToolCall> Function(LlmRequest r) answer;
  final Duration delay;
  @override
  final String id;
  @override
  final bool offline;
  bool isReady;
  Object? error; // thrown by the next route()
  final requests = <LlmRequest>[];
  int get calls => requests.length;

  @override
  Future<bool> ready() async => isReady;

  @override
  Future<LlmReply> route(LlmRequest request, {required Duration timeout}) async {
    requests.add(request);
    final sw = Stopwatch()..start();
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    final e = error;
    if (e != null) {
      error = null;
      throw e;
    }
    final c = answer(request);
    return LlmReply(c, backendId: id, millis: sw.elapsedMilliseconds, raw: jsonEncode([for (final x in c) x.toJson()]));
  }
}
