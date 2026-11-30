// Task #343: turning "Odometry only" sends the next frame to the localizer at once, once per transition, with at
// least OdometryOnlyRequery.minGapSeconds between two such extra queries.
import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/guidance.dart';

void main() {
  test('a transition into odometry only makes the next frame due, once', () {
    final r = OdometryOnlyRequery();
    expect(r.observe(false), isFalse);
    expect(r.due(10), isFalse);
    expect(r.observe(true), isTrue);
    expect(r.due(10), isTrue);
    r.sent(10, extra: true);
    expect(r.extraQueries, 1);
    // Still odometry only: no more extra queries, the normal rate goes on.
    expect(r.observe(true), isFalse);
    expect(r.due(11), isFalse);
    expect(r.due(100), isFalse);
    expect(r.transitions, 1);
  });

  test('a status that flips back and forth keeps the minimum gap between extra queries', () {
    final r = OdometryOnlyRequery();
    r.observe(true);
    r.sent(10, extra: true);
    r.observe(false);
    r.observe(true); // a second transition 1 s later
    expect(r.due(11), isFalse);
    expect(r.due(10 + OdometryOnlyRequery.minGapSeconds - 0.1), isFalse);
    expect(r.due(10 + OdometryOnlyRequery.minGapSeconds), isTrue);
    r.sent(15, extra: true);
    expect(r.due(16), isFalse);
    expect(r.transitions, 2);
    expect(r.extraQueries, 2);
  });

  test('back to localized before the gap: the pending query is dropped', () {
    final r = OdometryOnlyRequery();
    r.observe(true);
    r.sent(10, extra: true);
    r.observe(false);
    r.observe(true);
    r.observe(false);
    expect(r.due(20), isFalse);
  });

  test('a frame sent anyway serves as the extra query and does not start the gap', () {
    final r = OdometryOnlyRequery();
    r.observe(true);
    r.sent(10, extra: false); // not in tracking mode: the frame went out at the normal rate
    expect(r.due(10.5), isFalse);
    expect(r.extraQueries, 0);
    r.observe(false);
    r.observe(true);
    expect(r.due(11), isTrue);
  });

  test('reset forgets the state', () {
    final r = OdometryOnlyRequery();
    r.observe(true);
    r.sent(10, extra: true);
    r.reset();
    expect(r.observe(true), isTrue);
    expect(r.due(10.5), isTrue);
  });
}
