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

// Points of interest on the Localize screen (task #78), made for a blind user with TalkBack: large labelled
// buttons, a live status line, and spoken feedback for every action and every error.
//   Add a point: asks for a name (speech dialog), saves the point where the phone is, says "Saved: <name>. ...".
//   List points: says the points, nearest first, and opens the list, with Rename and Delete buttons for each point.
//   By voice (the microphone button, lib/voice_command.dart, and [command]): "list points", "delete <name>",
//   "rename <name> to <new name>", "add <name>".
// The actions and the last message are shared ([PoiActions]) by the buttons and the microphone.
class PoiActions extends ChangeNotifier {
  PoiActions({required this.mapId, required this.where, required this.listen, required this.say,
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

  String message = '';
  PoiStore? _store;

  PoiStore? get current {
    final id = mapId();
    if (id == null) return null;
    if (_store?.mapId != id) {
      _store?.onConnectionChange = null;
      _store = storeFor(id)..onConnectionChange = (online) => _tell(online ? PoiSpeech.online : PoiSpeech.offline);
    }
    return _store;
  }

  void _tell(String text) {
    say(text);
    message = text;
    notifyListeners();
  }

  // The speech dialog; null (after saying why) when nothing usable was heard. Without a recognizer, a text field
  // (when [context] is given and still mounted).
  Future<String?> _hear(String prompt, BuildContext? context) async {
    List<String> said;
    try {
      said = await listen(prompt);
    } catch (_) {
      if (context == null || !context.mounted) {
        _tell(PoiSpeech.noSpeech);
        return null;
      }
      say(PoiSpeech.noSpeech);
      return typePoiName(context, prompt);
    }
    final text = said.map((s) => s.trim()).where((s) => s.isNotEmpty).firstOrNull;
    if (text == null && !(heardFeedback?.call() ?? false)) _tell(PoiSpeech.noName);
    return text;
  }

  Future<void> add(BuildContext context, [String? spoken]) async {
    final store = current;
    if (store == null) return _tell(PoiSpeech.noMap);
    if (where() == null) return _tell(PoiSpeech.notLocalized);
    final name = spoken ?? await _hear('Name this point', context);
    if (name == null || name.trim().isEmpty) return;
    final place = where(); // where the phone is now, after the dialog
    if (place == null || place.mapId != store.mapId) return _tell(PoiSpeech.notLocalized);
    final poi = await store.add(name, place.p3, level: place.level);
    _tell(PoiSpeech.saved(poi.name, store.pois.length, room: place.room));
    onChanged?.call();
  }

  Future<void> command(BuildContext context) async {
    final store = current;
    if (store == null) return _tell(PoiSpeech.noMap);
    final said = await _hear('Say: list points, add a name, delete a name, or rename a name to a new name', null);
    if (said == null || !context.mounted) return;
    await handle(context, PoiCommand.parse(said));
  }

  // A points command that was heard already.
  Future<void> handle(BuildContext context, PoiCommand c) async {
    final store = current;
    if (store == null) return _tell(PoiSpeech.noMap);
    switch (c.kind) {
      case PoiCommandKind.list:
        sayList();
      case PoiCommandKind.add:
        if (context.mounted) await add(context, c.name);
      case PoiCommandKind.unknown:
        _tell(PoiSpeech.notUnderstood(c.name));
      case PoiCommandKind.delete:
        final poi = store.match([c.name]);
        if (poi == null) return _tell(PoiSpeech.notFound(c.name));
        await store.remove(poi.id);
        _tell(PoiSpeech.deleted(poi.name, store.pois.length));
        onChanged?.call();
      case PoiCommandKind.rename:
        final poi = store.match([c.name]);
        if (poi == null) return _tell(PoiSpeech.notFound(c.name));
        final renamed = await store.rename(poi.id, c.newName);
        _tell(PoiSpeech.renamed(poi.name, renamed?.name ?? c.newName));
        onChanged?.call();
    }
  }

  void sayList() {
    final store = current;
    if (store == null) return _tell(PoiSpeech.noMap);
    _tell(PoiSpeech.list(store.pois, here: where()?.p3));
  }

  // "List points": says the points and opens the list.
  void openList(BuildContext context) {
    final store = current;
    if (store == null) return _tell(PoiSpeech.noMap);
    sayList();
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => PoiListScreen(
            store: store, listen: listen, say: say, here: () => where()?.p3, onChanged: onChanged,
            heardFeedback: heardFeedback)));
  }
}

