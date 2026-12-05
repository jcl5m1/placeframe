import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'import_queue.dart';

// Settings > Uploads: the recordings that go to Placeframe, with the state of each one and Pause, Resume, Try now,
// Retry, Cancel and Remove. The upload itself runs in the background (import_queue.dart). For blind and low-vision
// users: each row is one sentence for TalkBack, each button has a label with the recording's name and is at least
// 88 dp high, and the app's voice says the result of each action.

// What the screen needs from the app; tests give fakes.
class UploadsEnv {
  UploadsEnv({
    required this.queue,
    required this.say,
    required this.server,
    required this.user,
    this.mapId,
    this.debug = false,
    this.askNotifications,
  });

  final ImportQueue queue;
  final void Function(String text, String key) say; // the app's speech queue
  final String Function() server; // the map updater URL
  final String Function() user;
  final String? Function()? mapId; // the map that localization uses now
  final bool debug; // shows "Add a local file to the queue"
  final Future<void> Function()? askNotifications; // Android's notification permission, before the first upload
}

const _tall = Size(88, 88);

class UploadsScreen extends StatefulWidget {
  const UploadsScreen({super.key, required this.env});
  final UploadsEnv env;

  @override
  State<UploadsScreen> createState() => _UploadsScreenState();
}

class _UploadsScreenState extends State<UploadsScreen> {
  StreamSubscription<QueueChange>? _sub;
  Timer? _poll;
  String? _unsupported;
  String? _error;
  bool _adding = false;

  ImportQueue get _q => widget.env.queue;

  @override
  void initState() {
    super.initState();
    _sub = _q.changes.listen((_) {
      if (mounted) setState(() {});
    });
    _load();
    // The server's job states, every 30 s while the screen is open.
    _poll = Timer.periodic(const Duration(seconds: 30), (_) => _q.refresh().catchError((Object _) {}));
  }

  Future<void> _load() async {
    try {
      final u = await _q.unsupported();
      await _q.reload();
      if (mounted) setState(() => _unsupported = u);
      unawaited(_q.refresh().catchError((Object _) {}));
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    _poll?.cancel();
    super.dispose();
  }

  // One action of a button: the result is said, an error is said and shown.
  Future<void> _do(Future<void> Function() action, String done) async {
    try {
      await action();
      widget.env.say(done, 'import:confirm');
      if (mounted) setState(() => _error = null);
    } catch (e) {
      widget.env.say('$e', 'import');
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _addLocalFile() async {
    final env = widget.env;
    final map = env.mapId?.call();
    // The place first, then the file: a cancel leaves no copy on the phone.
    final choice = await showDialog<String>(
        context: context,
        builder: (c) => SimpleDialog(title: const Text('Where does the recording go?'), children: [
              Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: FilledButton(
                      style: FilledButton.styleFrom(minimumSize: _tall),
                      onPressed: () => Navigator.pop(c, 'new'),
                      child: const Text('Create a new map'))),
              if (map != null)
                Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    child: FilledButton.tonal(
                        style: FilledButton.styleFrom(minimumSize: _tall),
                        onPressed: () => Navigator.pop(c, 'map'),
                        child: const Text('Add to the map in use'))),
              Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: TextButton(
                      style: TextButton.styleFrom(minimumSize: _tall),
                      onPressed: () => Navigator.pop(c),
                      child: const Text('Cancel'))),
            ]));
    if (choice == null || !mounted) return;
    setState(() => _adding = true);
    try {
      await env.askNotifications?.call();
      final f = await _q.pickLocalFile();
      if (f == null) return;
      await _q.enqueue([f], server: env.server(), user: env.user(), mapId: choice == 'map' ? map : null);
      env.say(
          'Added to the upload list: ${f.name}, ${spokenSize(f.size)}. '
          '${_q.allowMetered ? 'The upload starts when the phone has a connection.' : 'The upload starts when the phone is on Wi-Fi.'}',
          'import');
      if (mounted) setState(() => _error = null);
    } catch (e) {
      env.say('$e', 'import');
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = _q.rows.reversed.toList(); // newest first
    final network = _q.allowMetered ? 'Uploads use Wi-Fi and mobile data.' : 'Uploads use Wi-Fi only.';
    final summary = rows.isEmpty
        ? 'No recordings in the list. $network'
        : '${rows.length} ${rows.length == 1 ? 'recording' : 'recordings'}. $network';
    return Scaffold(
        appBar: AppBar(title: const Text('Uploads')),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          if (_unsupported != null)
            Text('Recording upload is not available on this phone: $_unsupported.',
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          Text(summary),
          if (_error != null)
            Semantics(
                liveRegion: true,
                child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)))),
          const SizedBox(height: 8),
          for (final r in rows) _row(r),
          if (widget.env.debug && _unsupported == null) ...[
            const SizedBox(height: 16),
            OutlinedButton.icon(
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(88)),
                icon: _adding
                    ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.note_add_outlined),
                label: Text(_adding ? 'Copying the file into the app…' : 'Add a local file to the queue'),
                onPressed: _adding ? null : _addLocalFile),
            Text('Debug builds only. Picks an .insv recording on this phone and uploads it as the camera import will.',
                style: Theme.of(context).textTheme.bodySmall),
          ],
        ]));
  }

  Widget _row(QueueRow r) {
    final metered = _q.allowMetered;
    Widget button(String label, VoidCallback onPressed, {bool filled = false}) => Padding(
        padding: const EdgeInsets.only(right: 8, top: 8),
        child: Semantics(
            // TalkBack says the recording with the action: "Pause VID_1.insv".
            label: '$label ${r.name}',
            button: true,
            excludeSemantics: true,
            onTap: onPressed,
            child: filled
                ? FilledButton(style: FilledButton.styleFrom(minimumSize: _tall), onPressed: onPressed, child: Text(label))
                : OutlinedButton(style: OutlinedButton.styleFrom(minimumSize: _tall), onPressed: onPressed, child: Text(label))));
    final showBar = const {RowState.uploading, RowState.uploadWaiting, RowState.paused, RowState.copied}.contains(r.state);
    return Card(
        key: ValueKey('upload-${r.id}'),
        child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Semantics(
                  container: true,
                  label: rowLabel(r, allowMetered: metered),
                  child: ExcludeSemantics(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(r.name, style: Theme.of(context).textTheme.titleMedium),
                    Text('${shownSize(r.size)} · ${rowStatus(r, allowMetered: metered)}'),
                    if (showBar)
                      Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: LinearProgressIndicator(value: r.size <= 0 ? 0 : r.uploadedBytes / r.size)),
                  ]))),
              Wrap(children: [
                if (r.canPause && !r.waitsForSignIn) button('Pause', () => _do(() => _q.pause(r.id), 'Paused: ${r.name}.')),
                if (r.state == RowState.paused)
                  button('Resume', () => _do(() => _q.resume(r.id), 'Resumed: ${r.name}.'), filled: true),
                if (r.state == RowState.uploadWaiting && !r.waitsForSignIn)
                  button('Try now', () => _do(() => _q.retry(r.id), 'Trying again: ${r.name}.')),
                if (r.state == RowState.failed)
                  button('Retry', () => _do(() => _q.retry(r.id), 'Trying again: ${r.name}.'), filled: true),
                if (r.canPause || r.state == RowState.paused)
                  button('Cancel', () => _do(() => _q.cancel(r.id), 'Cancelled: ${r.name}. The copy on the phone is deleted.')),
                if (r.isFinal) button('Remove', () => _do(() => _q.remove(r.id), 'Removed: ${r.name}.')),
              ]),
            ])));
  }
}
