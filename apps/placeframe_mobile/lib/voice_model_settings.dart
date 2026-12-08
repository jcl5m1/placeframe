// The app's parts of the on-device voice model (#573): one model manager and one back end for the app, the
// Settings block "Voice understanding" (the policy, and the optional model on the phone: download after a space
// check and an approval, the state, delete), and the phone test runner (an adb intent).
import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'config.dart';
import 'sim.dart';
import 'voice_llm.dart';
import 'voice_local.dart';

class ConfigModelStore implements VoiceModelStore {
  ConfigModelStore(this.config);
  final Config config;
  @override
  bool get enabled => config.voiceModelEnabled;
  @override
  set enabled(bool v) => config.voiceModelEnabled = v;
  @override
  String get modelJson => config.voiceModel;
  @override
  set modelJson(String v) => config.voiceModel = v;
}

// The app's single model manager and back end; null on a platform with no plugin (tests, iOS).
class VoiceLocal {
  VoiceLocal._(this.manager, this.backend);

  static VoiceLocal? instance;

  final VoiceModelManager manager;
  final LiteRtBackend backend;

  static Future<VoiceLocal?> start({required Config config, required VoiceAssets? assets,
      required Future<Map<String, String>> Function() headers, LocalLlmPlatform? platform}) async {
    if (assets == null || (platform == null && !Platform.isAndroid)) return null;
    final p = platform ?? MethodChannelLlm();
    final m = VoiceModelManager(platform: p, store: ConfigModelStore(config), mapperUrl: () => config.mapperUrl, headers: headers);
    final b = LiteRtBackend(
        platform: p,
        assets: assets,
        modelPath: () => VoicePolicy.parse(config.voiceUnderstanding) == VoicePolicy.off ? null : m.modelPath,
        modelId: m.model?.id ?? 'gemma-4-e2b',
        device: () => config.voiceModelDevice,
        mode: () => config.voiceModelMode);
    final v = VoiceLocal._(m, b);
    instance = v;
    try {
      await m.resume();
    } catch (_) {}
    if (v._tabOpen) v.tabOpened();
    p.events.listen((e) {
      if (e['type'] == 'bench') unawaited(v._bench('${e['job']}', '${e['label']}'));
      if (e['type'] == 'download_done') unawaited(m.refresh());
    }, onError: (_) {});
    return v;
  }

  // The Localize tab opened: load the model in the background when it is on the phone and voice understanding is on.
  bool _tabOpen = false;

  void tabOpened() {
    _tabOpen = true;
    if (backend.modelPath() != null) unawaited(backend.warmUp());
  }

  // The adb test run (runVoiceBench): the job file and the result are in the app's external files folder.
  Future<void> _bench(String job, String label) async {
    final dir = await getExternalStorageDirectory();
    if (dir == null) return;
    final f = File(job.startsWith('/') ? job : '${dir.path}/$job');
    debugPrint('PF: voice bench $label from ${f.path}');
    try {
      await manager.refresh();
      debugPrint('PF: voice bench model ${manager.state.name} ${manager.doneBytes} bytes, path ${backend.modelPath()}');
      final out = await runVoiceBench(backend, f, dir, label);
      debugPrint('PF: voice bench done ${out.path}');
      Sim.event({'ev': 'voice_bench_done', 'file': out.path});
    } catch (e) {
      debugPrint('PF: voice bench failed: $e');
    }
  }
}

// Settings > Voice understanding: Cloud (default), Phone (only with the model on the phone), Fixed commands; and the
// block of the optional model on the phone.
class VoiceUnderstandingSettings extends StatefulWidget {
  const VoiceUnderstandingSettings({super.key, required this.config, this.local});
  final Config config;
  final VoiceLocal? local;

  @override
  State<VoiceUnderstandingSettings> createState() => _VoiceUnderstandingSettingsState();
}

