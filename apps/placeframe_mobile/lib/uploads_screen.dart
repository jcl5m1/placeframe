import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'import_queue.dart';
import 'upload_info.dart';

// Settings > Uploads: the recordings that go to Placeframe, with the state of each one and Pause, Resume, Try now,
// Retry, Cancel and Remove. The upload itself runs in the background (import_queue.dart). For blind and low-vision
// users: each row is one sentence for TalkBack, each button has a label with the recording's name and is at least
// 88 dp high, and the app's voice says the result of each action. The same screen is Import status: each row shows
// its map with Change…, the location note, and another user's map near it (lib/upload_info.dart, #545).

// What the screen needs from the app; tests give fakes.
class UploadsEnv {
  UploadsEnv({
    required this.queue,
    required this.say,
    required this.server,
    required this.user,
    this.maps,
    this.debug = false,
    this.askNotifications,
    this.announce = announceToReader,
    this.noGpsSeconds = NoGpsText.seconds,
  });

  final ImportQueue queue;
  final void Function(String text, String key) say; // the app's speech queue
  final String Function() server; // the map updater URL
  final String Function() user;
  final Future<List<MapInfo>> Function()? maps; // the maps for Change…
  final bool debug; // shows "Add a local file to the queue"
  final Future<void> Function()? askNotifications; // Android's notification permission, before the first upload
  final Announce announce; // TalkBack
  final int noGpsSeconds; // the time limit of the window for recordings without GPS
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
  String? _message; // the result of a change of the map or of a note
  bool _adding = false;
  List<MapInfo> _maps = const [];

  ImportQueue get _q => widget.env.queue;

  @override
  void initState() {
    super.initState();
    _sub = _q.changes.listen((_) {
      if (mounted) setState(() {});
      _askNoGps();
    });
    _load();
    widget.env.maps?.call().then((m) {
      if (mounted) setState(() => _maps = m);
    }).catchError((Object _) {});
    // The server's job states, every 30 s while the screen is open.
    _poll = Timer.periodic(const Duration(seconds: 30), (_) => _q.refresh().catchError((Object _) {}));
  }

