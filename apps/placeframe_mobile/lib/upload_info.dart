import 'dart:async';

import 'package:flutter/semantics.dart';
import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'import_queue.dart';
import 'map_picker.dart';

// Import status, the information after the start of an upload (#545, as the web upload page of #541): the import
// asks nothing before the upload. Each row shows the map that the server chose, with Change… until the server's job
// starts; recordings without GPS get one window that asks for a description of the place (30 s, then it closes by
// itself unless the user starts to type); another user's map near a recording is offered as information, and the
// recording goes there only after the user agreed. The upload never waits for any of this.
//
// For blind and low-vision users: each control has a TalkBack label and is at least 88 dp high; the window for
// recordings without GPS is said by the app's voice when it opens, and TalkBack announces its time limit.

const _tall = Size.fromHeight(88);

// ------------------------------------------------------------------------------------------------- the texts

// "Map: <the server's sentence>", else the server's map name, else what the app sent.
String mapText(QueueRow r, {String? Function(String id)? nameOf}) {
  final match = r.matchText;
  if (match != null && match.isNotEmpty) return 'Map: $match';
  if (r.serverMapName != null) return 'Map: “${r.serverMapName}”.';
  if (r.byGps) return 'Map: the server picks it by GPS after the upload.';
  final id = r.mapId;
  if (id == null) return r.newName.isEmpty ? 'Map: a new map.' : 'Map: a new map, “${r.newName}”.';
  return 'Map: “${nameOf?.call(id) ?? 'the map that you chose'}”.';
}

// "A map of another user is near: “Library” by bob, 120 m away."
String sharedText(SharedCandidate c) {
  final name = c.name == null ? 'a map' : '“${c.name}”';
  final owner = c.owner == null ? '' : ' by ${c.owner}';
  final far = c.distanceM == null ? '' : ', ${c.distanceM} m away';
  return 'A map of another user is near: $name$owner$far.';
}

abstract final class NoGpsText {
  static const seconds = 30;

  static String title(int n) => n == 1 ? 'Where was this recording made?' : 'Where were these $n recordings made?';

  // The words of the web upload page (#541).
  static String why(int n) => '${n == 1 ? 'This recording has no GPS. ' : 'These recordings have no GPS. '}'
      'If you know the place, describe it: an address, a building, a floor, a room. '
      'A description of the place raises the chance that you get credit for ${n == 1 ? 'this upload' : 'these uploads'}. '
      'You can leave ${n == 1 ? 'it' : 'a field'} empty: the upload${n == 1 ? ' goes' : 's go'} on in each case.';

  static const limit = 'This window closes by itself after $seconds seconds if you enter nothing. '
      'The timer stops when you type, or with the button Keep this open.';
  static const tenLeft = 'This window closes in 10 seconds. Type, or choose Keep this open, to stop the timer.';
  static const stopped = 'The timer is stopped. This window stays open until you close it.';

  // The app's voice when the window opens: short, in Simplified Technical English.
  static String spoken(int n) => '${n == 1 ? 'This recording has no GPS' : '$n recordings have no GPS'}. '
      'Type where you made ${n == 1 ? 'it' : 'them'}, or choose Skip. '
      'This window closes after $seconds seconds if you enter nothing.';

  static const closed = 'The location question closed by itself. '
      'To add a location note later, choose Add a location note at the recording.';

  static String saved(int n) => n == 1 ? 'Location note saved.' : '$n location notes saved.';

  static const hint = 'for example: 12 Main Street, ground floor';
}

abstract final class SharedText {
  static String question(SharedCandidate c) => 'Add the recording to ${c.name == null ? 'that map' : '“${c.name}”'} too?';

  static String body(SharedCandidate c) {
    final who = c.owner ?? 'the owner of that map';
    return 'The recording is uploaded again and goes into the map of $who. $who gets its pictures. '
        'Do this only if the place is not private.';
  }

  static String done(SharedCandidate c, {required bool waitsForCamera}) =>
      'The recording goes to ${c.name == null ? 'that map' : '“${c.name}”'} too. '
      '${waitsForCamera ? 'Connect the camera: the app copies it again, then uploads it.' : 'It is uploaded again.'}';
}

// ------------------------------------------------------------------------------------- recordings without GPS

// The screen reader's announcement (TalkBack): tests give a fake.
typedef Announce = void Function(String text);

void announceToReader(String text) {
  final view = WidgetsBinding.instance.platformDispatcher.implicitView;
  if (view != null) SemanticsService.sendAnnouncement(view, text, TextDirection.ltr);
}

