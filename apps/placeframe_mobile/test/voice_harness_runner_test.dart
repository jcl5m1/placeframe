// The app side of the voice test harness (work item #563; placeframe-insta360 research/voice_llm/harness.py). It runs
// only when VOICE_QUERIES is set; in a normal test run it is skipped.
//
// For each case of a query set it writes:
//  - "rules": the calls of the app's real string matcher (VoiceCommand.parse and callsFor, the 'rules' back end);
//  - "decisions": for each result file of the harness (VOICE_RESULTS, comma list), what the app does with the model's
//    calls: the validator (validateCalls) and the code rules (CodeRules.apply), with the case's map and state.
// So the harness scores the real matcher and the real code rules, not copies of them.
//
//   VOICE_QUERIES=/abs/queries.json VOICE_RESULTS=/abs/a.json,/abs/b.json VOICE_OUT=/abs/app_rules.json \
//     flutter test test/voice_harness_runner_test.dart
//   python harness.py --rescore /abs/a.json /abs/b.json --app-rules /abs/app_rules.json
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/voice_command.dart';
import 'package:placeframe_mobile/voice_tools.dart';

Map<String, Object?> actionJson(RuleAction a) => switch (a) {
      RunCall(:final place) => {'kind': 'run', 'call': a.call.toJson(), 'place': place},
      AskWhich(:final options, :final reason) => {'kind': 'ask_which', 'call': a.call.toJson(), 'options': options, 'reason': reason},
      Confirm(:final reason, :final place) => {'kind': 'confirm', 'call': a.call.toJson(), 'place': place, 'reason': reason},
      Reject(:final reason) => {'kind': 'reject', 'call': a.call.toJson(), 'reason': reason},
    };

Map<String, Object?> decide(ToolSet tools, List<dynamic> raw, Map<String, dynamic> map, String text, bool pending) {
  final List<ToolCall> calls;
  try {
    calls = [for (final c in raw) ToolCall.fromJson(c as Map<String, dynamic>)];
  } catch (_) {
    return {'validation': 'bad_json', 'actions': const []};
  }
  final v = validateCalls(calls, tools);
  final rooms = (map['rooms'] as List).cast<String>(), points = (map['points'] as List).cast<String>();
  final actions = v.ok ? CodeRules([...rooms, ...points], rooms: rooms.toSet()).apply(v.calls, text, pending: pending) : <RuleAction>[];
  return {
    'validation': v.problem ?? 'ok',
    'calls': [for (final c in v.calls) c.toJson()],
    'actions': [for (final a in actions) actionJson(a)],
  };
}

void main() {
  final env = Platform.environment;
  test('voice harness: the string matcher and the code rules for a query set', () {
    final q = jsonDecode(File(env['VOICE_QUERIES']!).readAsStringSync()) as Map<String, dynamic>;
    final tools = ToolSet.fromJsonText(File('assets/voice/tools.json').readAsStringSync());
    final cases = (q['cases'] as List).cast<Map<String, dynamic>>();
    Map<String, dynamic> mapOf(Map<String, dynamic> c) =>
        (c['map'] != null && q['maps'] != null ? q['maps'][c['map']] : q['map']) as Map<String, dynamic>;
    bool pendingOf(Map<String, dynamic> c) => '${q['states'][c['state'] ?? 'idle']['pending_question'] ?? ''}'.isNotEmpty;

    final rules = [
      for (final c in cases)
        () {
          final v = VoiceCommand.parse(c['text'] as String);
          return {'id': c['id'], 'text': c['text'], 'kind': v.kind.name, 'calls': [for (final x in callsFor(v)) x.toJson()]};
        }()
    ];
    final decisions = <String, Object?>{};
    for (final f in (env['VOICE_RESULTS'] ?? '').split(',').where((s) => s.trim().isNotEmpty)) {
      final d = jsonDecode(File(f.trim()).readAsStringSync()) as Map<String, dynamic>;
      final byId = {for (final c in cases) c['id']: c};
      decisions[f.trim()] = [
        for (final r in (d['rows'] as List).cast<Map<String, dynamic>>())
          if (byId[r['id']] case final c?)
            {'id': r['id'], ...decide(tools, r['calls'] as List, mapOf(c), c['text'] as String, pendingOf(c))}
      ];
    }
    File(env['VOICE_OUT']!).writeAsStringSync(const JsonEncoder.withIndent(' ').convert({
      'tools_version': tools.version,
      'rules': rules,
      'decisions': decisions,
    }));
  }, skip: env['VOICE_QUERIES'] == null ? 'set VOICE_QUERIES (and VOICE_OUT) to run' : false);
}