  Future<void> _load() async {
    try {
      final u = await _q.unsupported();
      await _q.reload();
      if (mounted) setState(() => _unsupported = u);
      unawaited(_q.refresh().catchError((Object _) {}));
      _askNoGps();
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

  // Debug builds: a file of the phone, with no question: the server picks the map by GPS, Change… is in the row.
  Future<void> _addLocalFile() async {
    final env = widget.env;
    setState(() => _adding = true);
    try {
      await env.askNotifications?.call();
      final f = await _q.pickLocalFile();
      if (f == null) return;
      await _q.enqueue([f], server: env.server(), user: env.user());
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

  // The window for recordings without GPS opens by itself, one time for each row.
  Future<void> _askNoGps() async {
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return;
    final text = await askNoGps(context, _q, say: widget.env.say, announce: widget.env.announce, seconds: widget.env.noGpsSeconds);
    if (text != null && mounted) setState(() => _message = text);
  }

  String? _nameOf(String id) => _maps.where((m) => m.id == id).firstOrNull?.name;

  Future<void> _changeMap(QueueRow r) async {
    final fields = await Navigator.of(context).push<Map<String, Object?>>(
        MaterialPageRoute(builder: (_) => MapChangeScreen(row: r, maps: widget.env.maps ?? () async => _maps)));
    if (fields == null || !mounted) return;
    try {
      final res = await _q.setInfo(r.id, fields);
      final text = changeResultText(r, res);
      widget.env.say(text, res.notApplied.isEmpty ? 'import:confirm' : 'import');
      if (mounted) setState(() => _message = text);
    } catch (e) {
      widget.env.say('$e', 'import');
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _note(QueueRow r) async {
    final res = await openNoGps(context, [r], auto: false, announce: widget.env.announce);
    final text = await saveNotes(_q, res.notes, widget.env.say);
    if (text != null && mounted) setState(() => _message = text);
  }

  Future<void> _addToShared(QueueRow r, SharedCandidate c) async {
    final ok = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(title: Text(SharedText.question(c)), content: Text(SharedText.body(c)), actions: [
              TextButton(style: TextButton.styleFrom(minimumSize: _tall), onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
              FilledButton(style: FilledButton.styleFrom(minimumSize: _tall), onPressed: () => Navigator.pop(d, true), child: const Text('Add')),
            ]));
    if (ok != true || !mounted) return;
    try {
      final camera = await _q.addToShared(r.id, c.mapId);
      final text = SharedText.done(c, waitsForCamera: camera);
      widget.env.say(text, 'import');
      if (mounted) setState(() => _message = text);
    } catch (e) {
      widget.env.say('$e', 'import');
      if (mounted) setState(() => _error = '$e');
    }
  }

  // Another user's map is offered until the recording goes there.
  bool _offered(QueueRow r, SharedCandidate c) =>
      !r.allowShared && !_q.rows.any((o) => o.name == r.name && o.size == r.size && o.mapId == c.mapId && o.allowShared);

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
          if (_message != null)
            Semantics(liveRegion: true, child: Padding(padding: const EdgeInsets.only(top: 8), child: Text(_message!))),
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
            Text('Debug builds only. Picks an .insv recording on this phone and uploads it as the camera import does: '
                'the server picks the map by GPS.',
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
    final map = r.state == RowState.cancelled ? null : mapText(r, nameOf: _nameOf);
    final note = r.locationNote ?? '';
    final shared = r.shared;
    final offer = shared != null && _offered(r, shared);
    return Card(
        key: ValueKey('upload-${r.id}'),
        child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Semantics(
                  container: true,
                  label: [
                    rowLabel(r, allowMetered: metered, mapText: map),
                    if (note.isNotEmpty) 'Location note: $note.',
                    if (offer) sharedText(shared),
                  ].join(' '),
                  child: ExcludeSemantics(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(r.name, style: Theme.of(context).textTheme.titleMedium),
                    Text('${shownSize(r.size)} · ${rowStatus(r, allowMetered: metered)}'),
                    if (map != null) Text(map, style: Theme.of(context).textTheme.bodySmall),
                    if (note.isNotEmpty) Text('Location note: “$note”', style: Theme.of(context).textTheme.bodySmall),
                    if (offer) Text(sharedText(shared), style: Theme.of(context).textTheme.bodySmall),
                    if (showBar)
                      Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: LinearProgressIndicator(value: r.size <= 0 ? 0 : r.uploadedBytes / r.size)),
                  ]))),
              Wrap(children: [
                if (r.canChangeMap)
                  Padding(
                      padding: const EdgeInsets.only(right: 8, top: 8),
                      child: Semantics(
                          label: 'Change the map of ${r.name}',
                          button: true,
                          excludeSemantics: true,
                          onTap: () => _changeMap(r),
                          child: OutlinedButton(
                              style: OutlinedButton.styleFrom(minimumSize: _tall),
                              onPressed: () => _changeMap(r),
                              child: const Text('Change…')))),
                if ((r.noGps || note.isNotEmpty) && r.state != RowState.cancelled)
                  Padding(
                      padding: const EdgeInsets.only(right: 8, top: 8),
                      child: Semantics(
                          label: '${note.isEmpty ? 'Add a location note to' : 'Change the location note of'} ${r.name}',
                          button: true,
                          excludeSemantics: true,
                          onTap: () => _note(r),
                          child: OutlinedButton(
                              style: OutlinedButton.styleFrom(minimumSize: _tall),
                              onPressed: () => _note(r),
                              child: Text(note.isEmpty ? 'Add a location note…' : 'Change the location note…')))),
                if (offer)
                  Padding(
                      padding: const EdgeInsets.only(right: 8, top: 8),
                      child: Semantics(
                          label: 'Add ${r.name} to the map ${shared.name ?? ''} of ${shared.owner ?? 'another user'} too',
                          button: true,
                          excludeSemantics: true,
                          onTap: () => _addToShared(r, shared),
                          child: OutlinedButton(
                              style: OutlinedButton.styleFrom(minimumSize: _tall),
                              onPressed: () => _addToShared(r, shared),
                              child: const Text('Add to that map too…')))),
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
