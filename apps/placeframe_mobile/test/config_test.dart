import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:shared_preferences/shared_preferences.dart';

// The map-updater URL is never empty when a server is set (#305).
void main() {
  test('no setting: the map-updater next to the server; a saved setting wins; an empty setting is ignored', () async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://host'});
    final c = await Config.load();
    expect(c.mapperUrl, 'https://host/mapper/api');
    c.mapperUrl = 'https://other/mapper/api/';
    expect(c.mapperUrl, 'https://other/mapper/api');
    c.mapperUrl = '';
    expect(c.mapperUrl, 'https://host/mapper/api');
  });

  test('report an issue by voice first (#317): on by default, kept when switched off', () async {
    SharedPreferences.setMockInitialValues({});
    final c = await Config.load();
    expect(c.feedbackMicFirst, isTrue);
    c.feedbackMicFirst = false;
    expect((await Config.load()).feedbackMicFirst, isFalse);
  });
}
