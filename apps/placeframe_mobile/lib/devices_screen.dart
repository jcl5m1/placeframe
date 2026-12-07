import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:screen_brightness/screen_brightness.dart';

import 'api.dart';
import 'devices.dart';
import 'guidance.dart';
import 'localization.dart';
import 'phone_device.dart';
import 'sim.dart';

// Settings > Devices and Pair a device (task #362). The logic is in lib/devices.dart. Every control has a TalkBack
// label and hint and is at least 88 dp high; the app's voice says each state change (also with TalkBack off).

// What the screens need from the app; tests give fakes.
// The explanation at the top of Linked Devices (user 12-07).
const linkedDevicesIntro = 'Link a standalone device, such as a camera board, so it can localize with Placeframe '
    'using your login account. This is not for Insta360 cameras: import their recordings from Settings.';

class DevicesEnv {
  DevicesEnv({
    required this.api,
    required this.say,
    required this.mapIds,
    required this.maps,
    this.sayCode,
    this.vibrate,
    this.keepScreenOn,
    this.fullBrightness,
    this.event,
  });

  final DevicesApi api;
  final void Function(String text, String key) say; // the app's speech queue (logged as cues)
  final void Function(String text)? sayCode; // the code: said, never logged or kept in the speech history
  final List<String> Function() mapIds; // the maps that localization uses now
  final Future<List<MapInfo>> Function() maps; // all the user's maps
  final void Function()? vibrate;
  final Future<void> Function(bool on)? keepScreenOn;
  final Future<void> Function(bool on)? fullBrightness;
  final void Function(Map<String, dynamic> e)? event;

  // The app's voice, maps and vibration from the localization session.
  factory DevicesEnv.of(LocalizationSession s) {
    final nav = s.nav;
    return DevicesEnv(
      api: DevicesApi(
          baseUrl: () => s.config.serverUrl,
          token: s.api.auth.token,
          headers: () async => {'User-Agent': (await PhoneDevice.current()).userAgent()}),
      say: (text, key) => nav.speaker.say(Cue(nav.speaker.now, CueKind.info, text, priority: 3, key: key)),
      sayCode: (text) => nav.voice.speak(text, 'pair_code', rate: s.config.speechRate * 0.8),
      mapIds: () => s.selected.toList(),
      maps: () async {
        try {
          return await s.api.maps();
        } catch (_) {
          return s.maps;
        }
      },
      vibrate: () => nav.voice.haptic(Haptic.arrive),
      // Off again after the screen only when the directions do not need the screen on.
      keepScreenOn: (on) => nav.voice.keepScreenOn(on || nav.guiding),
      fullBrightness: (on) async {
        try {
          on
              ? await ScreenBrightness.instance.setApplicationScreenBrightness(1.0)
              : await ScreenBrightness.instance.resetApplicationScreenBrightness();
        } catch (_) {}
      },
      event: Sim.event,
    );
  }
}

const _tall = Size.fromHeight(88); // the smallest button height on these screens

ButtonStyle _big(BuildContext context) => FilledButton.styleFrom(
    minimumSize: _tall, textStyle: Theme.of(context).textTheme.titleLarge, padding: const EdgeInsets.all(16));
ButtonStyle _bigOutlined(BuildContext context) => OutlinedButton.styleFrom(
    minimumSize: _tall, textStyle: Theme.of(context).textTheme.titleMedium, padding: const EdgeInsets.all(12));

// A full-width button with a TalkBack label and hint.
Widget _button(BuildContext context, String text,
    {required VoidCallback? onPressed, String? label, String? hint, IconData? icon, bool primary = false, Key? key}) {
  final child = Text(text, textAlign: TextAlign.center);
  final b = primary
      ? (icon == null
          ? FilledButton(key: key, style: _big(context), onPressed: onPressed, child: child)
          : FilledButton.icon(key: key, style: _big(context), onPressed: onPressed, icon: Icon(icon), label: child))
      : (icon == null
          ? OutlinedButton(key: key, style: _bigOutlined(context), onPressed: onPressed, child: child)
          : OutlinedButton.icon(key: key, style: _bigOutlined(context), onPressed: onPressed, icon: Icon(icon), label: child));
  return Semantics(
      button: true, label: label ?? text, hint: hint, excludeSemantics: true, onTap: onPressed, enabled: onPressed != null,
      child: SizedBox(width: double.infinity, child: b));
}