class _VoiceUnderstandingSettingsState extends State<VoiceUnderstandingSettings> {
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    widget.local?.manager.refresh();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.config, local = widget.local, theme = Theme.of(context);
    return ListenableBuilder(
      listenable: local?.manager ?? ChangeNotifier(),
      builder: (context, _) {
        final m = local?.manager;
        final onPhone = m != null && m.store.enabled && m.state == ModelDownloadState.done;
        final policy = VoicePolicy.parse(c.voiceUnderstanding);
        final shown = policy == VoicePolicy.device && !onPhone ? VoicePolicy.cloud : policy;
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Semantics(header: true, child: Text('Voice understanding', style: theme.textTheme.titleMedium)),
          SegmentedButton<String>(
            segments: [
              const ButtonSegment(value: 'cloud', label: Text('Cloud'), tooltip: 'A cloud language model, through the Placeframe server'),
              ButtonSegment(value: 'device', label: const Text('Phone'), enabled: onPhone,
                  tooltip: 'The voice model on this phone only'),
              const ButtonSegment(value: 'off', label: Text('Fixed commands'), tooltip: 'Only the fixed commands, on the phone'),
            ],
            selected: {shown.name},
            onSelectionChanged: (v) {
              setState(() => c.voiceUnderstanding = v.first);
              if (v.first == 'off') unawaited(local?.backend.unload('feature_off'));
            },
          ),
          Text(switch (shown) {
            VoicePolicy.off => 'The microphone button understands the fixed commands (say help). Nothing is sent.',
            VoicePolicy.device => 'The microphone button understands free speech with the voice model on this phone. '
                'Nothing is sent.',
            VoicePolicy.cloud => 'The microphone button understands free speech. Your spoken request goes as text, with '
                'the place names of this map, to the Placeframe server and a cloud language model. Audio, images and '
                'your position are not sent. Without a connection: ${onPhone ? 'the voice model on this phone' : 'the fixed commands'}.',
          }, style: theme.textTheme.bodySmall),
          if (m != null) ...[
            const SizedBox(height: 8),
            Text('Voice model on this phone (optional)', style: theme.textTheme.titleSmall),
            Text(m.stateText),
            Wrap(spacing: 8, children: [
              if (m.state != ModelDownloadState.done || !m.store.enabled)
                OutlinedButton(
                    onPressed: _busy || m.state == ModelDownloadState.waiting || m.state == ModelDownloadState.running
                        ? null
                        : () => _download(context, m),
                    child: const Text('Download the voice model')),
              if (m.store.enabled || m.state != ModelDownloadState.none)
                OutlinedButton(onPressed: _busy ? null : () => _delete(m), child: const Text('Delete the voice model')),
            ]),
          ],
        ]);
      },
    );
  }

  // The space check, then the approval with the space it uses; the download waits for Wi-Fi.
  Future<void> _download(BuildContext context, VoiceModelManager m) async {
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final info = await m.fetchManifest();
      final space = await m.checkSpace(info);
      if (!context.mounted) return;
      if (!space.ok) {
        await _message(context, 'Not enough space', VoiceModelManager.spaceText(info, space));
        return;
      }
      final yes = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
                title: const Text('Download the voice model?'),
                content: Text(VoiceModelManager.approvalText(info, space)),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
                  TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Download on Wi-Fi')),
                ],
              ));
      await m.startDownload(info, approved: yes == true);
      if (yes == true) messenger.showSnackBar(const SnackBar(content: Text('The voice model downloads when the phone is on Wi-Fi.')));
    } on VoiceModelProblem catch (e) {
      if (context.mounted) await _message(context, 'Voice model', e.message);
    } catch (e) {
      if (context.mounted) await _message(context, 'Voice model', 'The download did not start: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(VoiceModelManager m) async {
    setState(() => _busy = true);
    try {
      await m.delete();
      if (widget.config.voiceUnderstanding == 'device') widget.config.voiceUnderstanding = 'cloud';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _message(BuildContext context, String title, String text) => showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(text),
          actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))]));
}
