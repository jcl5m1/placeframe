// The tool layer of voice understanding (work item #561): the neutral tool list (assets/voice/tools.json, the same
// file as research/voice_llm/tools.json of placeframe-insta360), a tool call, the validator and the code rules that
// run after any language model back end. Pure Dart, no Flutter: the harness runs the same rules.
//
// A back end gives 0, 1 or 2 tool calls. The app checks them here (known tool, known arguments, allowed values, at
// most 2 calls, two calls only for a safe pair), then the code rules decide for each call: run it, ask which place
// the user means, or ask a yes/no question first. A model never chooses between places, and a route never starts to
// a place that the user did not name without a question.
import 'dart:convert';

class ToolSpec {
  ToolSpec(this.name, this.description, this.parameters, this.required);

  factory ToolSpec.fromJson(Map<String, dynamic> j) => ToolSpec(
      j['name'] as String,
      j['description'] as String,
      {for (final e in (j['parameters'] as Map<String, dynamic>).entries) e.key: e.value as Map<String, dynamic>},
      [for (final r in (j['required'] as List? ?? const [])) r as String]);

  final String name, description;
  final Map<String, Map<String, dynamic>> parameters; // argument -> JSON Schema
  final List<String> required;

  List<String>? enumOf(String arg) => (parameters[arg]?['enum'] as List?)?.cast<String>();
}

class ToolSet {
  ToolSet(this.tools, {this.version = ''});

  // [version]: a short hash of the file's bytes, so the app, the server and the harness can tell that they use the
  // same list.
  factory ToolSet.fromJsonText(String text) {
    final j = jsonDecode(text) as Map<String, dynamic>;
    return ToolSet([for (final t in (j['tools'] as List)) ToolSpec.fromJson(t as Map<String, dynamic>)],
        version: contentVersion(text));
  }

  final List<ToolSpec> tools;
  final String version;

  ToolSpec? operator [](String name) => tools.where((t) => t.name == name).firstOrNull;
  Iterable<String> get names => tools.map((t) => t.name);
}

// FNV-1a (32 bit) of the UTF-8 bytes, as 8 hex digits: the version of a text asset. The server computes the same
// value (mapper/voice.py content_version).
String contentVersion(String text) {
  var h = 0x811c9dc5;
  for (final b in utf8.encode(text)) {
    h ^= b;
    h = (h * 0x01000193) & 0xffffffff;
  }
  return h.toRadixString(16).padLeft(8, '0');
}

class ToolCall {
  const ToolCall(this.name, [this.args = const {}]);

  // {"tool": "navigate_to", "place": "kitchen"} (the harness and the JSON mode) or {"name": .., "arguments": {..}}.
  factory ToolCall.fromJson(Map<String, dynamic> j) {
    if (j['tool'] is String) {
      return ToolCall(j['tool'] as String, {for (final e in j.entries) if (e.key != 'tool') e.key: e.value});
    }
    return ToolCall((j['name'] as String?) ?? '', ((j['arguments'] ?? j['input']) as Map?)?.cast<String, Object?>() ?? {});
  }

  final String name;
  final Map<String, Object?> args;

  String arg(String k) => args[k] is String ? (args[k] as String).trim() : '';
  List<String> listArg(String k) => args[k] is List ? [for (final v in args[k] as List) if (v is String) v] : const [];

  Map<String, Object?> toJson() => {'tool': name, ...args};
  @override
  String toString() => jsonEncode(toJson());
}

// ------------------------------------------------------------------------------------------------ validation

// The tools that take a place name.
const placeTools = {'navigate_to', 'find_place', 'delete_point', 'rename_place'};
// The tools that start a route or change data: never run on a guess.
const actionTools = {'navigate_to', 'delete_point', 'rename_place', 'add_point'};

