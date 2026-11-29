// The put-down detector (lib/motion.dart, task #288 change request, user issue 20261129-210952-50d967) on
// synthetic accelerometer traces at 25 Hz: lying flat, a bump, a vibrating table, and real pick-ups.
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/motion.dart';

typedef Acc = List<double> Function(double t);

// Runs the trace from t0 to t1; returns the state changes with their times.
List<(double, bool)> run(PutDownDetector d, double t0, double t1, Acc a) {
  final out = <(double, bool)>[];
  for (var t = t0; t < t1; t += 0.04) {
    final v = a(t);
    final c = d.add(t, v[0], v[1], v[2]);
    if (c != null) out.add((t, c));
  }
  return out;
}

final rnd = math.Random(7);
double noise(double s) => (rnd.nextDouble() * 2 - 1) * s;
List<double> flat(double t) => [noise(0.03), noise(0.03), 9.81 + noise(0.05)];
// Held up in the hand, camera forward: gravity along y, hand tremor.
List<double> held(double t) => [noise(0.3), 9.81 + 0.4 * math.sin(7 * t) + noise(0.2), 1.0 + noise(0.3)];

void main() {
  test('put down: flat and still for 2.5 s; not while held up', () {
    final d = PutDownDetector();
    expect(run(d, 0, 20, held), isEmpty);
    final c = run(d, 20, 25, flat);
    expect(c.single.$2, isTrue);
    expect(c.single.$1, inInclusiveRange(22.5, 24.0)); // the window fills, then 2.5 s
  });

  test('face down counts as put down', () {
    final d = PutDownDetector();
    expect(run(d, 0, 5, (t) => [noise(0.03), noise(0.03), -9.81 + noise(0.05)]).single.$2, isTrue);
  });

  test('a bump on the table (one spike) and a vibrating table do not count as a pick-up', () {
    final d = PutDownDetector();
    run(d, 0, 5, flat);
    expect(d.still, isTrue);
    // A knock: 60 ms of 4 m/s^2.
    expect(run(d, 5, 8, (t) => t >= 6 && t < 6.06 ? [3.0, 2.0, 9.81 + 4.0] : flat(t)), isEmpty);
    // A table that vibrates (a fridge, music): 0.3 m/s^2 at 12 Hz for 20 s.
    expect(run(d, 8, 28, (t) => [noise(0.05), noise(0.05), 9.81 + 0.3 * math.sin(2 * math.pi * 12 * t)]), isEmpty);
    // Someone walks past and the table shakes for 0.3 s.
    expect(run(d, 28, 31, (t) => t >= 29 && t < 29.3 ? [noise(1.5), noise(1.5), 9.81 + noise(2.0)] : flat(t)), isEmpty);
    expect(d.still, isTrue);
  });

  test('put down on a vibrating table still counts as put down', () {
    final d = PutDownDetector();
    expect(run(d, 0, 6, (t) => [noise(0.05), noise(0.05), 9.81 + 0.3 * math.sin(2 * math.pi * 12 * t)]).single.$2,
        isTrue);
  });

  test('a real pick-up: lifted and turned upright in about 1 s', () {
    final d = PutDownDetector();
    run(d, 0, 5, flat);
    // From flat (gravity on z) to upright (gravity on y) between 5 and 6 s, with the lift's acceleration.
    List<double> lift(double t) {
      if (t < 5) return flat(t);
      final k = ((t - 5) / 1.0).clamp(0.0, 1.0);
      final a = k * math.pi / 2;
      final push = t < 5.4 ? 1.5 : 0.0;
      return [noise(0.3), 9.81 * math.sin(a) + noise(0.3), 9.81 * math.cos(a) + push + noise(0.3)];
    }

    final c = run(d, 5, 9, (t) => t < 6.2 ? lift(t) : held(t));
    expect(c.single.$2, isFalse);
    expect(c.single.$1, inInclusiveRange(5.4, 6.8)); // within about 1 s of the start of the motion
  });

  test('a pick-up without tilting (lifted flat and carried): the motion of about 1 s counts', () {
    final d = PutDownDetector();
    run(d, 0, 5, flat);
    final c = run(d, 5, 8, (t) => [noise(1.0), noise(1.0), 9.81 + 1.5 * math.sin(2 * math.pi * 2 * t) + noise(0.5)]);
    expect(c.single.$2, isFalse);
    expect(c.single.$1, lessThan(6.5));
  });
}
