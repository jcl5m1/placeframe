import 'package:material_ui/material_ui.dart';

import 'poi.dart';

// Where a new point goes: the phone's map position now, the floor plan level, and the room it is in (for the spoken
// confirmation).
class PoiPlace {
  const PoiPlace(this.mapId, this.p3, {this.level, this.room});
  final String mapId;
  final List<double> p3;
  final int? level;
  final String? room; // "the kitchen"
}

// Points of interest on the Localize screen (task #78), made for a blind user with TalkBack: three large labelled
// buttons, a live status line, and spoken feedback for every action and every error.
//   Add point: asks for a name (speech dialog), saves the point where the phone is, says "Saved: <name>. ...".
//   Points by voice: "list points", "delete <name>", "rename <name> to <new name>", or a name to add.
//   My points: the list, with Rename and Delete buttons for each point.
class PoiPanel extends StatefulWidget {
  const PoiPanel({super.key, required this.mapId, required this.where, required this.listen, required this.say,
      this.storeFor = PoiStore.forMap, this.onChanged, this.heardFeedback});

  final String? Function() mapId; // the map the phone is localized in (null: none yet)
  final PoiPlace? Function() where; // null while the position is not known well enough
  // The speech dialog: what the user said, best first; empty when nothing was heard. Throws without a recognizer.
  final Future<List<String>> Function(String prompt) listen;
  final void Function(String text) say;
  // True when the last empty listen() result was voice feedback (#127): it was answered already, so no 'no name'.
  final bool Function()? heardFeedback;
  final PoiStore Function(String mapId) storeFor;
  final VoidCallback? onChanged; // after every change (for example to refresh the destination list)

  @override
  State<PoiPanel> createState() => _PoiPanelState();
}

class _PoiPanelState extends State<PoiPanel> {
  String _message = '';
  PoiStore? _store;

  PoiStore? get _current {
    final id = widget.mapId();
    if (id == null) return null;
    if (_store?.mapId != id) {
      _store?.onConnectionChange = null;
      _store = widget.storeFor(id)..onConnectionChange = (online) => _tell(online ? PoiSpeech.online : PoiSpeech.offline);
    }
    return _store;
  }

  void _tell(String text) {
    widget.say(text);
    if (mounted) setState(() => _message = text);
  }

  // The speech dialog; null (after saying why) when nothing usable was heard.
  Future<String?> _hear(String prompt, {bool typeFallback = true}) async {
    List<String> said;
    try {
      said = await widget.listen(prompt);
    } catch (_) {
      if (!typeFallback || !mounted) {
        _tell(PoiSpeech.noSpeech);
        return null;
      }
      widget.say(PoiSpeech.noSpeech);
      return typePoiName(context, prompt);
    }
    final text = said.map((s) => s.trim()).where((s) => s.isNotEmpty).firstOrNull;
    if (text == null && !(widget.heardFeedback?.call() ?? false)) _tell(PoiSpeech.noName);
    return text;
  }

  Future<void> _add([String? spoken]) async {
    final store = _current;
    if (store == null) return _tell(PoiSpeech.noMap);
    if (widget.where() == null) return _tell(PoiSpeech.notLocalized);
    final name = spoken ?? await _hear('Name this point');
    if (name == null || name.trim().isEmpty) return;
    final place = widget.where(); // where the phone is now, after the dialog
    if (place == null || place.mapId != store.mapId) return _tell(PoiSpeech.notLocalized);
    final poi = await store.add(name, place.p3, level: place.level);
    _tell(PoiSpeech.saved(poi.name, store.pois.length, room: place.room));
    widget.onChanged?.call();
  }

  Future<void> _command() async {
    final store = _current;
    if (store == null) return _tell(PoiSpeech.noMap);
    final said = await _hear('Say: list points, add a name, delete a name, or rename a name to a new name',
        typeFallback: false);
    if (said == null) return;
    final c = PoiCommand.parse(said);
    switch (c.kind) {
      case PoiCommandKind.list:
        _tell(PoiSpeech.list(store.pois, here: widget.where()?.p3));
      case PoiCommandKind.add:
        await _add(c.name);
      case PoiCommandKind.unknown:
        _tell(PoiSpeech.notUnderstood(c.name));
      case PoiCommandKind.delete:
        final poi = store.match([c.name]);
        if (poi == null) return _tell(PoiSpeech.notFound(c.name));
        await store.remove(poi.id);
        _tell(PoiSpeech.deleted(poi.name, store.pois.length));
        widget.onChanged?.call();
      case PoiCommandKind.rename:
        final poi = store.match([c.name]);
        if (poi == null) return _tell(PoiSpeech.notFound(c.name));
        final renamed = await store.rename(poi.id, c.newName);
        _tell(PoiSpeech.renamed(poi.name, renamed?.name ?? c.newName));
        widget.onChanged?.call();
    }
  }