// Null when [c] is valid for [tools], else the problem: unknown_tool, missing_arg, extra_arg, bad_type, bad_enum.
String? validateCall(ToolCall c, ToolSet tools) {
  final t = tools[c.name];
  if (t == null) return 'unknown_tool';
  for (final k in t.required) {
    if (!c.args.containsKey(k)) return 'missing_arg';
  }
  for (final e in c.args.entries) {
    final schema = t.parameters[e.key];
    if (schema == null) return 'extra_arg';
    final v = e.value;
    if (schema['type'] == 'string') {
      if (v is! String) return 'bad_type';
      if (t.required.contains(e.key) && v.trim().isEmpty) return 'missing_arg';
      if (v.length > 200) return 'bad_type';
      final allowed = t.enumOf(e.key);
      if (allowed != null && !allowed.contains(v)) return 'bad_enum';
    } else if (schema['type'] == 'array') {
      if (v is! List || v.any((x) => x is! String) || v.length > 3) return 'bad_type';
    }
  }
  return null;
}

// Two calls in one answer only for these pairs, in this order ("stop and tell me where I am", "add a point called
// piano and then take me to the sofa"). Any other second call is dropped: only the first runs.
bool safePair(String a, String b) {
  const never = {'delete_point', 'rename_place', 'ask_user', 'cannot_help', 'open_screen', 'help', 'repeat'};
  const readOnly = {'where_am_i', 'describe_surroundings', 'route_status', 'list_places', 'map_info', 'find_place'};
  if (a == b || never.contains(a) || never.contains(b)) return false;
  if (b == 'stop_navigation') return false; // a stop comes first
  if (a == 'navigate_to') return b == 'set_speech';
  if (b == 'navigate_to') return const {'stop_navigation', 'where_am_i', 'add_point', 'set_speech', 'list_places'}.contains(a);
  return (readOnly.contains(a) || a == 'stop_navigation' || a == 'set_speech' || a == 'add_point') &&
      (readOnly.contains(b) || b == 'set_speech');
}

class Validated {
  const Validated(this.calls, this.problem);
  final List<ToolCall> calls; // the calls to run (empty: none is valid)
  final String? problem; // null: all valid; else no_call, too_many, unsafe_pair (first call kept), or a call's problem
  bool get ok => calls.isNotEmpty;
}

Validated validateCalls(List<ToolCall> calls, ToolSet tools) {
  if (calls.isEmpty) return const Validated([], 'no_call');
  if (calls.length > 2) return const Validated([], 'too_many');
  for (final c in calls) {
    final bad = validateCall(c, tools);
    if (bad != null) return Validated(const [], bad);
  }
  if (calls.length == 2 && !safePair(calls[0].name, calls[1].name)) return Validated([calls.first], 'unsafe_pair');
  return Validated(calls, null);
}

// ------------------------------------------------------------------------------------------------ code rules

sealed class RuleAction {
  const RuleAction(this.call);
  final ToolCall call;
}

// Run the call as it is ([place]: the place name of this map that the call's place means, when one is clear).
class RunCall extends RuleAction {
  const RunCall(super.call, {this.place});
  final String? place;
}

// Several places fit the user's words: ask which one ([options]: place names of this map).
class AskWhich extends RuleAction {
  const AskWhich(super.call, this.options, this.reason);
  final List<String> options;
  final String reason; // said_ambiguous, room_number
}

// A yes/no question before the call runs: the model inferred the place, the user corrected the request, or the call
// changes data.
class Confirm extends RuleAction {
  const Confirm(super.call, this.reason, {this.place});
  final String reason; // inferred_place, correction, changes_data
  final String? place;
}

// The call is not acted on; the request goes to the fallback (the string matcher).
class Reject extends RuleAction {
  const Reject(super.call, this.reason);
  final String reason;
}

class CodeRules {
  CodeRules(this.places, {Map<String, String>? synonyms, Set<String>? rooms})
      : synonyms = synonyms ?? defaultSynonyms,
        rooms = rooms ?? const {};

  // The place names of the present map: rooms (their spoken labels) and saved points.
  final List<String> places;
  // The names in [places] that are rooms: a word that fits two or more rooms ("bathroom") means a room, not also a
  // point that has the word ("bathroom sink").
  final Set<String> rooms;
  final Map<String, String> synonyms; // a word the user says -> the word in place names

