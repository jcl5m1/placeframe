// #567 (decision E): "where is X" says where it is and asks "Do you want directions?"; several matching places: the
// app asks which one. #568: the answers of route_status, describe_surroundings, map_info, set_speech and
// cannot_help, made by code. Both with the string matcher (no model).
import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:placeframe_mobile/guidance.dart';
import 'package:placeframe_mobile/navigate.dart';
import 'package:placeframe_mobile/place_services.dart';
import 'package:placeframe_mobile/voice_command.dart';
import 'package:placeframe_mobile/voice_llm.dart';

import 'guidance_test.dart' show lRoute;
import 'voice_rig.dart';

void main() {
  Future<VoiceRig> say(WidgetTester tester, String text, {List<List<String>> answers = const [], VoiceRig? rig}) async {
    final r = rig ?? await makeRig(tester);
    r.voice.answers.addAll(answers);
    await tester.runAsync(() => r.commands(policy: VoicePolicy.off).run(r.context, [text]));
    return r;
  }

  group('#567 where is X', () {
    for (final s in ['where is the fridge', "where's the fridge", 'find the fridge', 'is there a fridge',
      'how far is the fridge']) {
      test('"$s" is find_place', () => expect(VoiceCommand.parse(s).kind, VoiceCommandKind.findPlace));
    }
    for (final s in ['take me to the fridge', 'go to the fridge', 'directions to the fridge', 'how do I get to the fridge']) {
      test('"$s" is still goTo', () => expect(VoiceCommand.parse(s).kind, VoiceCommandKind.goTo));
    }

    testWidgets('"where is the fridge": where it is, "Do you want directions?", no route; "yes" starts it', (tester) async {
      final r = await say(tester, 'where is the fridge');
      final q = r.voice.spoken.firstWhere((s) => s.endsWith('Do you want directions?'));
      expect(q, startsWith('The fridge is in the kitchen, '));
      final d = r.nav.poiDestinations().firstWhere((d) => d.label == 'fridge');
      expect(q, contains('${metres(d.distance!)} away')); // the number comes from the plan
      expect(r.nav.destination, isNull);
      expect(r.ev('find_place').single['label'], 'fridge');
      final yes = await say(tester, 'where is the fridge', answers: [['yes']]);
      expect(yes.nav.destination?.label, 'fridge');
      final no = await say(tester, 'where is the fridge', answers: [['no']]);
      expect(no.nav.destination, isNull);
      expect(no.voice.spoken.last, 'OK.');
    });

    testWidgets('another command as the answer runs, with no route to the place', (tester) async {
      final r = await say(tester, 'where is the fridge', answers: [['where am I']]);
      expect(r.voice.spoken.last, startsWith('You are in the hallway.'));
      expect(r.nav.destination, isNull);
    });

    testWidgets('a room: "Bedroom 2 is 5 metres away, ..."', (tester) async {
      final r = await say(tester, 'where is bedroom 2');
      expect(r.voice.spoken.any((s) => s.startsWith('Bedroom 2 is ') && s.contains('metres away')), isTrue,
          reason: '${r.voice.spoken}');
    });
  });

  group('#567 several matching places: ask which', () {
    testWidgets('"take me to the bathroom": "Bathroom 1, or bathroom 2?"; "the second one" goes to the second', (tester) async {
      final r = await say(tester, 'take me to the bathroom', answers: [['the second one']]);
      expect(r.voice.spoken, contains('Bathroom 1, or bathroom 2? Or say the name.')); // nearest first
      expect(r.nav.destination?.label, 'bathroom 2');
      final e = r.ev('ask_which').single;
      expect(e['labels'], ['bathroom 1', 'bathroom 2']);
      expect(r.ev('ask_answer').single['phrases'], ['the second one']);
    });

    testWidgets('"the nearest", a number and the name choose', (tester) async {
      expect((await say(tester, 'take me to the bathroom', answers: [['the nearest one']])).nav.destination?.label,
          'bathroom 1');
      expect((await say(tester, 'take me to the toilet', answers: [['two']])).nav.destination?.label, 'bathroom 2');
      expect((await say(tester, 'take me to the bedroom', answers: [['bedroom two']])).nav.destination?.label,
          'bedroom 2');
      expect((await say(tester, 'go to the sink', answers: [['the kitchen sink']])).nav.destination?.label,
          'kitchen sink');
    });

    testWidgets('a full name: a route with no question', (tester) async {
      for (final (s, label) in [('take me to bathroom 2', 'bathroom 2'), ('take me to the kitchen', 'kitchen'),
        ('kitchen sink', 'kitchen sink'), ('take me to the back door', 'back door')]) {
        final r = await say(tester, s);
        expect(r.ev('ask_which'), isEmpty, reason: s);
        expect(r.nav.destination?.label, label, reason: s);
      }
    });

    testWidgets('"stop" during the question cancels it', (tester) async {
      final r = await say(tester, 'take me to the bathroom', answers: [['stop']]);
      expect(r.voice.spoken.last, NavigationController.cancelled);
      expect(r.nav.destination, isNull);
    });

    testWidgets('no answer twice: "OK, cancelled." and no route', (tester) async {
      final r = await say(tester, 'take me to the bedroom');
      expect(r.voice.prompts.length, 2);
      expect(r.voice.spoken.last, NavigationController.cancelled);
      expect(r.nav.destination, isNull);
      expect(r.nav.suggestions, isEmpty);
    });

    testWidgets('a new full command ends the question and runs', (tester) async {
      final r = await say(tester, 'take me to the bedroom', answers: [['take me to the kitchen']]);
      expect(r.nav.destination?.label, 'kitchen');
    });

    testWidgets('"where is the bathroom": which one first, then where it is', (tester) async {
      final r = await say(tester, 'where is the bathroom', answers: [['the first'], ['no']]);
      expect(r.voice.spoken, contains('Bathroom 1, or bathroom 2? Or say the name.'));
      expect(r.voice.spoken.any((s) => s.startsWith('Bathroom 1 is ') && s.endsWith('Do you want directions?')), isTrue);
      expect(r.nav.destination, isNull);
    });

    test('the help text names the new behaviour', () {
      expect(PlaceServices.helpText, contains('Where is the kitchen'));
      expect(PlaceServices.helpText, contains('How much further'));
      expect(PlaceServices.helpText, contains('What is around me'));
      expect(PlaceServices.helpText, contains('Speak slower'));
    });
  });

  group('#568 new answers', () {
    for (final (s, kind) in [
      ('how much further', VoiceCommandKind.routeStatus), ('how far is it', VoiceCommandKind.routeStatus),
      ("what's next", VoiceCommandKind.routeStatus), ('are we there yet', VoiceCommandKind.routeStatus),
      ('what is around me', VoiceCommandKind.describeSurroundings), ("what's nearby", VoiceCommandKind.describeSurroundings),
      ('which map is this', VoiceCommandKind.mapInfo), ('what building is this', VoiceCommandKind.mapInfo),
      ('speak slower', VoiceCommandKind.setSpeech), ('slow down', VoiceCommandKind.setSpeech),
      ('talk faster please', VoiceCommandKind.setSpeech), ('you talk too much', VoiceCommandKind.setSpeech),
      ('be more verbose', VoiceCommandKind.setSpeech), ('is my way clear', VoiceCommandKind.cannotHelp),
      ('is there anything in my way', VoiceCommandKind.cannotHelp), ('read this sign', VoiceCommandKind.cannotHelp),
    ]) {
      test('"$s" is ${kind.name}', () => expect(VoiceCommand.parse(s).kind, kind));
    }

    final answers = <String>[];
    void keep(VoiceRig r) => answers.add(r.voice.spoken.last);

    testWidgets('route_status: no route; a route (numbers from the engine); position uncertain', (tester) async {
      var r = await say(tester, 'how much further');
      expect(r.voice.spoken.last, 'No directions are running.');
      keep(r);
      r = await makeRig(tester);
      final e = r.nav.engine!;
      r.nav.destination = r.nav.destinations().firstWhere((d) => d.label == 'kitchen');
      e.setRoute(NavRoute.fromJson(lRoute(), r.nav.plan!), r.t, goal: 'the kitchen', announced: true);
      r.localize(at: const [2, 0]);
      await say(tester, 'how much further', rig: r);
      expect(r.voice.spoken.last, startsWith('${metres(e.route!.totalM - e.s)} left. '));
      expect(r.voice.spoken.last, endsWith(e.nextInstruction()));
      keep(r);
    });

    testWidgets('describe_surroundings: the room and the nearest places with numbers from the plan', (tester) async {
      final r = await say(tester, 'what is around me');
      final text = r.voice.spoken.last;
      expect(text, startsWith('You are in the hallway. Near you: '));
      final near = r.ev('describe_surroundings').single['near'] as List;
      expect(near.length, inInclusiveRange(2, 3));
      for (final label in near) {
        final d = [...r.nav.poiDestinations(), ...r.nav.destinations()].firstWhere((d) => d.label == label);
        expect(text, contains('${d.spoken}, ${metres(d.distance!)}'));
      }
      keep(r);
      final lost = await say(tester, 'what is around me', rig: await makeRig(tester, localized: false));
      expect(lost.voice.spoken.last, startsWith('Position unknown.'));
      keep(lost);
    });

    testWidgets('map_info, cannot_help', (tester) async {
      final r = await say(tester, 'which map is this');
      expect(r.voice.spoken.last, 'No map is in use. Start localizing first.');
      keep(r);
      final c = await say(tester, 'is my way clear');
      expect(c.voice.spoken.last, PlaceServices.cannotHelpText('cannot_see'));
      expect(c.voice.spoken.last, startsWith('I cannot see obstacles, traffic or text.'));
      keep(c);
    });

    testWidgets('set_speech: the setting changes, is saved, and the speaker uses it', (tester) async {
      final r = await say(tester, 'speak slower');
      expect(r.voice.spoken.last, 'OK, slower.');
      expect(r.nav.config.speechRate, closeTo(0.8, 1e-9));
      expect(r.nav.speaker.rate, closeTo(0.8, 1e-9));
      final again = await tester.runAsync(Config.load);
      expect(again!.speechRate, closeTo(0.8, 1e-9)); // still set after an app restart
      keep(r);
      await say(tester, 'be more verbose', rig: r);
      expect(r.nav.config.verboseSpeech, isTrue);
      await say(tester, 'you talk too much', rig: r);
      expect(r.nav.config.verboseSpeech, isFalse);
      for (var i = 0; i < 12; i++) {
        await say(tester, 'speak faster', rig: r);
      }
      expect(r.nav.config.speechRate, PlaceServices.maxRate);
      expect(r.voice.spoken.last, 'This is already the fastest rate.');
      keep(r);
    });

    test('no new answer has more than 25 words', () {
      for (final a in answers) {
        expect(a.split(RegExp(r'\s+')).length, lessThanOrEqualTo(25), reason: a);
      }
      for (final reason in ['out_of_scope', 'cannot_see', 'not_supported']) {
        expect(PlaceServices.cannotHelpText(reason).split(' ').length, lessThanOrEqualTo(25));
      }
    });
  });
}