// ------------------------------------------------------------------------------------------------ the list

class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key, required this.env, this.now});
  final DevicesEnv env;
  final DateTime Function()? now;

  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  List<PairedDevice>? _devices;
  String? _error;
  Map<String, String> _mapNames = {};
  List<MapInfo> _maps = [];

  DevicesEnv get env => widget.env;

  @override
  void initState() {
    super.initState();
    env.event?.call({'ev': 'devices', 'name': 'open'});
    _load();
  }

  Future<void> _load() async {
    try {
      final devices = await env.api.list();
      if (!mounted) return;
      setState(() {
        _devices = devices;
        _error = null;
      });
      env.event?.call({'ev': 'devices', 'name': 'list', 'count': devices.length});
    } on DevicesException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message);
      env.say(e.message, 'pair');
    }
    try {
      final maps = await env.maps();
      if (!mounted) return;
      setState(() {
        _maps = maps;
        _mapNames = {for (final m in maps) m.id: m.name};
      });
    } catch (_) {}
  }

  Future<void> _pair() async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => PairDeviceScreen(env: env, mapName: (id) => _mapNames[id], now: widget.now)));
    if (mounted) _load();
  }

  Future<void> _rename(PairedDevice d) async {
    final ctl = TextEditingController(text: d.name);
    final name = await showDialog<String>(
        context: context,
        builder: (c) => AlertDialog(
              title: Text('Rename ${d.name}'),
              content: TextField(
                  controller: ctl,
                  autofocus: true,
                  maxLength: 100,
                  decoration: const InputDecoration(labelText: 'New name'),
                  onSubmitted: (v) => Navigator.pop(c, v)),
              actions: [
                TextButton(style: TextButton.styleFrom(minimumSize: const Size(88, 88)), onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
                TextButton(style: TextButton.styleFrom(minimumSize: const Size(88, 88)), onPressed: () => Navigator.pop(c, ctl.text), child: const Text('Save')),
              ],
            ));
    final n = name?.trim() ?? '';
    if (n.isEmpty || n == d.name) return;
    await _change(() => env.api.update(d.id, name: n), 'Renamed: $n.');
  }

  Future<void> _chooseMaps(PairedDevice d) async {
    final chosen = {...d.mapIds};
    final maps = _maps.isEmpty ? await env.maps() : _maps;
    if (!mounted) return;
    final ok = await showDialog<bool>(
        context: context,
        builder: (c) => StatefulBuilder(
            builder: (c, set) => AlertDialog(
                  title: Text('Maps for ${d.name}'),
                  content: SizedBox(
                    width: double.maxFinite,
                    child: maps.isEmpty
                        ? const Text('No maps.')
                        : ListView(shrinkWrap: true, children: [
                            for (final m in maps)
                              CheckboxListTile(
                                minTileHeight: 88,
                                value: chosen.contains(m.id),
                                title: Text(m.name),
                                onChanged: (v) => set(() => v == true ? chosen.add(m.id) : chosen.remove(m.id)),
                              ),
                          ]),
                  ),
                  actions: [
                    TextButton(style: TextButton.styleFrom(minimumSize: const Size(88, 88)), onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
                    TextButton(style: TextButton.styleFrom(minimumSize: const Size(88, 88)), onPressed: () => Navigator.pop(c, true), child: const Text('Save')),
                  ],
                )));
    if (ok != true) return;
    final names = [for (final m in maps) if (chosen.contains(m.id)) m.name];
    await _change(() => env.api.update(d.id, mapIds: [for (final m in maps) if (chosen.contains(m.id)) m.id]),
        names.isEmpty ? 'Maps saved: no maps. ${d.name} uses the maps it asks for.' : 'Maps saved: ${names.join(', ')}.');
  }

  Future<void> _remove(PairedDevice d) async {
    final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
              title: Text('Remove ${d.name}?'),
              content: const Text('It stops localizing at once. To use it again, pair it again.'),
              actions: [
                TextButton(style: TextButton.styleFrom(minimumSize: const Size(88, 88)), onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
                TextButton(style: TextButton.styleFrom(minimumSize: const Size(88, 88)), onPressed: () => Navigator.pop(c, true), child: const Text('Remove')),
              ],
            ));
    if (ok != true) return;
    await _change(() => env.api.remove(d.id), PairTexts.removed(d.name));
  }

  Future<void> _change(Future<Object?> Function() call, String done) async {
    try {
      await call();
      env.say(done, 'pair');
    } on DevicesException catch (e) {
      env.say(e.message, 'pair');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final devices = _devices;
    final now = (widget.now ?? DateTime.now)();
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Linked Devices')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Text(linkedDevicesIntro, key: const Key('linked-intro'), style: text.bodyLarge),
        const SizedBox(height: 16),
        _button(context, 'Link a Device',
            key: const Key('pair'),
            primary: true,
            icon: Icons.qr_code_2,
            hint: 'Shows a code. Hold the phone in front of the device camera.',
            onPressed: _pair),
        const SizedBox(height: 16),
        if (_error != null) ...[
          Text(_error!, style: text.titleMedium),
          const SizedBox(height: 8),
          _button(context, 'Try again', onPressed: _load),
        ] else if (devices == null)
          const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator()))
        else if (devices.isEmpty)
          Padding(padding: const EdgeInsets.all(16), child: Text('No linked devices', style: text.titleLarge))
        else
          for (final d in devices) _deviceCard(context, d, now),
      ]),
    );
  }

  Widget _deviceCard(BuildContext context, PairedDevice d, DateTime now) {
    final maps = [for (final id in d.mapIds) _mapNames[id] ?? 'a map'];
    final lines = [
      if (d.model.isNotEmpty) d.model,
      lastSeenText(d.lastSeenAt, now),
      maps.isEmpty ? 'No maps chosen' : 'Maps: ${maps.join(', ')}',
    ];
    final text = Theme.of(context).textTheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Semantics(
            header: true,
            label: '${d.name}. ${lines.join('. ')}.',
            excludeSemantics: true,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(d.name, style: text.titleLarge),
              for (final l in lines) Text(l, style: text.bodyLarge),
            ]),
          ),
          const SizedBox(height: 8),
          _button(context, 'Rename', label: 'Rename ${d.name}', icon: Icons.edit, onPressed: () => _rename(d)),
          const SizedBox(height: 8),
          _button(context, 'Change maps',
              label: 'Change maps of ${d.name}', hint: 'Choose the maps it localizes in', icon: Icons.map,
              onPressed: () => _chooseMaps(d)),
          const SizedBox(height: 8),
          _button(context, 'Remove',
              label: 'Remove ${d.name}', hint: 'It stops localizing at once', icon: Icons.delete_outline,
              onPressed: () => _remove(d)),
        ]),
      ),
    );
  }
}