  static const defaultSynonyms = {
    'toilet': 'bathroom', 'restroom': 'bathroom', 'washroom': 'bathroom', 'loo': 'bathroom', 'wc': 'bathroom',
    'lavatory': 'bathroom', 'couch': 'sofa', 'lounge': 'living room', 'bed': 'bedroom', 'study': 'office',
    'corridor': 'hallway', 'hall': 'hallway', 'refrigerator': 'fridge',
  };

  // Words that are part of many names or of the request itself: they do not single out a place.
  static const _generic = {
    'room', 'rooms', 'point', 'points', 'place', 'places', 'area', 'spot', 'side', 'this', 'that', 'there', 'here',
    'where', 'take', 'want', 'need', 'would', 'like', 'please', 'find', 'directions', 'guide', 'with', 'from', 'into',
    'main', 'level', 'floor', 'the', 'my', 'and', 'then', 'what', 'which', 'nearest', 'closest',
  };

  static final _correction = RegExp(
      r"\b(no wait|wait no|wait|i mean|i meant|actually|no no|scratch that|rather|instead|sorry|not the)\b");
  static final _nearWords = RegExp(
      r"\b(around|near|nearby|close|closest|next to|beside|surround\w*|vicinity|neighbou?r\w*|what is here|what's here|describe)\b");

  // The actions for [calls] (validated already), for the user's words [text]. [pending]: the request answers a
  // question of the app, so a place in it can come from the question ("the second one").
  List<RuleAction> apply(List<ToolCall> calls, String text, {bool pending = false}) {
    final out = <RuleAction>[];
    for (final c in calls) {
      final a = _one(c, text, pending: pending);
      out.add(a);
      if (a is! RunCall) break; // a question or a rejection: the next call waits for it (or is not done)
    }
    return out;
  }

  RuleAction _one(ToolCall c, String text, {required bool pending}) {
    if (c.name == 'describe_surroundings' && !_nearWords.hasMatch(norm(text))) {
      return Reject(c, 'describe_without_near_word');
    }
    if (!placeTools.contains(c.name)) return RunCall(c);
    final place = resolve(c.arg('place'));
    if (c.name == 'delete_point' || c.name == 'rename_place') return Confirm(c, 'changes_data', place: place);
    if (pending) return RunCall(c, place: place);
    final which = ambiguous(text);
    if (which != null) return AskWhich(c, which.$1, which.$2);
    if (c.name == 'navigate_to') {
      if (_correction.hasMatch(norm(text))) return Confirm(c, 'correction', place: place);
      if (place != null && !named(place, text)) return Confirm(c, 'inferred_place', place: place);
    }
    return RunCall(c, place: place);
  }

  // The place name of this map that [words] mean: the same name, a synonym of it, or the only name that contains
  // the words; null when none or several.
  String? resolve(String words) {
    final q = _syn(norm(words));
    if (q.isEmpty) return null;
    for (final n in places) {
      if (norm(n) == q || _squash(norm(n)) == _squash(q)) return n;
    }
    final hits = [
      for (final n in places)
        if (' ${norm(n)} '.contains(' $q ') || norm(n).replaceAll(RegExp(r'\s+\d+$'), '') == q) n
    ];
    return hits.length == 1 ? hits.first : null;
  }

  // The user's own words single out [place]: its whole name, or its last word when that is not a number.
  bool named(String place, String text) {
    final t = _syn(norm(text)), n = norm(place);
    if (_has(t, n)) return true;
    final last = n.split(' ').last;
    return !RegExp(r'^\d+$').hasMatch(last) && !_generic.contains(last) && ' $t '.contains(' $last ');
  }

