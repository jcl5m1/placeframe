import 'dart:async';

import 'package:material_ui/material_ui.dart';

// The status of a capture on the device, in two bars like the web upload page (mapper/static/upload.html): the
// upload (bytes of the tar sent) and the processing on the server (check, build or merge, publish, serve), from the
// map-updater's upload status (GET {mapper}/uploads?ids=..., #728). The capture screen asks for it every second
// while it is shown (StatusPoller). A capture is "safe to delete" on the phone only when its map is built and served
// for localization.

// One upload in progress: bytes the server has and the size of the tar. [startedAt] gives the speed and the time left.
class UploadProgress {
  UploadProgress(this.total, {DateTime? startedAt}) : startedAt = startedAt ?? DateTime.now();
  int sent = 0;
  int total;
  int? sentAtStart; // the server's offset when this upload started (a resumed upload): not counted in the speed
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

// The fields of the upload status that the capture keeps in its JSON file ('up').
const uploadStatusFields = [
  'offset', 'size', 'state', 'complete', 'error', 'job_id', 'job_state', 'stages', 'done', 'current', 'progress',
  'build_progress', 'waiting_for', 'queue_position', 'map_id', 'map_name', 'new_map', 'served', 'safe_to_delete',
];

// The map is built and served for localization (contract v2): the server's safe_to_delete, or served.ok. The server
// sets them only when the map is active, in the edge KV, and its serve-check localized frames of this capture
// against the map. Never on the upload alone, on the build alone, nor on a failed or partial build.
bool isServed(Map<String, dynamic>? up) {
  if (up == null || up['job_state'] == 'failed') return false;
  final served = up['served'];
  return up['safe_to_delete'] == true || (served is Map && served['ok'] == true);
}

// Takes the server status [u] of the capture [c] (GET /uploads?ids=): keeps its fields and sets the mark
// "safe_to_delete" when the map is served. The mark stays once set. Returns true when the capture changed.
bool applyUploadStatus(Map<String, dynamic> c, Map<String, dynamic> u, {Object? held}) {
  final before = c.toString();
  c['up'] = {for (final k in uploadStatusFields) if (u.containsKey(k)) k: u[k]};
  // The storage said "complete" for the last piece: for a few seconds the status can still show the upload as paused
  // at offset 0, until the server seals it. The upload bar keeps "Checking the file" then.
  final up = c['up'] as Map<String, dynamic>;
  final sealed = up['complete'] == true || up['state'] == 'uploaded' || up['state'] == 'verifying';
  if (c['sent_complete'] == true && !sealed && up['state'] != 'corrupt') {
    up['state'] = 'verifying';
    up['offset'] = up['size'];
  }
  c['held'] = held is String && held.isNotEmpty ? held : null;
  if (isServed(u)) {
    c['safe_to_delete'] = true;
    c['map_id'] = u['map_id'];
  }
  c['status'] = _statusText(c);
  return c.toString() != before;
}

// A short status text (the capture's 'status' field): the processing bar's label.
String _statusText(Map<String, dynamic> c) => captureProgress(c, null).processing.label;

// The capture needs its server status: it has an upload id, and its map is not served and its processing has not
// failed. Captures of the old upload path (reconstruction_id, merge_job) are not asked for: the app no longer calls
// that API.
bool needsPoll(Map<String, dynamic> c) {
  if (c['upload_id'] == null || c['safe_to_delete'] == true) return false;
  final up = c['up'] as Map<String, dynamic>?;
  if (up == null) return true;
  return up['job_state'] != 'failed' && up['state'] != 'corrupt';
}

// The two bars of a capture. [up]: its upload in progress in this app, else null.
CaptureProgressState captureProgress(Map<String, dynamic> c, UploadProgress? up, {DateTime? now}) {
  if (c['upload_id'] == null && (c['reconstruction_id'] != null || c['merge_job'] != null) && up == null) {
    return _legacy(c);
  }
  return CaptureProgressState(_uploadBar(c, up, now ?? DateTime.now()), _processingBar(c));
}

BarState _uploadBar(Map<String, dynamic> c, UploadProgress? up, DateTime now) {
  final u = c['up'] as Map<String, dynamic>?;
  if (up != null) {
    if (up.total > 0 && up.sent >= up.total) return const BarState(1, 'Uploading (waiting for the server)');
    return BarState(up.total > 0 ? up.sent / up.total : 0, 'Uploading: ${uploadText(up, now)}');
  }
  if (u != null) {
    final state = u['state'];
    if (state == 'corrupt') return const BarState(1, 'The file arrived damaged. Upload it again.', failed: true);
    if (state == 'verifying') return const BarState(1, 'Checking the file');
    if (c['sent_complete'] == true && state != 'corrupt' && u['complete'] != true && state != 'uploaded') {
      return const BarState(1, 'Checking the file');
    }
    if (u['complete'] == true || state == 'uploaded') return const BarState(1, 'Uploaded', done: true);
  }
  final status = (c['status'] as String?) ?? '';
  final offset = (u?['offset'] as num?)?.toInt() ?? 0, size = (u?['size'] as num?)?.toInt() ?? 0;
  final part = size > 0 ? offset / size : 0.0;
  if (status.startsWith('upload failed')) {
    return BarState(part,
        'Upload stopped: ${status.substring('upload failed'.length).replaceFirst(RegExp(r'^:\s*'), '')} (menu: continue)',
        failed: true);
  }
  if (c['upload_id'] != null) {
    return BarState(part, 'Upload paused${size > 0 ? ': ${_mb(offset)} / ${_mb(size)}' : ''} (menu: continue)');
  }
  return const BarState(0, 'Not uploaded yet');
}

// "12.3 MB / 45.6 MB (27.0% · 1.2 MB/s · 28 s left)", as the web upload page.
String uploadText(UploadProgress up, DateTime now) {
  final pct = up.total > 0 ? 100 * up.sent / up.total : 0.0;
  final secs = now.difference(up.startedAt).inMilliseconds / 1000;
  final rate = secs > 1 ? (up.sent - (up.sentAtStart ?? 0)) / secs : 0.0;
  final left = rate > 0 ? (up.total - up.sent) / rate : 0.0;
  return '${_mb(up.sent)} / ${_mb(up.total)} (${pct.toStringAsFixed(1)}%'
      '${rate > 0 ? ' · ${_mb(rate)}/s · ${_time(left)} left' : ''})';
}

String _mb(num bytes) => '${(bytes / 1e6).toStringAsFixed(1)} MB';
String _time(double s) => s < 60 ? '${s.round()} s' : '${(s / 60).floor()} min ${(s % 60).round().toString().padLeft(2, '0')} s';

BarState _processingBar(Map<String, dynamic> c) {
  final u = c['up'] as Map<String, dynamic>?;
  final uploaded = u != null && (u['complete'] == true || u['state'] == 'uploaded' || u['state'] == 'verifying');
  if (!uploaded) return const BarState(0, 'Processing starts after the upload');
  final stages = (u['stages'] as List?)?.cast<String>() ?? const <String>[];
  final done = (u['done'] as List?)?.cast<String>() ?? const <String>[];
  final current = u['current'] as String?;
  final job = u['job_state'] as String?;
  final name = u['map_name'] as String?;
  final wf = u['waiting_for'] is String && (u['waiting_for'] as String).isNotEmpty ? u['waiting_for'] as String : null;
  if (job == 'failed') return BarState(_fraction(stages, done, null), 'Processing failed${_detail(u['error'])}', failed: true);
  if (isServed(u)) {
    return BarState(1, 'Map ready${name != null ? ': ${u['new_map'] == false ? 'merged into ' : ''}“$name”' : ''}',
        done: true);
  }
  if (job == null || job == 'queued') {
    if (c['held'] is String) return const BarState(0, 'Waiting to start: the processing is paused for now');
    if (wf != null) return BarState(_fraction(stages, done, null), 'Waiting to start: $wf');
    final pos = u['queue_position'];
    if (pos is num) {
      return BarState(_fraction(stages, done, null),
          'Waiting to start: ${pos == 0 ? 'next in the queue' : '$pos ${pos == 1 ? 'job' : 'jobs'} ahead'}');
    }
    return BarState(_fraction(stages, done, null), 'Waiting to start');
  }
  // Running, or built and not yet served.
  final bp = u['build_progress'];
  double? inner;
  if (bp is Map && bp['current'] is num && bp['total'] is num && (bp['total'] as num) > 0) {
    inner = ((bp['current'] as num) / (bp['total'] as num)).clamp(0, 1).toDouble();
  }
  final f = _fraction(stages, done, current != null ? (inner ?? 0) : null);
  final step = current != null && stages.isNotEmpty ? ' (step ${stages.indexOf(current) + 1} of ${stages.length})' : '';
  final progress = u['progress'] is String && (u['progress'] as String).isNotEmpty ? ' · ${u['progress']}' : '';
  if (job == 'succeeded') {
    final served = u['served'];
    final reason = served is Map && served['reason'] is String && (served['reason'] as String).isNotEmpty
        ? served['reason'] as String
        : null;
    if (reason != null && current == null) {
      // A merge that failed its serve-check is published inactive: keep the capture.
      return BarState(f, 'Map built, not served: $reason', failed: true);
    }
    return BarState(f, 'Map built; waiting to be served for localization$step$progress');
  }
  return BarState(f, 'Processing: ${current != null ? stageName(current) : wf ?? 'started'}$step$progress'
      '${wf != null && current != null ? ' · $wf' : ''}');
}

// The stages done of all stages, plus the part of the running one; null when the server sends no stage list.
double? _fraction(List<String> stages, List<String> done, double? inner) {
  if (stages.isEmpty) return null;
  final n = stages.where(done.contains).length;
  return ((n + (inner ?? 0)) / stages.length).clamp(0, 1).toDouble();
}

// A capture uploaded by an older app version (/capture_sessions, /reconstructions): its last status text.
CaptureProgressState _legacy(Map<String, dynamic> c) {
  final s = (c['status'] as String?) ?? '';
  final ok = s.startsWith('succeeded') || s == 'map created' || s.contains(': succeeded');
  final failed = s.startsWith('failed') || s.contains(': failed');
  return CaptureProgressState(const BarState(1, 'Uploaded (older app version)', done: true),
      BarState(ok ? 1 : 0, s.isEmpty ? 'Status not known' : '$s (not updated: older upload)', failed: failed, done: ok));
}

String _detail(Object? error) => error is String && error.isNotEmpty ? ': $error' : '';

// "reconstruct" -> "reconstruct"; "extracting_features" -> "extracting features".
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