// The points controls on the Localize tab (task #318): the points line (a live region: TalkBack reads the
// message of every action), "Add a point" and "List points".
class PoiPanel extends StatefulWidget {
  const PoiPanel({super.key, this.actions, this.mapId, this.where, this.listen, this.say,
      this.storeFor = PoiStore.forMap, this.onChanged, this.heardFeedback})
      : assert(actions != null || (mapId != null && where != null && listen != null && say != null));

  final PoiActions? actions; // shared with the microphone; null: the panel makes its own from the callbacks below
  final String? Function()? mapId;
  final PoiPlace? Function()? where;
  final Future<List<String>> Function(String prompt)? listen;
  final void Function(String text)? say;
  final bool Function()? heardFeedback;
  final PoiStore Function(String mapId) storeFor;
  final VoidCallback? onChanged;

  @override
  State<PoiPanel> createState() => _PoiPanelState();
}

class _PoiPanelState extends State<PoiPanel> {
  late final PoiActions _actions = widget.actions ??
      PoiActions(mapId: widget.mapId!, where: widget.where!, listen: widget.listen!, say: widget.say!,
          storeFor: widget.storeFor, onChanged: widget.onChanged, heardFeedback: widget.heardFeedback);

  @override
  void dispose() {
    if (widget.actions == null) _actions.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a = _actions;
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: a,
      builder: (context, _) {
        final store = a.current;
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
            final message = a.message;
            return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              PoiButton(icon: Icons.add_location_alt, label: 'Add a point',
                  hint: 'Saves a point where you are. Then say its name', onPressed: () => a.add(context), large: true),
              const SizedBox(height: 12),
              PoiButton(icon: Icons.list, label: 'List points',
                  hint: 'Says your $n points and opens the list, to rename or delete them',
                  onPressed: () => a.openList(context), large: true),
              const SizedBox(height: 6),
              Semantics(
                liveRegion: true,
                child: Text(message.isEmpty ? 'Points: $n$upload' : message, style: theme.textTheme.titleMedium),
              ),
              if (message.isNotEmpty) Text('Points: $n$upload', style: theme.textTheme.bodyMedium),
            ]);
          },
        );
      },
    );
  }
}

// A large button with a TalkBack label and hint (at least 64 dp high; 88 dp for the main actions).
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
              if (pois.isEmpty) const Text('No points yet. Use "Add a point" on the Localize screen.'),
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

// Rename a room or a point (task #344): a text field with the current name, Save and Cancel. [save] returns null
// when the name is saved, else the problem, which shows below the field (a live region: TalkBack reads it) and the
// dialog stays open. Returns the saved name, or null after Cancel.
Future<String?> showRenameDialog(BuildContext context,
        {required String title, required String current, required Future<String?> Function(String name) save}) =>
    showDialog<String>(context: context, builder: (_) => RenameDialog(title: title, current: current, save: save));

class RenameDialog extends StatefulWidget {
  const RenameDialog({super.key, required this.title, required this.current, required this.save});
  final String title, current;
  final Future<String?> Function(String name) save;

  @override
  State<RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<RenameDialog> {
  late final _text = TextEditingController(text: widget.current)
    ..selection = TextSelection(baseOffset: 0, extentOffset: widget.current.length);
  String? _error;
  bool _saving = false;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final name = _text.text.trim();
    if (name.isEmpty) return setState(() => _error = 'Write a name first.');
    setState(() {
      _saving = true;
      _error = null;
    });
    final problem = await widget.save(name);
    if (!mounted) return;
    if (problem == null) return Navigator.of(context).pop(name);
    setState(() {
      _saving = false;
      _error = problem;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(widget.title),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        TextField(
          controller: _text,
          autofocus: true,
          maxLength: 80,
          enabled: !_saving,
          textInputAction: TextInputAction.done,
          decoration: const InputDecoration(labelText: 'New name'),
          onSubmitted: (_) => _save(),
        ),
        if (_saving) const Padding(padding: EdgeInsets.only(top: 8), child: Text('Saving…')),
        if (_error != null)
          Semantics(
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!, style: TextStyle(color: theme.colorScheme.error, fontSize: 16)),
            ),
          ),
      ]),
      actions: [
        SizedBox(height: 56, child: TextButton(onPressed: _saving ? null : () => Navigator.of(context).pop(),
            child: const Text('Cancel', style: TextStyle(fontSize: 18)))),
        SizedBox(height: 56, child: FilledButton(onPressed: _saving ? null : _save,
            child: const Text('Save', style: TextStyle(fontSize: 18)))),
      ],
    );
  }
}