  // Several places fit the user's words and no full place name is in them: ("bedroom" with bedroom 1 and bedroom 2,
  // "sink" with kitchen sink and bathroom sink, "room 2" with bedroom 2 and bathroom 2). Null: not ambiguous.
  (List<String>, String)? ambiguous(String text) {
    final t = _syn(norm(text));
    if (places.any((n) => _has(t, norm(n)))) return null;
    // "room 2": the rooms whose name ends with a word ending in "room" and the number.
    final rn = RegExp(r'\broom (\d+)\b').firstMatch(t);
    if (rn != null) {
      final hits = [for (final n in places) if (RegExp('room ${rn.group(1)}\$').hasMatch(norm(n))) n];
      if (hits.isNotEmpty) return (hits, 'room_number');
    }
    for (final w in t.split(' ')) {
      if (w.length < 4 || _generic.contains(w)) continue;
      final hits = [for (final n in places) if (norm(n).split(' ').contains(w) || _plural(w, norm(n))) n];
      final roomHits = [for (final n in hits) if (rooms.contains(n)) n];
      if (roomHits.length > 1) return (roomHits, 'said_ambiguous');
      if (hits.length > 1) return (hits, 'said_ambiguous');
    }
    return null;
  }

  static bool _plural(String w, String name) => w.endsWith('s') && name.split(' ').contains(w.substring(0, w.length - 1));

  // The whole name [n] is in [t]: as words, or as consecutive words with the spaces left out ("class room 102" is
  // "classroom 102"); "bedroom 2" is not in "bedroom 20".
  static bool _has(String t, String n) {
    if (n.isEmpty) return false;
    if (' $t '.contains(' $n ')) return true;
    final s = _squash(n), words = t.split(' ');
    for (var i = 0; i < words.length; i++) {
      var acc = '';
      for (var j = i; j < words.length && acc.length < s.length; j++) {
        acc += words[j];
        if (acc == s) return true;
      }
    }
    return false;
  }

  static String _squash(String s) => s.replaceAll(' ', '');

  String _syn(String t) => t.split(' ').map((w) => synonyms[w] ?? w).join(' ');

  // Lower case, no punctuation (apostrophes stay), number words after a word as digits ("bedroom two" ->
  // "bedroom 2"), a run of spoken digits as one number ("room one oh two" -> "room 102"), no leading article.
  static String norm(String s) {
    final w = s.toLowerCase().replaceAll('’', "'").replaceAll(RegExp(r"[^\p{L}\p{N}\s']", unicode: true), ' ')
        .split(RegExp(r'\s+')).where((x) => x.isNotEmpty).toList();
    const numbers = {'zero': '0', 'one': '1', 'two': '2', 'three': '3', 'four': '4', 'five': '5', 'six': '6',
        'seven': '7', 'eight': '8', 'nine': '9', 'ten': '10'};
    for (var i = 1; i < w.length; i++) {
      final n = numbers[w[i]];
      if (n != null && !const {'the', 'a', 'no', 'this', 'that', 'which', 'any'}.contains(w[i - 1])) w[i] = n;
    }
    // "1 oh 2" -> "102": a run of single digits with an "oh" or "zero" in it.
    final out = <String>[];
    for (var i = 0; i < w.length; i++) {
      bool digit(String x) => RegExp(r'^\d$').hasMatch(x);
      if (i > 0 && digit(w[i])) {
        var j = i, run = '', oh = false;
        while (j < w.length && (digit(w[j]) || (w[j] == 'oh' && j > i && j + 1 < w.length && digit(w[j + 1])))) {
          oh |= w[j] == 'oh';
          run += w[j] == 'oh' ? '0' : w[j];
          j++;
        }
        if (oh && run.length >= 3) {
          out.add(run);
          i = j - 1;
          continue;
        }
      }
      out.add(w[i]);
    }
    while (out.isNotEmpty && const {'the', 'my', 'a', 'an'}.contains(out.first)) {
      out.removeAt(0);
    }
    return out.join(' ');
  }
}

// "Bathroom 1, or bathroom 2?"; "The kitchen sink, the bathroom sink, or the fridge?"
String whichQuestion(List<String> spoken) {
  if (spoken.isEmpty) return '';
  final list = spoken.length == 1
      ? spoken.first
      : '${spoken.sublist(0, spoken.length - 1).join(', ')}, or ${spoken.last}';
  return '${list[0].toUpperCase()}${list.substring(1)}?';
}
