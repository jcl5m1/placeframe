import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:placeframe_mobile/age_signal.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('AgeSignal.category', () {
    test('default Play bands and the Apple age gate 18', () {
      expect(AgeSignal.category({'status': 'shared', 'lower': 18}), 'adult');
      expect(AgeSignal.category({'status': 'shared', 'lower': 18, 'upper': null}), 'adult');
      expect(AgeSignal.category({'status': 'shared', 'lower': 0, 'upper': 12}), 'minor');
      expect(AgeSignal.category({'status': 'shared', 'lower': 13, 'upper': 15}), 'minor');
      expect(AgeSignal.category({'status': 'shared', 'lower': 16, 'upper': 17}), 'minor');
      expect(AgeSignal.category({'status': 'shared', 'upper': 12}), 'minor'); // Apple: under 13, no lower bound
    });

    test('a band that crosses 18, or no shared answer, is unknown', () {
      expect(AgeSignal.category({'status': 'shared', 'lower': 15}), 'unknown'); // custom band 15+
      expect(AgeSignal.category({'status': 'shared'}), 'unknown');
      for (final s in ['not_shared', 'verification_required', 'error', 'unsupported']) {
        expect(AgeSignal.category({'status': s, 'lower': 0, 'upper': 12}), 'unknown');
      }
    });
  });

  test('putAgeSignal sends the category and source and returns the stored category', () async {
    late http.Request sent;
    final api = await _api(MockClient((r) async {
      sent = r;
      return http.Response(jsonEncode({'category': 'minor', 'source': 'apple_declared_age_range', 'recorded_at': null}), 200);
    }));
    expect(await api.putAgeSignal('unknown', 'apple_declared_age_range'), 'minor');
    expect(sent.method, 'PUT');
    expect(sent.url.path, endsWith('/account/age-signal'));
    expect(jsonDecode(sent.body), {'category': 'unknown', 'source': 'apple_declared_age_range'});
  });

  test('report does nothing on a platform without a signal', () async {
    var calls = 0;
    final api = await _api(MockClient((r) async {
      calls++;
      return http.Response('{}', 200);
    }));
    expect(await AgeSignal.report(api, force: true), isNull); // the test host is neither Android nor iOS
    expect(calls, 0);
  });
}

class _Auth extends Auth {
  _Auth(super.config);
  @override
  Future<String> token() async => 'token';
}

Future<PlaceframeApi> _api(http.Client client) async {
  SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.invalid'});
  final config = await Config.load();
  return PlaceframeApi(config, _Auth(config), client: client);
}
