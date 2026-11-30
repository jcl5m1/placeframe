import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:placeframe_mobile/localization.dart';

final _now = DateTime.utc(2026, 11, 30, 12);

Position _fix({double ageSeconds = 5, double accuracy = 8}) => Position(
      latitude: 37.4219,
      longitude: -122.0841,
      altitude: 12.5,
      accuracy: accuracy,
      timestamp: _now.subtract(Duration(milliseconds: (ageSeconds * 1000).round())),
      altitudeAccuracy: 3,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

void main() {
  test('a recent, accurate fix is sent with its accuracy', () {
    expect(positionHint(_fix(), _now), {
      'latitude': 37.4219,
      'longitude': -122.0841,
      'altitude': 12.5,
      'horizontal_accuracy': 8.0,
    });
    expect(positionHint(_fix(ageSeconds: 59, accuracy: 49), _now), isNotNull);
  });

  test('no fix, an old fix or an inaccurate fix: no hint', () {
    expect(positionHint(null, _now), isNull);
    expect(positionHint(_fix(ageSeconds: 61), _now), isNull);
    expect(positionHint(_fix(ageSeconds: 600), _now), isNull);
    expect(positionHint(_fix(accuracy: 50), _now), isNull);
    expect(positionHint(_fix(accuracy: 120), _now), isNull);
    expect(positionHint(_fix(accuracy: 0), _now), isNull); // accuracy unknown
  });

  test('a fix stamped far in the future (a wrong clock) is not trusted', () {
    expect(positionHint(_fix(ageSeconds: -120), _now), isNull);
  });
}
