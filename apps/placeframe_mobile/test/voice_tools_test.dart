// #561: the tool list, the validator and the code rules of lib/voice_tools.dart (pure Dart).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/voice_tools.dart';

void main() {
  final toolsText = File('assets/voice/tools.json').readAsStringSync();
  final tools = ToolSet.fromJsonText(toolsText);

  group('assets', () {
    test('17 tools; the version is the content hash that the server and the harness compute', () {
      expect(tools.tools.length, 17);
      expect(tools.version, '9b067933');
      expect(contentVersion(File('assets/voice/prompt.json').readAsStringSync()), '2555fad3');
    });

    // The one source of the tool list and the prompt is research/voice_llm/ of placeframe-insta360. On the lab
    // machine the test compares the bytes; elsewhere (CI) the hashes above do the same job.
    for (final name in ['tools.json', 'prompt.json']) {
      final research = File('${Platform.environment['HOME']}/github/placeframe-insta360/research/voice_llm/$name');
      test('assets/voice/$name is byte-equal to research/voice_llm/$name', () {
        expect(File('assets/voice/$name').readAsBytesSync(), research.readAsBytesSync());
      }, skip: research.existsSync() ? false : 'placeframe-insta360 is not on this machine');
    }

    test('one changed byte gives another version', () {
      final changed = toolsText.replaceFirst('where_am_i', 'where_am_I');
      expect(ToolSet.fromJsonText(changed).version, isNot(tools.version));
    });
  });

  group('validator', () {
    test('valid calls pass', () {
      for (final c in [
        const ToolCall('where_am_i'),
        const ToolCall('navigate_to', {'place': 'kitchen'}),
        const ToolCall('set_speech', {'change': 'slower'}),
        const ToolCall('ask_user', {'question': 'Which one?', 'options': ['bedroom 1', 'bedroom 2']}),
        const ToolCall('rename_place', {'place': 'bedroom 2', 'new_name': 'office'}),
      ]) {
        expect(validateCall(c, tools), isNull, reason: '$c');
      }
    });

    test('unknown tool, missing argument, bad enum, wrong type, extra argument: rejected', () {
      expect(validateCall(const ToolCall('open_door'), tools), 'unknown_tool');
      expect(validateCall(const ToolCall('navigate_to'), tools), 'missing_arg');
      expect(validateCall(const ToolCall('navigate_to', {'place': '  '}), tools), 'missing_arg');
      expect(validateCall(const ToolCall('set_speech', {'change': 'louder'}), tools), 'bad_enum');
      expect(validateCall(const ToolCall('open_screen', {'screen': 'camera_roll'}), tools), 'bad_enum');
      expect(validateCall(const ToolCall('navigate_to', {'place': 3}), tools), 'bad_type');
      expect(validateCall(const ToolCall('where_am_i', {'x': 1.5}), tools), 'extra_arg');
      expect(validateCall(const ToolCall('ask_user', {'question': 'Which?', 'options': ['a', 'b', 'c', 'd']}), tools),
          'bad_type');
    });

    test('at most 2 calls; a pair that is not safe keeps only the first call', () {
      const go = ToolCall('navigate_to', {'place': 'kitchen'});
      expect(validateCalls(const [], tools).problem, 'no_call');
      expect(validateCalls([go, go, go], tools).ok, isFalse);
      expect(validateCalls([go, go, go], tools).problem, 'too_many');
      final stopGo = validateCalls([const ToolCall('stop_navigation'), go], tools);
      expect((stopGo.ok, stopGo.calls.length, stopGo.problem), (true, 2, null));
      final unsafe = validateCalls([go, const ToolCall('delete_point', {'place': 'fridge'})], tools);
      expect((unsafe.calls.single.name, unsafe.problem), ('navigate_to', 'unsafe_pair'));
      expect(validateCalls([go, const ToolCall('navigate_to', {'place': 'office'})], tools).calls.length, 1);
      expect(validateCalls([const ToolCall('where_am_i'), const ToolCall('stop_navigation')], tools).problem,
          'unsafe_pair');
      expect(validateCalls([const ToolCall('where_am_i'), const ToolCall('bogus')], tools).problem, 'unknown_tool');
    });

    test('the pairs of the test set are safe', () {
      for (final (a, b) in [
        ('stop_navigation', 'navigate_to'), ('where_am_i', 'navigate_to'), ('add_point', 'navigate_to'),
        ('navigate_to', 'set_speech'), ('set_speech', 'navigate_to'), ('list_places', 'where_am_i'),
        ('where_am_i', 'list_places'), ('stop_navigation', 'where_am_i'), ('stop_navigation', 'list_places'),
      ]) {
        expect(safePair(a, b), isTrue, reason: '$a, $b');
      }
    });

    test('a call from JSON: the harness form and the tool-use form', () {
      final a = ToolCall.fromJson({'tool': 'navigate_to', 'place': 'kitchen'});
      final b = ToolCall.fromJson({'name': 'navigate_to', 'arguments': {'place': 'kitchen'}});
      expect((a.name, a.arg('place')), ('navigate_to', 'kitchen'));
      expect((b.name, b.arg('place')), ('navigate_to', 'kitchen'));
      expect(a.toJson(), {'tool': 'navigate_to', 'place': 'kitchen'});
    });
  });

  group('code rules', () {
    // The test map of research/voice_llm/queries.json.
    final rules = CodeRules(const [
      'kitchen', 'living room', 'bedroom 1', 'bedroom 2', 'bathroom 1', 'bathroom 2', 'hallway', 'office', 'garage',
      'front door', 'back door', 'fridge', 'kitchen sink', 'bathroom sink', 'my desk', 'coffee machine', 'sofa',
      'washing machine',
    ], rooms: const {'kitchen', 'living room', 'bedroom 1', 'bedroom 2', 'bathroom 1', 'bathroom 2', 'hallway', 'office',
      'garage'});
    RuleAction one(String text, ToolCall c, {bool pending = false}) => rules.apply([c], text, pending: pending).single;
    ToolCall go(String p) => ToolCall('navigate_to', {'place': p});

    test('several places fit the words and the model chose one: ask which', () {
      final a = one('take me to the bedroom', go('bedroom 1'));
      expect(a, isA<AskWhich>());
      expect((a as AskWhich).options, ['bedroom 1', 'bedroom 2']);
      expect(whichQuestion(a.options), 'Bedroom 1, or bedroom 2?');
      expect((one('go to the sink', go('kitchen sink')) as AskWhich).options, ['kitchen sink', 'bathroom sink']);
      expect((one('I need the toilet', go('bathroom 1')) as AskWhich).options, ['bathroom 1', 'bathroom 2']);
      expect(one('where is the door', ToolCall('find_place', {'place': 'front door'})), isA<AskWhich>());
    });

    test('"room 2": ask, also when only one name fits', () {
      final a = one('take me to room 2', go('bedroom 2'));
      expect((a as AskWhich).options, ['bedroom 2', 'bathroom 2']);
      expect(one('take me to room two', go('bedroom 2')), isA<AskWhich>());
    });

    test('a full name in the words is not ambiguous', () {
      for (final (text, place) in [
        ('take me to bedroom 2', 'bedroom 2'), ('take me to bedroom two', 'bedroom 2'),
        ('go to the kitchen sink', 'kitchen sink'), ('take me to the kitchen', 'kitchen'),
        ('take me to the back door please', 'back door'),
      ]) {
        final a = one(text, go(place));
        expect(a, isA<RunCall>(), reason: text);
        expect((a as RunCall).place, place);
      }
      // "class room 102" is "classroom 102"; "bedroom 2" is not in "bedroom 20".
      final school = CodeRules(const ['classroom 102', 'classroom 104', 'bedroom 2', 'bedroom 20']);
      expect(school.apply([go('classroom 102')], 'go to class room one oh two').single, isA<RunCall>());
      expect(school.apply([go('classroom 102')], 'go to class room 102').single, isA<RunCall>());
      expect(school.named('bedroom 2', 'take me to bedroom 20'), isFalse);
    });

    test('the model inferred the place: "To the X?" first', () {
      final a = one('I need a coffee', go('coffee machine'));
      expect((a as Confirm).reason, 'inferred_place');
      expect(a.place, 'coffee machine');
      expect(one('I want to sit on the couch', go('sofa')), isA<RunCall>()); // a synonym is the user's word
      expect(one('take me to my desk', go('my desk')), isA<RunCall>());
    });

    test('a corrected request asks before the route starts', () {
      final a = one('take me to the kitchen, no wait, the office', go('office'));
      expect((a as Confirm).reason, 'correction');
      expect(a.place, 'office');
    });

    test('delete and rename: always a yes/no question', () {
      expect((one('delete the fridge', const ToolCall('delete_point', {'place': 'fridge'})) as Confirm).reason,
          'changes_data');
      expect(one('rename the sofa to couch', const ToolCall('rename_place', {'place': 'sofa', 'new_name': 'couch'})),
          isA<Confirm>());
      expect(one('yes', const ToolCall('delete_point', {'place': 'fridge'}), pending: true), isA<Confirm>());
    });

    test('describe_surroundings only with a word such as "around" or "near"', () {
      expect(one("what's around me", const ToolCall('describe_surroundings')), isA<RunCall>());
      expect(one('what is near', const ToolCall('describe_surroundings')), isA<RunCall>());
      expect(one("I'm hungry", const ToolCall('describe_surroundings')), isA<Reject>());
    });

    test('an answer to a question: the place may come from the question', () {
      expect(one('the second one', go('bedroom 2'), pending: true), isA<RunCall>());
      expect(one('yes', go('coffee machine'), pending: true), isA<RunCall>());
    });

    test('a question stops the calls after it', () {
      final a = rules.apply([go('bedroom 1'), const ToolCall('set_speech', {'change': 'slower'})],
          'take me to the bedroom and speak slower');
      expect(a.length, 1);
      expect(a.single, isA<AskWhich>());
      final b = rules.apply([const ToolCall('stop_navigation'), const ToolCall('where_am_i')], 'stop and where am I');
      expect(b.length, 2);
    });

    test('resolve: the place name of the map for the model\'s words', () {
      expect(rules.resolve('the Kitchen'), 'kitchen');
      expect(rules.resolve('bedroom two'), 'bedroom 2');
      expect(rules.resolve('desk'), 'my desk');
      expect(rules.resolve('restroom'), isNull); // two bathrooms
      expect(rules.resolve('piano'), isNull);
    });
  });
}