// ------------------------------------------------------------------------------------------------ pair a device

// The QR code of [text]: alphanumeric mode when the text allows it (the upper-case qr_text of the server), so the
// code is small (version 3 for the usual hosts) and a low-resolution fisheye camera reads it more easily.
QrCode pairingQr(String text) {
  const ecl = QrErrorCorrectLevel.M;
  if (RegExp(r'^[0-9A-Z $%*+\-./:]+$').hasMatch(text)) {
    for (var v = 1; v <= 40; v++) {
      try {
        final q = QrCode(v, ecl)..addAlphaNumeric(text);
        QrImage(q); // throws when the text does not fit in this version
        return q;
      } catch (_) {}
    }
  }
  return QrCode.fromData(data: text, errorCorrectLevel: ecl);
}

class PairDeviceScreen extends StatefulWidget {
  const PairDeviceScreen({super.key, required this.env, this.mapName, this.now, this.autoTimer = true});
  final DevicesEnv env;
  final String? Function(String id)? mapName;
  final DateTime Function()? now;
  final bool autoTimer;

  @override
  State<PairDeviceScreen> createState() => _PairDeviceScreenState();
}

class _PairDeviceScreenState extends State<PairDeviceScreen> {
  late final PairingController c;
  Map<String, String> _names = {};

  DevicesEnv get env => widget.env;

