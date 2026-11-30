// Task #318: the big microphone button understands many ways to ask for help and the commands of the buttons.
import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/voice_command.dart';

void main() {
  VoiceCommandKind kind(String s) => VoiceCommand.parse(s).kind;

  test('many ways to ask for help', () {
    for (final s in [
      'help', 'Help!', 'help me', 'help me please', 'please help', 'I need help', 'can you help me',
      'what can you do', 'What can you do?', 'what can I say', 'what can I ask', 'what can I do', 'what do you do',
      'what does this app do', 'what are the commands', 'what are my options', 'what commands are there',
      'what options do I have', 'tell me the commands', 'tell me what you can do', 'show me the commands',
      'give me the options', 'how does this work', 'how does this app work', 'how do I use this', 'how do I use this app',
      'how can you help', 'list commands', 'commands', 'options', 'instructions', 'menu', 'what now', 'what do I do now',
    ]) {
      expect(kind(s), VoiceCommandKind.help, reason: s);
    }
    expect(VoiceCommand.helpText, contains('Where am I'));
  });

  test('the commands of the buttons', () {
    for (final s in ['where am I', 'Where am I?', 'where are we', 'what room am I in', 'my location', 'tell me where I am']) {
      expect(kind(s), VoiceCommandKind.whereAmI, reason: s);
    }
    for (final s in ['stop', 'stop directions', 'stop navigation', 'cancel the route', 'cancel']) {
      expect(kind(s), VoiceCommandKind.stopDirections, reason: s);
    }
    for (final s in ['repeat', 'repeat that', 'say that again', 'what was that']) {
      expect(kind(s), VoiceCommandKind.repeat, reason: s);
    }
    for (final s in ['get directions', 'directions', 'I need directions', 'navigate']) {
      expect(kind(s), VoiceCommandKind.getDirections, reason: s);
    }
    expect(kind('list points'), VoiceCommandKind.listPoints);
    expect(kind('list my points'), VoiceCommandKind.listPoints);
    expect(VoiceCommand.parse('add a point').text, '');
    expect(kind('add a point'), VoiceCommandKind.addPoint);
    expect(VoiceCommand.parse('add a point called front door').text, 'front door');
    expect(VoiceCommand.parse('delete front door').kind, VoiceCommandKind.deletePoint);
    final r = VoiceCommand.parse('rename front door to back door');
    expect((r.kind, r.text, r.newName), (VoiceCommandKind.renamePoint, 'front door', 'back door'));
  });

  test('a destination: "take me to ..." and other ways', () {
    for (final (s, place) in [
      ('take me to the kitchen', 'the kitchen'), ('directions to my bed', 'my bed'), ('go to bedroom 2', 'bedroom 2'),
      ('navigate to the stove', 'the stove'), ('where is the sofa', 'the sofa'), ('how do I get to the toilet', 'the toilet'),
      ("I'd like to go to the bathroom please", 'the bathroom'),
    ]) {
      final c = VoiceCommand.parse(s);
      expect((c.kind, c.text), (VoiceCommandKind.goTo, place), reason: s);
    }
  });

  test('other phrases are not commands; the first alternative that is a command wins', () {
    expect(kind('kitchen'), VoiceCommandKind.unknown);
    expect(kind(''), VoiceCommandKind.unknown);
    expect(VoiceCommand.fromAlternatives(['health', 'help']).kind, VoiceCommandKind.help);
    expect(VoiceCommand.fromAlternatives(['blue sky']).text, 'blue sky');
    expect(VoiceCommand.notUnderstood('blue sky'), 'I did not understand: blue sky. Say help to hear what you can say.');
  });
}
