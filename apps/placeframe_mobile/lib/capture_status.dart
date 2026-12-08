import 'dart:async';

import 'package:material_ui/material_ui.dart';

// The status of a capture on the device, in two bars like the web upload page (mapper/static/upload.html): the
// upload (bytes of the tar sent) and the processing on the server (a reconstruction for a new map, or a map-updater
// merge job). The capture screen gets the server status every second while it is shown (StatusPoller).

// One upload in progress: bytes sent and the size of the tar. [startedAt] gives the speed and the time left.
class UploadProgress {
  UploadProgress(this.total, {DateTime? startedAt}) : startedAt = startedAt ?? DateTime.now();
  int sent = 0;
  int total;
  final DateTime startedAt;
}

// One bar: [value] 0..1, or null for a bar that moves without a known fraction. [failed]: the bar shows an error.
class BarState {
  const BarState(this.value, this.label, {this.failed = false, this.done = false});
  final double? value;
  final String label;
  final bool failed;
  final bool done;
}

class CaptureProgressState {
  const CaptureProgressState(this.upload, this.processing);
  final BarState upload;
  final BarState processing;
}

// Reconstruction states at their end: the screen stops asking for their status.
const _recEnd = {'succeeded', 'failed', 'cancelled'};
const _jobEnd = {'succeeded', 'failed'};

// The capture needs its server status: it is uploaded and its processing has not ended.
bool needsPoll(Map<String, dynamic> c) {
  if (c['merge_job'] != null) {
    final job = c['job'] as Map<String, dynamic>?;
    return job == null ? !_legacyEnded(c) : !_jobEnd.contains(job['state']);
  }
  if (c['reconstruction_id'] == null) return false;
  final rec = c['rec'] as Map<String, dynamic>?;
  return rec == null ? !_legacyEnded(c) : !_recEnd.contains(rec['status']);
}

// A capture saved before the two bars has only its status text.
bool _legacyEnded(Map<String, dynamic> c) {
  final s = (c['status'] as String?) ?? '';
  return s.startsWith('succeeded') || s.startsWith('failed') || s.startsWith('cancelled') || s == 'map created' ||
      s.contains(': succeeded') || s.contains(': failed');
}

// The two bars of a capture. [up]: its upload in progress in this app, else null.
CaptureProgressState captureProgress(Map<String, dynamic> c, UploadProgress? up, {DateTime? now}) {
  return CaptureProgressState(_uploadBar(c, up, now ?? DateTime.now()), _processingBar(c));
}

BarState _uploadBar(Map<String, dynamic> c, UploadProgress? up, DateTime now) {
  if (c['capture_session_id'] != null) return const BarState(1, 'Uploaded', done: true);
  if (up != null) {
    if (up.total > 0 && up.sent >= up.total) return const BarState(1, 'Uploading (waiting for the server)');
    return BarState(up.total > 0 ? up.sent / up.total : 0, 'Uploading: ${uploadText(up, now)}');
  }
  final status = (c['status'] as String?) ?? '';
  if (status.startsWith('upload failed')) {
    return BarState(0, 'Upload stopped: ${status.substring('upload failed'.length).replaceFirst(RegExp(r'^:\s*'), '')}',
        failed: true);
  }
  if (status == 'uploading') return const BarState(0, 'Upload stopped: upload it again (menu)', failed: true);
  return const BarState(0, 'Not uploaded yet');
}

// "12.3 MB / 45.6 MB (27.0% · 1.2 MB/s · 28 s left)", as the web upload page.
String uploadText(UploadProgress up, DateTime now) {
  final pct = up.total > 0 ? 100 * up.sent / up.total : 0.0;
  final secs = now.difference(up.startedAt).inMilliseconds / 1000;
  final rate = secs > 1 ? up.sent / secs : 0.0;
  final left = rate > 0 ? (up.total - up.sent) / rate : 0.0;
  return '${_mb(up.sent)} / ${_mb(up.total)} (${pct.toStringAsFixed(1)}%'
      '${rate > 0 ? ' · ${_mb(rate)}/s · ${_time(left)} left' : ''})';
}

String _mb(num bytes) => '${(bytes / 1e6).toStringAsFixed(1)} MB';
String _time(double s) => s < 60 ? '${s.round()} s' : '${(s / 60).floor()} min ${(s % 60).round().toString().padLeft(2, '0')} s';

BarState _processingBar(Map<String, dynamic> c) {
  if (c['capture_session_id'] == null) return const BarState(0, 'Processing starts after the upload');
  if (c['merge_job'] != null) return _jobBar(c);
  final rec = c['rec'] as Map<String, dynamic>?;
  if (rec == null) {
    // Before the first status from the server (or a capture saved before the two bars): its status text.
    final s = (c['status'] as String?) ?? '';
    if (c['reconstruction_id'] == null) return BarState(0, s.isEmpty ? 'Waiting to start' : s);
    return BarState(_legacyEnded(c) && !s.startsWith('failed') ? 1 : 0, s.isEmpty ? 'Waiting to start' : s,
        failed: s.startsWith('failed'), done: s.startsWith('succeeded') || s == 'map created');
  }
  final status = rec['status'] as String? ?? '';
  switch (status) {
    case 'succeeded':
      return BarState(1, c['map_id'] != null ? 'Map ready' : 'Processing done: create the map (menu)', done: true);
    case 'failed':
      return BarState(_fraction(rec) ?? 0, 'Processing failed${_detail(rec['error'])}', failed: true);
    case 'cancelled':
      return BarState(_fraction(rec) ?? 0, 'Processing cancelled', failed: true);
    case 'queued':
      return BarState(0, _waiting(rec['waiting_for'], rec['queue_position']));
  }
  final f = _fraction(rec);
  final cur = rec['progress_current'], tot = rec['progress_total'];
  return BarState(f, 'Processing: ${stageName(status)}'
      '${cur != null && tot != null ? ' $cur/$tot${f != null ? ' (${(100 * f).toStringAsFixed(0)}%)' : ''}' : ''}');
}

