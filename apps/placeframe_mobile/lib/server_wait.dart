import 'dart:math' as math;

import 'api.dart';

// What an answer of the localize endpoints means for the next frame.
enum ServerAnswer {
  mapLoading, // 503 with extra.code map_loading: the server loads the map; not an error
  loadingTooLong, // map_loading for longer than ServerWait.loadingLimitSeconds: an error from here
  unavailable, // a network error, or 502, 503, 504: back off
  rateLimited, // 429: wait Retry-After
  other, // any other error: the next frame at the normal rate
}

// When the next frame may go to the server after an error answer. Times are seconds on one clock that only goes
// forward (the caller's).
//
// - 503 with extra.code "map_loading": the server loads the map in the background. The next frame waits for the
//   Retry-After header, kept between retryMin and retryMax; retryDefault with no header or a bad one. While this
//   goes on, [loading] is true: the app shows [loadingStatus] and does not call it an error. One load is the time
//   from the first such answer to the first answer that is not map_loading. After loadingLimitSeconds of one load,
//   [loading] is false and the answer counts as an error (the frames still wait for Retry-After).
// - A network error, 502, 503 or 504: wait backoffStart, then 2, 4, 8 ... times that, up to backoffMax, plus a
//   random 0 to 20 %. An answer from the server that is not one of these resets the wait.
// - 429: wait Retry-After (up to backoffMax).
class ServerWait {
  ServerWait({double Function()? random}) : _random = random ?? math.Random().nextDouble;

  static const mapLoadingCode = 'map_loading';
  static const retryMin = 1.0, retryMax = 30.0, retryDefault = 5.0;
  static const loadingLimitSeconds = 120.0;
  static const backoffStart = 1.0, backoffMax = 60.0, backoffJitter = 0.2;
  static const loadingStatus = 'Loading the map…';
  static const loadingSpoken = 'Loading the map.';

  final double Function() _random; // 0 to 1
  double _notBefore = -1e9;
  double? _loadingSince;
  int _failures = 0;
  double lastWait = 0; // seconds; the wait that the latest error answer set
  int loads = 0; // map loads seen

  // Whether a frame may be sent at [now].
  bool ready(double now) => now >= _notBefore;

  // The server loads the map, and the load is younger than the limit.
  bool loading(double now) {
    final since = _loadingSince;
    return since != null && now - since < loadingLimitSeconds;
  }

  // The server answered a frame without an error.
  void succeeded() {
    _notBefore = -1e9;
    _loadingSince = null;
    _failures = 0;
    lastWait = 0;
  }

  // A frame failed at [now] with [error] (an ApiException, or a network error).
  ServerAnswer failed(Object error, double now) {
    final e = error is ApiException ? error : null;
    if (e != null && e.status == 503 && e.code == mapLoadingCode) {
      if (_loadingSince == null) loads++;
      _loadingSince ??= now;
      _failures = 0;
      _wait(now, retryAfterSeconds(e.retryAfter));
      return loading(now) ? ServerAnswer.mapLoading : ServerAnswer.loadingTooLong;
    }
    _loadingSince = null;
    if (e == null || e.status == 502 || e.status == 503 || e.status == 504) {
      final base = math.min(backoffMax, backoffStart * math.pow(2, math.min(_failures, 16)));
      _failures++;
      _wait(now, base * (1 + backoffJitter * _random()));
      return ServerAnswer.unavailable;
    }
    _failures = 0;
    if (e.status == 429) {
      _wait(now, retryAfterSeconds(e.retryAfter, max: backoffMax));
      return ServerAnswer.rateLimited;
    }
    _wait(now, 0);
    return ServerAnswer.other;
  }

  void reset() {
    succeeded();
    loads = 0;
  }

  void _wait(double now, double seconds) {
    lastWait = seconds;
    _notBefore = now + seconds;
  }

  // The seconds of a Retry-After header, between retryMin and [max]; retryDefault with no header, or one that is not
  // a number of seconds.
  static double retryAfterSeconds(String? header, {double max = retryMax}) {
    final v = header == null ? null : double.tryParse(header.trim());
    if (v == null || !v.isFinite || v < 0) return retryDefault;
    return v.clamp(retryMin, max).toDouble();
  }
}