class NoGpsResult {
  const NoGpsResult({this.notes, this.timedOut = false});
  final Map<int, String>? notes; // null: Skip, Back or the time limit
  final bool timedOut;
}

bool _noGpsOpen = false;

// Opens the window by itself for the rows whose recording has no GPS and that were not asked yet in this run of the
// app (Import status, the Import screen). Returns a message for the screen, or null.
Future<String?> askNoGps(BuildContext context, ImportQueue q,
    {required void Function(String text, String key) say, Announce announce = announceToReader, int seconds = NoGpsText.seconds}) async {
  if (_noGpsOpen) return null;
  final rows = [
    for (final r in q.rows)
      if (r.noGps && (r.locationNote ?? '').isEmpty && !q.noGpsAsked.contains(r.id) &&
          !const {RowState.cancelled, RowState.failed}.contains(r.state))
        r
  ];
  if (rows.isEmpty) return null;
  q.noGpsAsked.addAll(rows.map((r) => r.id));
  say(NoGpsText.spoken(rows.length), 'import');
  final res = await openNoGps(context, rows, auto: true, announce: announce, seconds: seconds);
  if (res.timedOut) {
    say(NoGpsText.closed, 'import');
    return NoGpsText.closed;
  }
  if (!context.mounted) return null;
  return saveNotes(q, res.notes, say);
}

Future<NoGpsResult> openNoGps(BuildContext context, List<QueueRow> rows,
    {required bool auto, Announce announce = announceToReader, int seconds = NoGpsText.seconds}) async {
  _noGpsOpen = true;
  try {
    return await Navigator.of(context).push<NoGpsResult>(MaterialPageRoute(
            fullscreenDialog: true,
            builder: (_) => NoGpsSheet(rows: rows, auto: auto, announce: announce, seconds: seconds))) ??
        const NoGpsResult();
  } finally {
    _noGpsOpen = false;
  }
}

// Sends each changed note (POST /uploads/{id}/info). Returns the text for the screen.
Future<String?> saveNotes(ImportQueue q, Map<int, String>? notes, void Function(String text, String key) say) async {
  if (notes == null || notes.isEmpty) return null;
  final problems = <String>[];
  for (final e in notes.entries) {
    try {
      await q.setInfo(e.key, {'location_note': e.value});
    } catch (err) {
      problems.add('$err');
    }
  }
  final text = problems.isEmpty
      ? NoGpsText.saved(notes.length)
      : 'The location note is kept on the phone. The server did not take it now: ${problems.first}';
  say(text, problems.isEmpty ? 'import:confirm' : 'import');
  return text;
}

// One window for all recordings without GPS: a text field for each one. With [auto] it closes by itself after
// [seconds] when the user enters nothing; the timer stops for good at the first sign of input.
class NoGpsSheet extends StatefulWidget {
  const NoGpsSheet(
      {super.key, required this.rows, required this.auto, this.announce = announceToReader, this.seconds = NoGpsText.seconds});

  final List<QueueRow> rows;
  final bool auto;
  final Announce announce;
  final int seconds;

  @override
  State<NoGpsSheet> createState() => _NoGpsSheetState();
}

class _NoGpsSheetState extends State<NoGpsSheet> {
  late final _fields = [for (final r in widget.rows) TextEditingController(text: r.locationNote ?? '')];
  late final _focus = [for (final _ in widget.rows) FocusNode()];
  late int _left = widget.seconds;
  late bool _stopped = !widget.auto;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    // The focus stops the timer, before the first character: TalkBack's double tap focuses the field with no onTap,
    // and a rebuild while the keyboard handles the first key can type that character two times.
    for (final f in _focus) {
      f.addListener(() {
        if (f.hasFocus) _stop();
      });
    }
    if (widget.auto) {
      _tick = Timer.periodic(const Duration(seconds: 1), (_) => _second());
      WidgetsBinding.instance.addPostFrameCallback((_) => widget.announce(NoGpsText.limit));
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    for (final c in _fields) {
      c.dispose();
    }
    for (final f in _focus) {
      f.dispose();
    }
    super.dispose();
  }

  void _second() {
    if (_stopped || !mounted) return;
    setState(() => _left--);
    if (_left == 10) widget.announce(NoGpsText.tenLeft);
    if (_left <= 0) {
      _tick?.cancel();
      Navigator.of(context).pop(const NoGpsResult(timedOut: true));
    }
  }

