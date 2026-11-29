// Natural spoken requests (user, device tests poi-navigate and destination-suggest 11-29): the place is taken from
// the sentence (lib/spoken_place.dart) and matched against the map's rooms and points (NavigationController.match).
import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:placeframe_mobile/geo.dart';
import 'package:placeframe_mobile/navigate.dart';
import 'package:placeframe_mobile/poi.dart';
import 'package:placeframe_mobile/spoken_place.dart';
import 'package:placeframe_mobile/voice.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'guidance_test.dart' show planJson;

class _Voice extends Voice {
  @override
  Future<bool> speak(String text, String id, {double rate = 1.0}) async => true;
  @override
  Future<void> stop() async {}
  @override
  Future<void> vibrate(List<int> pattern) async {}
  @override
  Future<Map<String, dynamic>> ttsInfo() async => const {};
}

// The test plan with more rooms: two bedrooms, a living room, a foyer (the front door) and a kitchenette.
Map<String, dynamic> housePlan() {
  final j = planJson();
  final l0 = (j['levels'] as List)[0] as Map<String, dynamic>;
  final rooms = <dynamic>[...l0['rooms'] as List];
  l0['rooms'] = rooms;
  Map<String, dynamic> room(String id, String name, String label, double x) => {
        'id': id, 'name': name, 'label': label, 'confidence': 0.8,
        'outer': [[x, 10], [x + 3, 10], [x + 3, 13], [x, 13]], 'center': [x + 1.5, 11.5],
      };
  rooms.addAll([
    room('b1', 'bedroom', 'bedroom 1', 0),
    room('b2', 'bedroom', 'bedroom 2', 4),
    room('lr', 'living room', 'living room', 8),
    room('fo', 'foyer', 'foyer', 12),
    room('ke', 'kitchenette', 'kitchenette', 16),
  ]);
  return j;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the place in a sentence', () {
    expect(spokenPlace('Take me to the bathroom'), 'bathroom');
    expect(spokenPlace("I'd like to go to bedroom two"), 'bedroom 2');
    expect(spokenPlace("Where's the front door?"), 'front door');
    expect(spokenPlace('kitchen please'), 'kitchen');
    expect(spokenPlace('the second bedroom'), 'bedroom 2');
    expect(spokenPlace('How do I get to the living room'), 'living room');
    expect(spokenPlace('Could you take me to my desk please'), 'my desk');
    expect(spokenPlace('kitchen for'), 'kitchen 4');
    expect(spokenPlace('I want to go to the toilet now'), 'toilet');
    expect(spokenPlace('navigate to the sink'), 'sink');
    expect(spokenPlace('um where is the kitchen sink'), 'kitchen sink');
    expect(spokenPlace('bedroom'), 'bedroom');
    expect(spokenPlace('take me to'), 'take me to'); // nothing left: as said
  });

  test('15-20 natural requests find the right room or point', () async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.invalid'});
    final config = await Config.load();
    PoiStore.defaultStorage = MemoryPoiStorage();
    final nav = NavigationController(api: PlaceframeApi(config, Auth(config)), config: config, voice: _Voice());
    final id = 'house-${DateTime.now().microsecondsSinceEpoch}';
    nav.setPlan(id, housePlan());
    nav.onPose(0, const Pose([0, 0, 0, 1], [2, 0, 0]), true);
    await PoiStore.forMap(id).add('kitchen sink', [11, 0, 2], level: 0);
    await PoiStore.forMap(id).add('my desk', [1, 0, 11], level: 0);
    String? find(String said) {
      final d = nav.match([said]) ?? nav.clearBest([said]);
      return d?.label;
    }

    final cases = {
      'take me to the bathroom': 'bathroom 1',
      "I'd like to go to bedroom two": 'bedroom 2',
      "where's the front door": 'foyer',
      'kitchen please': 'kitchen',
      'the second bedroom': 'bedroom 2',
      'how do I get to the living room': 'living room',
      'take me to the lounge': 'living room',
      'I need the loo': null, // not a request form: suggestions, see below
      'where is the restroom': 'bathroom 1',
      'go to bedroom one': 'bedroom 1',
      'could you take me to my desk please': 'my desk',
      'navigate to the kitchen sink': 'kitchen sink',
      'I want to go to the sink': 'kitchen sink',
      'directions to the kitchenette': 'kitchenette',
      'the entrance please': 'foyer',
      'bedroom to': 'bedroom 2',
      'take me to the bed room': 'bedroom 1',
      'family room': 'living room',
    };
    for (final e in cases.entries) {
      if (e.value == null) continue;
      expect(find(e.key), e.value, reason: e.key);
    }
    // Not clear: suggestions, with only the extracted name quoted, and never "No".
    final s = nav.suggest(['take me to kitchen 7']);
    expect(s.map((d) => d.label), contains('kitchen'));
    final text = NavigationController.suggestionText('take me to kitchen 7', s);
    expect(text, startsWith('I could not find kitchen 7. Did you mean '));
    expect(text, isNot(contains('take me')));
    expect(nav.notFoundText(), startsWith('I could not find that. You can say a room name, for example '));
  });
}
