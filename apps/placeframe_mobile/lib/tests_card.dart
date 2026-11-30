import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'device_tests.dart';
import 'sim.dart';
import 'test_guide.dart';

// The first thing on the Localize screen (task #281): does the user need to do something now? 'Nothing for you to do
// now', or 'N tests need you' with the first one's Start button and a Show all button. While a guided test runs, it
// says which one and has Stop. It asks the map-updater again every few minutes and when the app comes back to the
// front, so a new test shows without a restart. The phone's other test app (the bench app) runs automatic tests
// that need nothing from the user; the card says so, so the two apps are not confused.
class TestsCard extends StatefulWidget {
  const TestsCard({super.key, this.client, this.guide, this.every = const Duration(minutes: 5)});
  final DeviceTestsClient? client; // tests; default: the issue reporter's server and login
  final TestGuide? guide; // tests; default TestGuide.instance
  final Duration every;

  @override
  State<TestsCard> createState() => _TestsCardState();
}

class _TestsCardState extends State<TestsCard> with WidgetsBindingObserver {
  DeviceTestsClient? get _client => widget.client ?? DeviceTestsClient.fromReporter();
  TestGuide get _guide => widget.guide ?? TestGuide.instance;
  List<DeviceTest>? _tests; // the map-updater's list; null: not known yet
  String _place = 'lakehouse';
  String? _error;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _guide.onResult = _load; // a work item ended with a result: the count changes
    _load();
    _timer = Timer.periodic(widget.every, (_) => _load());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final c = _client;
    if (c == null || !c.available) return;
    try {
      _place = (await SharedPreferences.getInstance()).getString(placeKey) ?? 'lakehouse';
      final r = await c.list(_place);
      if (!mounted) return;
      setState(() {
        _tests = r.tests;
        _error = null;
      });
      Sim.event({'ev': 'tests_card', 'place': _place, 'needed': [for (final t in _needed!) t.id]});
    } catch (e) {
      if (mounted) setState(() => _error = 'Could not check for work items: $e');
    }
  }

  // The work items to do now: no result for their version, also none just sent from this phone (#322).
  List<DeviceTest>? get _needed => _tests?.where((t) => !_guide.finished(t)).toList();

  Future<void> _openList() async {
    await Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => DeviceTestsScreen(client: _client, guide: widget.guide)));
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    if (_client == null || !(_client?.available ?? false)) return const SizedBox.shrink();
    final style = Theme.of(context).textTheme;
    return ListenableBuilder(
      listenable: _guide,
      builder: (context, _) {
        final running = _guide.test;
        final needed = _needed;
        final String headline;
        final String detail;
        final List<Widget> buttons;
        if (running != null) {
          headline = 'Work item running: ${running.title}';
          detail = 'Step ${_guide.step + 1} of ${_guide.count}. Use the bar at the top: Repeat, Next step or Stop.';
          buttons = [OutlinedButton(onPressed: _guide.stop, child: const Text('Stop work item'))];
        } else if (needed == null) {
          headline = _error == null ? 'Checking for work items…' : 'Work items: not known';
          detail = _error ?? '';
          buttons = [];
        } else if (needed.isEmpty) {
          headline = 'Nothing for you to do now';
          detail = 'No work item for you at the ${placeName(_place).toLowerCase()}. '
              'If the bench app is in front, it runs automatic measurements: keep the phone still, nothing else to do.';
          buttons = [OutlinedButton(onPressed: _openList, child: const Text('All work items'))];
        } else {
          final first = needed.first;
          headline = needed.length == 1 ? '1 work item to do' : '${needed.length} work items to do';
          detail = 'Next: ${first.title}.${first.effort.isEmpty ? '' : ' ${first.effort}.'}'
              '${first.why.isEmpty ? '' : ' ${first.why}'}';
          buttons = [
            FilledButton.icon(
                onPressed: () => _guide.start(first, _client),
                icon: const Icon(Icons.record_voice_over),
                label: const Text('Start with spoken steps')),
            OutlinedButton(onPressed: _openList, child: const Text('Show all work items')),
          ];
        }
        return Card(
          color: needed != null && needed.isNotEmpty && running == null
              ? Theme.of(context).colorScheme.primaryContainer
              : null,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Semantics(
                liveRegion: true,
                header: true,
                child: Text(headline, style: style.titleLarge),
              ),
              if (detail.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 4), child: Text(detail)),
              if (buttons.isNotEmpty) const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 8, children: buttons),
            ]),
          ),
        );
      },
    );
  }
}