  @override
  void initState() {
    super.initState();
    c = PairingController(
      api: env.api,
      mapIds: env.mapIds,
      mapName: (id) => widget.mapName?.call(id) ?? _names[id],
      say: env.say,
      vibrate: env.vibrate,
      onEvent: env.event,
      now: widget.now,
      autoTimer: widget.autoTimer,
    )..addListener(_changed);
    env.keepScreenOn?.call(true);
    env.fullBrightness?.call(true);
    // The map names for "It localizes in ...", when the caller has none.
    if (widget.mapName == null) {
      env.maps().then((m) {
        if (mounted) _names = {for (final x in m) x.id: x.name};
      }, onError: (Object _) {});
    }
    c.start();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    c.removeListener(_changed);
    c.dispose(); // cancels a code that still waits
    env.keepScreenOn?.call(false);
    env.fullBrightness?.call(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final p = c.pairing;
    return Scaffold(
      appBar: AppBar(title: const Text('Link a Device')),
      body: SafeArea(
        child: ListView(padding: const EdgeInsets.all(16), children: [
          if (c.state == PairState.waiting && p != null) ...[
            Semantics(
              image: true,
              label: PairTexts.qrLabel,
              excludeSemantics: true,
              child: AspectRatio(
                aspectRatio: 1,
                child: ColoredBox(
                  color: Colors.white,
                  child: QrImageView.withQr(
                    key: const Key('qr'),
                    qr: pairingQr(p.qrText),
                    backgroundColor: Colors.white,
                    padding: const EdgeInsets.all(20), // the quiet zone
                    eyeStyle: const QrEyeStyle(eyeShape: QrEyeShape.square, color: Colors.black),
                    dataModuleStyle: const QrDataModuleStyle(dataModuleShape: QrDataModuleShape.square, color: Colors.black),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Semantics(
              label: 'Code ${spokenCode(p.code)}',
              excludeSemantics: true,
              child: Text(groupedCode(p.code),
                  key: const Key('code'),
                  textAlign: TextAlign.center,
                  style: text.displayMedium?.copyWith(fontFamily: 'monospace', letterSpacing: 4, fontWeight: FontWeight.bold)),
            ),
            Text('Code is good for ${countdownText(c.secondsLeft)}',
                key: const Key('countdown'), textAlign: TextAlign.center, style: text.titleLarge),
            const SizedBox(height: 8),
          ],
          if (c.state == PairState.starting)
            const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator())),
          if (c.state == PairState.paired) const Icon(Icons.check_circle, size: 96, color: Colors.greenAccent),
          Text(c.state == PairState.waiting ? 'Hold the phone screen 15 to 30 cm in front of the device camera.' : c.status,
              key: const Key('status'), textAlign: TextAlign.center, style: text.titleLarge),
          if (c.error != null && c.state == PairState.paired)
            Padding(padding: const EdgeInsets.only(top: 8), child: Text(c.error!, textAlign: TextAlign.center, style: text.titleMedium)),
          const SizedBox(height: 16),
          ..._actions(context, p),
        ]),
      ),
    );
  }

  List<Widget> _actions(BuildContext context, Pairing? p) {
    void done() => Navigator.of(context).maybePop();
    final gap = const SizedBox(height: 12);
    switch (c.state) {
      case PairState.starting:
        return [_button(context, 'Cancel', onPressed: done)];
      case PairState.waiting:
        return [
          if (env.sayCode != null && p != null) ...[
            _button(context, 'Say the code',
                icon: Icons.record_voice_over,
                hint: 'Says the code one character at a time, for a device that takes a typed code',
                onPressed: () => env.sayCode!(spokenCode(p.code))),
            gap,
          ],
          _button(context, 'Cancel', hint: 'Cancels the code and goes back', onPressed: done),
        ];
      case PairState.paired:
        final name = c.device?.name ?? 'the device';
        return [
          _button(context, 'Undo',
              key: const Key('undo'), primary: true, icon: Icons.undo, label: 'Undo', hint: 'Removes $name at once',
              onPressed: c.undo),
          gap,
          _button(context, 'Done', onPressed: done),
        ];
      case PairState.undone:
        return [
          _button(context, 'Pair again', primary: true, hint: 'Shows a new code', onPressed: c.start),
          gap,
          _button(context, 'Done', onPressed: done),
        ];
      case PairState.expired:
      case PairState.cancelled:
        return [
          _button(context, 'New code', key: const Key('new'), primary: true, hint: 'Shows a new code', onPressed: c.start),
          gap,
          _button(context, 'Done', onPressed: done),
        ];
      case PairState.error:
        return [
          _button(context, 'Try again', primary: true, onPressed: c.start),
          gap,
          _button(context, 'Done', onPressed: done),
        ];
    }
  }
}
