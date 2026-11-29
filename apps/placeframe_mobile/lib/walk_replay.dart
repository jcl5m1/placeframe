import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import 'sim.dart';

import 'top_down.dart';

// Replay of the walk on the top-down view (task #79; the web viewer does the same, placeframe-insta360 viewer):
// Play moves a marker along the recorded walk in time order at 1x, 4x or 16x real time; the slider is the scrubber.
// Gaps in the walk longer than playSkipSeconds are skipped. While the walk plays, or is paused part way (a selected
// point), the view follows the marker and shows the map only within ±1 m of the walk height there. Stop returns to
// the live view around the phone.

// The camera height at each walk point, smoothed along the walk: the median of the heights within [window] seconds
// before and after the point, in the same stretch of the walk (stretches end at [breaks] and at time gaps over
// [gap] seconds). The median keeps the climb of a stair and drops single pose jumps.
List<double> smoothHeights(List<double> heights, List<double> times,
    {Set<int> breaks = const {}, double window = 1.5, double gap = 1.0}) {
  final n = heights.length;
  final part = List<int>.filled(n, 0);
  for (var i = 1; i < n; i++) {
    part[i] = part[i - 1] + (breaks.contains(i) || times[i] - times[i - 1] > gap ? 1 : 0);
  }
  return [
    for (var i = 0; i < n; i++)
      () {
        final hs = <double>[];
        for (var k = i; k >= 0 && part[k] == part[i] && times[i] - times[k] <= window; k--) {
          hs.add(heights[k]);
        }
        for (var k = i + 1; k < n && part[k] == part[i] && times[k] - times[i] <= window; k++) {
          hs.add(heights[k]);
        }
        hs.sort();
        return hs[hs.length >> 1];
      }(),
  ];
}

// The place on a walk at time [t]: between two points with no gap, linear between them; in a gap, the last point
// before it (gap: true). i: the index of the point at or before t. Null before the first point.
({double x, double y, double z, int i, bool gap})? walkAt(List<List<double>> pts, List<double> times, double t,
    {Set<int> breaks = const {}, double gapSeconds = 1.0}) {
  if (pts.isEmpty || t < times.first) return null;
  final lo = indexAt(times, t);
  final a = pts[lo];
  if (lo + 1 >= pts.length || _gapAfter(times, lo, breaks, gapSeconds)) {
    return (x: a[0], y: a[1], z: a[2], i: lo, gap: lo + 1 < pts.length);
  }
  final b = pts[lo + 1], k = ((t - times[lo]) / (times[lo + 1] - times[lo])).clamp(0.0, 1.0);
  return (x: a[0] + (b[0] - a[0]) * k, y: a[1] + (b[1] - a[1]) * k, z: a[2] + (b[2] - a[2]) * k, i: lo, gap: false);
}

// The play head after [dt] seconds at [speed] times real time; a gap longer than [skip] seconds is jumped over.
// Null at the end of the walk.
double? advancePlayHead(List<double> times, double t, double dt, double speed, {Set<int> breaks = const {},
    double gapSeconds = 1.0, double skip = 2.0}) {
  if (times.isEmpty) return null;
  var next = t + dt * speed;
  if (next >= times.last) return null;
  final i = indexAt(times, next);
  if (_gapAfter(times, i, breaks, gapSeconds) && times[i + 1] - times[i] > skip) next = times[i + 1];
  return next;
}

// The index of the last time at or before [t] (0 before the first).
int indexAt(List<double> times, double t) {
  var lo = 0, hi = times.length - 1;
  while (lo < hi) {
    final m = (lo + hi + 1) >> 1;
    if (times[m] <= t) {
      lo = m;
    } else {
      hi = m - 1;
    }
  }
  return lo;
}

bool _gapAfter(List<double> times, int i, Set<int> breaks, double gapSeconds) =>
    i + 1 < times.length && (breaks.contains(i + 1) || times[i + 1] - times[i] > gapSeconds);

class WalkPlayer extends StatefulWidget {
  const WalkPlayer({super.key, required this.model, required this.onChanged});
  final TopDownModel model;
  final VoidCallback onChanged; // the play head moved: the caller re-cuts the map slice and repaints

  @override
  State<WalkPlayer> createState() => _WalkPlayerState();
}

class _WalkPlayerState extends State<WalkPlayer> with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_tick);
  Duration _prev = Duration.zero;
  double _speed = 4;
  static const speeds = [1.0, 4.0, 16.0];

  TopDownModel get m => widget.model;
  bool get _playing => _ticker.isActive;

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  void _play() {
    if (_playing) {
      _ticker.stop();
      Sim.event({'ev': 'walk_pause'});
      return setState(() {});
    }
    final times = m.pathTimes;
    if (times.length < 2) return;
    final t = m.playTime;
    if (t == null || t >= times.last) m.playTime = times.first;
    _prev = Duration.zero;
    _ticker.start();
    Sim.event({'ev': 'walk_play'});
    widget.onChanged();
    setState(() {});
  }

  void _stop() {
    _ticker.stop();
    Sim.event({'ev': 'walk_stop'});
    m.playTime = null;
    widget.onChanged();
    setState(() {});
  }

  void _tick(Duration elapsed) {
    final dt = _prev == Duration.zero ? 0.0 : ((elapsed - _prev).inMicroseconds / 1e6).clamp(0.0, 0.25);
    _prev = elapsed;
    final t = m.playTime;
    if (t == null) return _stop();
    final next = advancePlayHead(m.pathTimes, t, dt, _speed, breaks: m.pathBreaks);
    if (next == null) return _stop();
    m.playTime = next;
    widget.onChanged();
    setState(() {});
  }

  void _seek(double t) {
    m.playTime = t;
    widget.onChanged();
    setState(() {});
  }

  static String _clock(double s) => '${s ~/ 60}:${(s % 60).floor().toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final times = m.pathTimes;
    if (times.length < 2) return const SizedBox.shrink();
    final t0 = times.first, t1 = times.last, t = (m.playTime ?? t1).clamp(t0, t1);
    final active = m.playTime != null;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Semantics(
          button: true,
          label: _playing ? 'Pause the walk' : 'Play the walk',
          excludeSemantics: true,
          onTap: _play,
          child: SizedBox(
            height: 48,
            child: FilledButton.icon(
              onPressed: _play,
              icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
              label: Text(_playing ? 'Pause' : 'Play'),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Semantics(
          button: true,
          label: 'Stop the replay, back to the live view',
          excludeSemantics: true,
          onTap: active ? _stop : null,
          child: SizedBox(
            height: 48,
            child: OutlinedButton(onPressed: active ? _stop : null, child: const Icon(Icons.stop)),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: SegmentedButton<double>(
            showSelectedIcon: false,
            segments: [
              for (final s in speeds)
                ButtonSegment(value: s, label: Text('${s.round()}×', semanticsLabel: '${s.round()} times speed')),
            ],
            selected: {_speed},
            onSelectionChanged: (v) => setState(() => _speed = v.first),
          ),
        ),
      ]),
      Row(children: [
        Expanded(
          child: Slider(
            min: t0,
            max: t1,
            value: t,
            semanticFormatterCallback: (v) => 'Walk time ${_clock(v - t0)} of ${_clock(t1 - t0)}',
            onChanged: _seek,
          ),
        ),
        Text(active ? '${_clock(t - t0)} / ${_clock(t1 - t0)}' : 'live'),
      ]),
    ]);
  }
}