  void _stop() {
    if (_stopped) return;
    _tick?.cancel();
    setState(() => _stopped = true);
    widget.announce(NoGpsText.stopped);
  }

  void _save() {
    final notes = <int, String>{
      for (final (i, r) in widget.rows.indexed)
        if (_fields[i].text.trim() != (r.locationNote ?? '')) r.id: _fields[i].text.trim()
    };
    Navigator.of(context).pop(NoGpsResult(notes: notes));
  }

  void _copyFirst() {
    final text = _fields.first.text;
    for (final c in _fields.skip(1)) {
      if (c.text.trim().isEmpty) c.text = text;
    }
    _stop();
  }

  @override
  Widget build(BuildContext context) {
    final n = widget.rows.length;
    final theme = Theme.of(context);
    return Scaffold(
        appBar: AppBar(title: Text(NoGpsText.title(n))),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          Text(NoGpsText.why(n)),
          if (widget.auto) ...[
            const SizedBox(height: 8),
            Text(_stopped ? NoGpsText.stopped : NoGpsText.limit, style: theme.textTheme.bodySmall),
            // The seconds are not read one by one: TalkBack gets the limit, 10 seconds left and the stop.
            if (!_stopped) ExcludeSemantics(child: Text('Closes in $_left s', style: theme.textTheme.titleMedium)),
          ],
          const SizedBox(height: 12),
          // The key keeps the field (its focus and the keyboard's connection) when the first character stops the timer
          // and the countdown line above goes away: without it the list makes a new field and the rest of the typed
          // text is lost.
          for (final (i, r) in widget.rows.indexed)
            Padding(
                key: ValueKey('note-row-${r.id}'),
                padding: const EdgeInsets.only(bottom: 12),
                child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 88),
                    child: TextField(
                        key: ValueKey('note-${r.id}'),
                        controller: _fields[i],
                        focusNode: _focus[i],
                        maxLength: 500,
                        onTap: _stop,
                        onChanged: (_) => _stop(),
                        onSubmitted: (_) => _save(),
                        decoration: InputDecoration(
                            labelText: 'Place of the recording ${r.name}',
                            hintText: NoGpsText.hint,
                            border: const OutlineInputBorder())))),
          if (n >= 2)
            OutlinedButton(
                style: OutlinedButton.styleFrom(minimumSize: _tall),
                onPressed: _copyFirst,
                child: const Text('Use the first text for all')),
          if (widget.auto && !_stopped) ...[
            const SizedBox(height: 8),
            OutlinedButton(style: OutlinedButton.styleFrom(minimumSize: _tall), onPressed: _stop, child: const Text('Keep this open')),
          ],
          const SizedBox(height: 8),
          FilledButton(style: FilledButton.styleFrom(minimumSize: _tall), onPressed: _save, child: const Text('Save')),
          const SizedBox(height: 8),
          TextButton(
              style: TextButton.styleFrom(minimumSize: _tall),
              onPressed: () => Navigator.of(context).pop(const NoGpsResult()),
              child: const Text('Skip')),
        ]));
  }
}

// --------------------------------------------------------------------------------------------- Change… the map

enum MapKind { gps, existing, newMap }

// Change… of a row's map, name, folder and "make active". Returns the fields for POST /uploads/{id}/info, or null.
class MapChangeScreen extends StatefulWidget {
  const MapChangeScreen({super.key, required this.row, required this.maps});
  final QueueRow row;
  final Future<List<MapInfo>> Function() maps;

  @override
  State<MapChangeScreen> createState() => _MapChangeScreenState();
}

class _MapChangeScreenState extends State<MapChangeScreen> {
  late MapKind _kind;
  String? _mapId;
  late final TextEditingController _newName, _folder, _updatedName;
  late bool _makeActive;
  List<MapInfo> _maps = const [];
  String? _error;

  @override
  void initState() {
    super.initState();
    final r = widget.row;
    _kind = r.byGps
        ? MapKind.gps
        : r.mapId == null
            ? MapKind.newMap
            : MapKind.existing;
    _mapId = _kind == MapKind.existing ? r.mapId : null;
    _newName = TextEditingController(text: _kind == MapKind.newMap ? r.newName : '');
    _folder = TextEditingController(text: _kind == MapKind.newMap ? r.folder : '');
    _updatedName = TextEditingController(text: _kind == MapKind.existing ? r.newName : '');
    _makeActive = _kind != MapKind.existing || r.replace;
    widget.maps().then((m) {
      if (mounted) setState(() => _maps = m);
    }).catchError((Object _) {});
  }