BarState _jobBar(Map<String, dynamic> c) {
  final job = c['job'] as Map<String, dynamic>?;
  final into = c['target_map_name'] as String?;
  if (job == null) return BarState(0, (c['status'] as String?) ?? 'Waiting to start');
  final stages = (job['stages'] as List?)?.cast<String>() ?? const <String>[];
  final done = (job['done'] as List?)?.length ?? 0;
  final f = stages.isEmpty ? null : done / stages.length;
  switch (job['state']) {
    case 'succeeded':
      return BarState(1, into == null ? 'Map ready' : 'Map ready: merged into $into', done: true);
    case 'failed':
      return BarState(f ?? 0, 'Processing failed${_detail(job['error'])}', failed: true);
    case 'queued':
      return BarState(0, job['held'] is String ? 'Waiting to start: the processing is paused for now'
          : _waiting(job['waiting_for'], null));
  }
  final current = job['current'] as String?;
  final wf = job['waiting_for'] as String?;
  return BarState(f, 'Processing${current != null ? ': ${stageName(current)}' : ''}'
      '${stages.isNotEmpty ? ' (${done + (current != null ? 1 : 0)} of ${stages.length})' : ''}'
      '${wf != null && wf.isNotEmpty ? ' · $wf' : ''}');
}

String _waiting(Object? waitingFor, Object? position) {
  final wf = waitingFor is String && waitingFor.isNotEmpty ? waitingFor : null;
  if (wf != null) return 'Waiting to start: $wf';
  if (position is num) return 'Waiting to start: number $position in the queue';
  return 'Waiting to start';
}

String _detail(Object? error) => error is String && error.isNotEmpty ? ': $error' : '';

double? _fraction(Map<String, dynamic> rec) {
  final cur = rec['progress_current'], tot = rec['progress_total'];
  if (cur is! num || tot is! num || tot <= 0) return null;
  return (cur / tot).clamp(0, 1).toDouble();
}

// "extracting_features" -> "extracting features".
String stageName(String s) => s.replaceAll('_', ' ');

// The two bars with their labels.
class CaptureProgressBars extends StatelessWidget {
  const CaptureProgressBars({super.key, required this.state, this.note});
  final CaptureProgressState state;
  final String? note; // for example: the last status request failed

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _bar(context, 'upload', state.upload),
      const SizedBox(height: 8),
      _bar(context, 'processing', state.processing),
      if (note != null)
        Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(note!, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Colors.orange))),
    ]);
  }

  Widget _bar(BuildContext context, String name, BarState b) {
    final scheme = Theme.of(context).colorScheme;
    final color = b.failed ? scheme.error : b.done ? Colors.green : null;
    final title = name == 'upload' ? 'Upload' : 'Processing';
    return Semantics(
      key: Key('$name-bar'),
      label: '$title: ${b.label}',
      value: b.value == null ? null : '${(100 * b.value!).round()}%',
      excludeSemantics: true,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(b.label, key: Key('$name-label'), style: Theme.of(context).textTheme.bodySmall?.copyWith(color: color)),
        const SizedBox(height: 2),
        LinearProgressIndicator(
            key: Key('$name-indicator'), value: b.value, color: color, minHeight: 6, borderRadius: BorderRadius.circular(3)),
      ]),
    );
  }
}

// Calls [onTick] at once and then every [interval] while its subtree is shown and the app is in the foreground. It
// stops when the subtree is hidden (an IndexedStack tab that is not selected, a route over it: Visibility and
// TickerMode) or when the app goes to the background, and starts again when it is shown. A tick does not start while
// the last one still runs.
class StatusPoller extends StatefulWidget {
  const StatusPoller({super.key, required this.onTick, required this.child, this.interval = const Duration(seconds: 1)});
  final Future<void> Function() onTick;
  final Duration interval;
  final Widget child;

  @override
  State<StatusPoller> createState() => StatusPollerState();
}

class StatusPollerState extends State<StatusPoller> with WidgetsBindingObserver {
  Timer? _timer;
  bool _shown = false;
  bool _foreground = true;
  bool _ticking = false;

  @visibleForTesting
  bool get polling => _timer != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final s = WidgetsBinding.instance.lifecycleState;
    _foreground = s == null || s == AppLifecycleState.resumed;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _shown = Visibility.of(context) && TickerMode.valuesOf(context).enabled;
    _update();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _update();
  }

  void _update() {
    final want = _shown && _foreground;
    if (want && _timer == null) {
      _timer = Timer.periodic(widget.interval, (_) => _tick());
      _tick();
    } else if (!want && _timer != null) {
      _timer!.cancel();
      _timer = null;
    }
  }

  Future<void> _tick() async {
    if (_ticking) return;
    _ticking = true;
    try {
      await widget.onTick();
    } catch (e) {
      debugPrint('PF: status poll: $e');
    } finally {
      _ticking = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
