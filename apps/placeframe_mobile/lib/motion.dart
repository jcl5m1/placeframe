// Put down or picked up, from the accelerometer (task #288, change request of user issue 20261129-210952-50d967).
//
// Pure Dart, so it is tested on synthetic traces (test/motion_test.dart). The platform sends raw accelerometer
// samples (Motion.kt, about 25 Hz, m/s^2, device axes: z out of the screen).
//
//   put down   the phone lies flat (the slow gravity direction within 25 degrees of the screen normal) and |a| varies
//              little (standard deviation below stillStd over 1 s; a table that vibrates a little still counts) for
//              stillSeconds
//   picked up  a clear motion of about 1 s, not one spike: the slow gravity direction more than tiltDeg away from
//              where the phone lay, for tiltSeconds; or |a| more than moveDev from g in at least half of the
//              samples of the last second
import 'dart:math' as math;

class PutDownDetector {
  PutDownDetector({
    this.stillSeconds = 2.5,
    this.stillStd = 0.4,
    this.flatDeg = 25,
    this.tiltDeg = 25,
    this.tiltSeconds = 0.6,
    this.moveDev = 0.8,
    this.moveFraction = 0.5,
    this.gravityTau = 0.4,
  });

  final double stillSeconds, stillStd, flatDeg, tiltDeg, tiltSeconds, moveDev, moveFraction, gravityTau;
  static const g0 = 9.81;

  bool still = false;
  final List<(double, double)> _mag = []; // (t, |a|) of the last second
  List<double>? _grav; // low-passed acceleration (the gravity direction)
  List<double>? _down; // the gravity direction when it was put down
  double? _lastT, _quietSince, _tiltSince;

  // One sample at time t (seconds). Returns true or false when the state changes, else null.
  bool? add(double t, double x, double y, double z) {
    final last = _lastT;
    _lastT = t;
    final dt = last == null ? 0.0 : math.max(0.0, t - last);
    final g = _grav;
    if (g == null) {
      _grav = [x, y, z];
    } else {
      final k = 1 - math.exp(-dt / gravityTau);
      _grav = [g[0] + k * (x - g[0]), g[1] + k * (y - g[1]), g[2] + k * (z - g[2])];
    }
    final m = math.sqrt(x * x + y * y + z * z);
    _mag.add((t, m));
    while (_mag.isNotEmpty && t - _mag.first.$1 > 1.0) {
      _mag.removeAt(0);
    }
    final full = _mag.length >= 5 && t - _mag.first.$1 >= 0.9;
    if (!still) {
      final mean = _mag.fold(0.0, (a, s) => a + s.$2) / _mag.length;
      final std = math.sqrt(_mag.fold(0.0, (a, s) => a + (s.$2 - mean) * (s.$2 - mean)) / _mag.length);
      final quiet = full && std < stillStd && _angle(_grav!, const [0, 0, 1]) <= flatDeg ||
          full && std < stillStd && _angle(_grav!, const [0, 0, -1]) <= flatDeg; // face up or face down
      if (!quiet) {
        _quietSince = null;
        return null;
      }
      _quietSince ??= t;
      if (t - _quietSince! < stillSeconds) return null;
      still = true;
      _down = _unit(_grav!);
      _tiltSince = null;
      return true;
    }
    final tilted = _angle(_grav!, _down!) > tiltDeg;
    if (!tilted) {
      _tiltSince = null;
    } else {
      _tiltSince ??= t;
    }
    final moving = full && _mag.where((s) => (s.$2 - g0).abs() > moveDev).length >= moveFraction * _mag.length;
    if (tilted && t - _tiltSince! >= tiltSeconds || moving) {
      still = false;
      _quietSince = null;
      return false;
    }
    return null;
  }

  static List<double> _unit(List<double> v) {
    final n = math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    return n < 1e-9 ? const [0, 0, 1] : [v[0] / n, v[1] / n, v[2] / n];
  }

  static double _angle(List<double> a, List<double> b) {
    final u = _unit(a), w = _unit(b);
    final d = (u[0] * w[0] + u[1] * w[1] + u[2] * w[2]).clamp(-1.0, 1.0);
    return math.acos(d) * 180 / math.pi;
  }
}