  @override
  void dispose() {
    _newName.dispose();
    _folder.dispose();
    _updatedName.dispose();
    super.dispose();
  }

  void _save() {
    switch (_kind) {
      case MapKind.gps:
        Navigator.of(context).pop(<String, Object?>{'map_id': gpsMapId, 'new_name': '', 'folder': '', 'replace': false});
      case MapKind.existing:
        if (_mapId == null) return setState(() => _error = 'Choose a map first.');
        Navigator.of(context)
            .pop(<String, Object?>{'map_id': _mapId, 'new_name': _updatedName.text.trim(), 'folder': '', 'replace': _makeActive});
      case MapKind.newMap:
        Navigator.of(context).pop(
            <String, Object?>{'new_map': true, 'new_name': _newName.text.trim(), 'folder': _folder.text.trim(), 'replace': false});
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
        appBar: AppBar(title: Text('Map of ${widget.row.name}')),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          Text(mapText(widget.row, nameOf: (id) => _maps.where((m) => m.id == id).firstOrNull?.name)),
          const SizedBox(height: 8),
          _choice('Pick the map by GPS', 'The server picks your map that is nearest to the recording', MapKind.gps),
          _choice('Choose a map', 'Adds the recording to a map that you choose', MapKind.existing),
          _choice('Create a new map', 'Makes a new map from the recording', MapKind.newMap),
          if (_kind == MapKind.existing) ...[
            const SizedBox(height: 8),
            MapPicker(
                maps: _maps,
                selected: {?_mapId},
                // One target map: the latest one ticked.
                onChanged: (ids) => setState(() {
                      final added = ids.difference({?_mapId});
                      _mapId = added.isNotEmpty ? added.first : ids.firstOrNull;
                      _error = null;
                    })),
            const SizedBox(height: 8),
            _field(_updatedName, 'Name for the updated map (optional)'),
            ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 88),
                child: SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    value: _makeActive,
                    onChanged: (v) => setState(() => _makeActive = v),
                    title: const Text('Make the updated map the active one'),
                    subtitle: const Text('The old map is kept, but it is not active.'))),
          ],
          if (_kind == MapKind.newMap) ...[
            const SizedBox(height: 8),
            _field(_newName, 'Name for the new map (optional)'),
            const SizedBox(height: 8),
            _field(_folder, 'Folder for the new map (optional)'),
          ],
          if (_error != null)
            Semantics(liveRegion: true, child: Text(_error!, style: TextStyle(color: theme.colorScheme.error))),
          const SizedBox(height: 16),
          FilledButton(style: FilledButton.styleFrom(minimumSize: _tall), onPressed: _save, child: const Text('Save')),
          const SizedBox(height: 8),
          TextButton(
              style: TextButton.styleFrom(minimumSize: _tall),
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel')),
        ]));
  }

  // One choice of a group (a radio button), at least 88 dp high.
  Widget _choice(String label, String hint, MapKind kind) {
    final on = _kind == kind;
    void tap() => setState(() {
          _kind = kind;
          _error = null;
        });
    return Semantics(
        label: label,
        hint: hint,
        inMutuallyExclusiveGroup: true,
        checked: on,
        button: true,
        excludeSemantics: true,
        onTap: tap,
        child: InkWell(
            onTap: tap,
            child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 88),
                child: Row(children: [
                  Icon(on ? Icons.radio_button_checked : Icons.radio_button_unchecked, size: 32),
                  const SizedBox(width: 12),
                  Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                    Text(label, style: Theme.of(context).textTheme.bodyLarge),
                    Text(hint, style: Theme.of(context).textTheme.bodySmall),
                  ])),
                ]))));
  }

  Widget _field(TextEditingController c, String label) => ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 88),
      child: Align(
          alignment: Alignment.centerLeft,
          child: TextField(controller: c, decoration: InputDecoration(labelText: label, border: const OutlineInputBorder()))));
}

// The text after a change: what the server did not take, with its reason, else the new map.
String changeResultText(QueueRow r, InfoResult res) {
  if (res.notApplied.isNotEmpty) {
    final reason = res.notApplied['map'] ?? res.notApplied.values.first;
    return 'Not changed: $reason.';
  }
  return res.sent ? 'Map changed for ${r.name}.' : 'Map changed for ${r.name}. The upload sends it.';
}