  void _openList() {
    final store = _current;
    if (store == null) return _tell(PoiSpeech.noMap);
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => PoiListScreen(
            store: store, listen: widget.listen, say: widget.say, here: () => widget.where()?.p3,
            onChanged: widget.onChanged, heardFeedback: widget.heardFeedback)));
  }

  @override
  Widget build(BuildContext context) {
    final store = _current;
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: store ?? const AlwaysStoppedAnimation(0),
      builder: (context, _) {
        final n = store?.pois.length ?? 0, pending = store?.pendingUploads ?? 0;
        final upload = store == null || pending == 0
            ? ''
            : !store.uploads
                ? ' · saved on this phone only (no map server set)'
                : store.sync == PoiSync.offline
                ? ' · $pending waiting to upload (offline)'
                : ' · uploading $pending';
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Semantics(
                liveRegion: true,
                child: Text(_message.isEmpty ? 'Points: $n$upload' : _message, style: theme.textTheme.titleMedium),
              ),
              if (_message.isNotEmpty) Text('Points: $n$upload', style: theme.textTheme.bodyMedium),
              const SizedBox(height: 8),
              PoiButton(icon: Icons.add_location_alt, label: 'Add point',
                  hint: 'Saves a point where you are. Then say its name', onPressed: _add, large: true),
              const SizedBox(height: 8),
              Row(children: [
                Expanded(child: PoiButton(icon: Icons.record_voice_over, label: 'Points by voice',
                    hint: 'Say list points, delete a name, or rename a name to a new name', onPressed: _command)),
                const SizedBox(width: 8),
                Expanded(child: PoiButton(icon: Icons.list, label: 'My points',
                    hint: 'Opens the list of your $n points, to rename or delete them', onPressed: _openList)),
              ]),
            ]),
          ),
        );
      },
    );
  }
}

// A large button with a TalkBack label and hint (at least 64 dp high; 88 dp for the main action).
class PoiButton extends StatelessWidget {
  const PoiButton({super.key, required this.icon, required this.label, required this.hint, required this.onPressed,
      this.large = false});
  final IconData icon;
  final String label, hint;
  final VoidCallback? onPressed;
  final bool large;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label,
        hint: hint,
        excludeSemantics: true,
        onTap: onPressed,
        child: SizedBox(
          height: large ? 88 : 64,
          child: FilledButton.icon(
            onPressed: onPressed,
            icon: Icon(icon, size: large ? 34 : 24),
            label: Text(label, style: TextStyle(fontSize: large ? 22 : 16), textAlign: TextAlign.center),
          ),
        ),
      );
}

// The points of a map: name and distance, with Rename (speech dialog) and Delete (with a confirmation) per point.
class PoiListScreen extends StatelessWidget {
  const PoiListScreen({super.key, required this.store, required this.listen, required this.say, required this.here,
      this.onChanged, this.heardFeedback});
  final PoiStore store;
  final Future<List<String>> Function(String prompt) listen;
  final void Function(String text) say;
  final List<double>? Function() here;
  final VoidCallback? onChanged;
  final bool Function()? heardFeedback;

  Future<void> _rename(BuildContext context, Poi poi) async {
    String? name;
    try {
      name = (await listen('New name for ${poi.name}')).map((s) => s.trim()).where((s) => s.isNotEmpty).firstOrNull;
      if (name == null) return (heardFeedback?.call() ?? false) ? null : say(PoiSpeech.noName);
    } catch (_) {
      say(PoiSpeech.noSpeech);
      if (!context.mounted) return;
      name = await typePoiName(context, 'New name for ${poi.name}', initial: poi.name);
      if (name == null || name.trim().isEmpty) return;
    }
    final r = await store.rename(poi.id, name);
    say(PoiSpeech.renamed(poi.name, r?.name ?? name));
    onChanged?.call();
  }

  Future<void> _delete(BuildContext context, Poi poi) async {
    say('Delete ${poi.name}? Choose Delete or Keep.');
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${poi.name}?'),
        actions: [
          SizedBox(height: 64, child: TextButton(onPressed: () => Navigator.pop(context, false),
              child: const Text('Keep', style: TextStyle(fontSize: 20)))),
          SizedBox(height: 64, child: FilledButton(onPressed: () => Navigator.pop(context, true),
              child: const Text('Delete', style: TextStyle(fontSize: 20)))),
        ],
      ),
    );
    if (ok != true) return say('Kept ${poi.name}.');
    await store.remove(poi.id);
    say(PoiSpeech.deleted(poi.name, store.pois.length));
    onChanged?.call();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('My points')),
        body: ListenableBuilder(
          listenable: store,
          builder: (context, _) {
            final h = here();
            final pois = List.of(store.pois);
            if (h != null) pois.sort((a, b) => a.distanceTo(h).compareTo(b.distanceTo(h)));
            return ListView(padding: const EdgeInsets.all(12), children: [
              PoiButton(icon: Icons.volume_up, label: 'Say all points', hint: 'Reads the names and distances',
                  onPressed: () => say(PoiSpeech.list(store.pois, here: h))),
              const SizedBox(height: 8),
              if (pois.isEmpty) const Text('No points yet. Use "Add point" on the Localize screen.'),
              for (final p in pois)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      Semantics(
                        header: true,
                        child: Text(
                            h == null ? p.name : '${p.name}, ${PoiSpeech.away(p.distanceTo(h))}',
                            style: Theme.of(context).textTheme.titleLarge),
                      ),
                      const SizedBox(height: 6),
                      Row(children: [
                        Expanded(child: PoiButton(icon: Icons.edit, label: 'Rename ${p.name}',
                            hint: 'Then say the new name', onPressed: () => _rename(context, p))),
                        const SizedBox(width: 8),
                        Expanded(child: PoiButton(icon: Icons.delete, label: 'Delete ${p.name}',
                            hint: 'Asks before it deletes', onPressed: () => _delete(context, p))),
                      ]),
                    ]),
                  ),
                ),
            ]);
          },
        ),
      );
}

// A text field for the name, when the phone has no speech recognition (or the user prefers to type).
Future<String?> typePoiName(BuildContext context, String title, {String initial = ''}) {
  final c = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(controller: c, autofocus: true, decoration: const InputDecoration(labelText: 'Name'),
          onSubmitted: (v) => Navigator.pop(context, v)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(context, c.text), child: const Text('Save')),
      ],
    ),
  );
}
