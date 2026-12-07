import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'issue_report.dart';
import 'test_guide.dart';
import 'region_block.dart';

// What to test (task #64): the checks the agents need on the real phone, from the map-updater
// (GET <mapperUrl>/device-tests?place=..., mapper/device_tests.py). Settings > What to test shows the list for the
// place the user is at; each test has steps, the expected result, and Passed / Problem / Skip buttons. A result goes
// to the map-updater (POST <mapperUrl>/device-tests/<id>/result), which tells the agent that owns the test's task.

class DeviceTest {
  DeviceTest(this.json);
  final Map<String, dynamic> json;
  String get id => json['id'] as String;
  String get title => json['title'] as String? ?? id;
  int? get task => json['task'] as int?;
  List<String> get places => [for (final p in json['places'] as List? ?? const ['any']) p as String];
  List<String> get steps => [for (final s in json['steps'] as List? ?? const []) s as String];
  String get expect => json['expect'] as String? ?? '';
  String get status => json['status'] as String? ?? 'open';
  String get lastNote => ((json['last'] as Map?)?['note'] as String?) ?? '';
  String get why => json['why'] as String? ?? '';
  // Per step: the app event that completes it ('ev' or 'ev:text prefix', see TestGuide.observe), or null (the user
  // taps Next step).
  List<String?> get done => [for (final d in json['done'] as List? ?? const []) d as String?];
  String? doneOf(int step) => step < done.length ? done[step] : null;
  int? get minutes => (json['minutes'] as num?)?.round();
  bool? get walk => json['walk'] as bool?; // null: not known
  // The work item's version: the map-updater asks again for a result when it changes (after a fix).
  int get version => (json['version'] as num?)?.toInt() ?? 1;
  // No result yet for this version. Any result (passed, problem, skipped) makes it done (#322: a problem waits for
  // the agents, who change the version after a fix). See also TestGuide.finished (a result just sent).
  bool get needsYou => status == 'open';
  // 'About 3 minutes, walking' / 'About 1 minute, no walking'.
  String get effort =>
      [
        if (minutes != null) 'About $minutes ${minutes == 1 ? 'minute' : 'minutes'}',
        if (walk != null) walk! ? 'walking' : 'no walking',
      ].join(', ');
}

class DeviceTestsClient {
  DeviceTestsClient({required this.baseUrl, required this.token, http.Client? client})
      : _client = client ?? newHttpClient();
  final String Function() baseUrl;
  final Future<String> Function() token;
  final http.Client _client;
  static const timeout = Duration(seconds: 20);

  static DeviceTestsClient? fromReporter() {
    final r = IssueReporter.maybe;
    return r == null ? null : DeviceTestsClient(baseUrl: r.baseUrl, token: r.token);
  }

  bool get available => baseUrl().isNotEmpty;

  Future<({List<DeviceTest> tests, List<String> places})> list(String place) async {
    final r = await _client
        .get(Uri.parse('${baseUrl()}/device-tests?place=${Uri.encodeQueryComponent(place)}'),
            headers: {'Authorization': 'Bearer ${await token()}'})
        .timeout(timeout);
    if (r.statusCode != 200) throw HttpException('error ${r.statusCode}');
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    return (
      tests: [for (final t in j['tests'] as List) DeviceTest(Map<String, dynamic>.from(t as Map))],
      places: [for (final p in j['places'] as List? ?? const []) p as String],
    );
  }

  // The start of a test on the phone (the guide, #236); returns the server's start time.
  Future<String?> start(String id) async {
    final r = await _client
        .post(Uri.parse('${baseUrl()}/device-tests/$id/start'),
            headers: {'Authorization': 'Bearer ${await token()}', 'Content-Type': 'application/json'},
            body: jsonEncode({'app_version': IssueReporter.version, 'map_id': IssueReporter.maybe?.mapId}))
        .timeout(timeout);
    if (r.statusCode != 200) throw HttpException('error ${r.statusCode}');
    return (jsonDecode(r.body) as Map)['started'] as String?;
  }

  Future<void> result(String id, String result, String note, {String? started}) async {
    final r = await _client
        .post(Uri.parse('${baseUrl()}/device-tests/$id/result'),
            headers: {'Authorization': 'Bearer ${await token()}', 'Content-Type': 'application/json'},
            body: jsonEncode({
              'result': result,
              'note': note,
              'app_version': IssueReporter.version,
              'map_id': IssueReporter.maybe?.mapId,
              'started': ?started,
            }))
        .timeout(timeout);
    if (r.statusCode != 200) throw HttpException('error ${r.statusCode}');
  }
}

const placeKey = 'pf_device_tests_place';
const statusText = {
  'open': 'To do',
  'problem': 'Problem reported',
  'skipped': 'Skipped',
  'passed': 'Passed',
  'sent': 'Result sent',
};

String placeName(String p) => p == 'any' ? 'Anywhere' : p[0].toUpperCase() + p.substring(1);

class DeviceTestsScreen extends StatefulWidget {
  const DeviceTestsScreen({super.key, this.client, this.guide});
  final DeviceTestsClient? client; // tests; default: the issue reporter's server and login
  final TestGuide? guide; // tests; default TestGuide.instance

  @override
  State<DeviceTestsScreen> createState() => _DeviceTestsScreenState();
}

class _DeviceTestsScreenState extends State<DeviceTestsScreen> {
  late final DeviceTestsClient? _client = widget.client ?? DeviceTestsClient.fromReporter();
  TestGuide get _guide => widget.guide ?? TestGuide.instance;
  String _place = 'lakehouse';
  List<DeviceTest> _tests = [];
  List<String> _places = ['lakehouse'];
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    () async {
      _place = (await SharedPreferences.getInstance()).getString(placeKey) ?? 'lakehouse';
      await _load();
    }();
  }

  Future<void> _load() async {
    final c = _client;
    if (c == null || !c.available) {
      setState(() {
        _loading = false;
        _error = 'Set the Map-updater URL in Settings first.';
      });
      return;
    }
    setState(() => _loading = true);
    try {
      final r = await c.list(_place);
      setState(() {
        _tests = r.tests;
        _places = {...r.places.where((p) => p != 'any'), _place}.toList()..sort();
        _error = null;
      });
    } catch (e) {
      setState(() => _error = 'Could not load the work items: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    // A work item with a result (from the map-updater, or just sent from this phone) is done (#322): it leaves the
    // work items to do and shows under Done, until its version changes.
    return ListenableBuilder(listenable: _guide, builder: (context, _) => _build(context));
  }

  Widget _tile(DeviceTest t, {required bool done}) {
    final status = done && t.needsYou ? 'sent' : t.status;
    return Card(
      child: ListTile(
        title: Text(t.title),
        subtitle: Text([statusText[status] ?? status, if (t.effort.isNotEmpty) t.effort].join(' · ')),
        leading: Icon(switch (status) {
          'passed' => Icons.check_circle,
          'problem' => Icons.error,
          'skipped' => Icons.remove_circle_outline,
          'sent' => Icons.check,
          _ => Icons.radio_button_unchecked,
        }, color: switch (status) {
          'passed' => Colors.green,
          'problem' => Colors.redAccent,
          _ => null,
        }),
        onTap: () async {
          final changed = await Navigator.of(context).push<bool>(
              MaterialPageRoute(builder: (_) => DeviceTestScreen(test: t, client: _client!, guide: widget.guide)));
          if (changed == true) await _load();
        },
      ),
    );
  }

  Widget _build(BuildContext context) {
    final todo = [for (final t in _tests) if (!_guide.finished(t)) t];
    final done = [for (final t in _tests) if (_guide.finished(t)) t];
    final open = todo.length;
    return Scaffold(
      appBar: AppBar(title: const Text('Work items'), actions: [
        IconButton(tooltip: 'Refresh the list', onPressed: _load, icon: const Icon(Icons.refresh)),
      ]),
      body: ListView(padding: const EdgeInsets.all(12), children: [
        Row(children: [
          const Text('Where are you?  '),
          DropdownButton<String>(
            value: _place,
            items: [for (final p in _places) DropdownMenuItem(value: p, child: Text(placeName(p)))],
            onChanged: (p) async {
              if (p == null) return;
              (await SharedPreferences.getInstance()).setString(placeKey, p);
              setState(() => _place = p);
              await _load();
            },
          ),
        ]),
        Semantics(
          liveRegion: true,
          child: Text(_loading
              ? 'Loading…'
              : _error ?? '$open of ${_tests.length} work items to do here. Work items for other places are not shown.'),
        ),
        const SizedBox(height: 8),
        for (final t in todo) _tile(t, done: false),
        if (done.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('Done (${done.length}). A work item comes back when the agents change it.',
              style: Theme.of(context).textTheme.titleMedium),
          for (final t in done) _tile(t, done: true),
        ],
      ]),
    );
  }
}

class DeviceTestScreen extends StatefulWidget {
  const DeviceTestScreen({super.key, required this.test, required this.client, this.started, this.afterGuide = false, this.guide});
  final DeviceTest test;
  final DeviceTestsClient client;
  final String? started; // the server's start time of the guided test, when it has one
  final bool afterGuide; // the page opens at the end of a guided test: only the result
  final TestGuide? guide; // tests; default TestGuide.instance

  @override
  State<DeviceTestScreen> createState() => _DeviceTestScreenState();
}

class _DeviceTestScreenState extends State<DeviceTestScreen> {
  final _note = TextEditingController();
  TestGuide get _guide => widget.guide ?? TestGuide.instance;
  bool get _finishedGuide => widget.afterGuide;
  bool _sending = false;
  String _message = '';

  Future<void> _send(String result) async {
    if (result == 'problem' && _note.text.trim().isEmpty) {
      setState(() => _message = 'Write what went wrong first.');
      return;
    }
    setState(() {
      _sending = true;
      _message = 'Sending…';
    });
    try {
      await widget.client.result(widget.test.id, result, _note.text.trim(), started: widget.started);
      _guide.resultSent(widget.test); // done: it leaves the card and the list at once (#322)
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      setState(() => _message = 'Not sent: $e');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.test;
    final style = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: Text(t.title)),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        if (_finishedGuide)
          Semantics(
              liveRegion: true,
              child: Text('You finished the steps. Did it work as expected?', style: style.titleMedium)),
        if (!_finishedGuide) ...[
          // Two ways to start (user feedback 11-29): silent (the bar shows each step and moves on by itself), or with
          // the steps spoken one at a time, also while walking.
          FilledButton.icon(
              onPressed: () async {
                final nav = Navigator.of(context);
                await _guide.start(t, widget.client, spoken: false);
                nav.popUntil((r) => r.isFirst);
              },
              icon: const Icon(Icons.play_arrow),
              label: const Text('Start work item')),
          const SizedBox(height: 8),
          OutlinedButton.icon(
              onPressed: () async {
                final nav = Navigator.of(context);
                await _guide.start(t, widget.client);
                nav.popUntil((r) => r.isFirst);
              },
              icon: const Icon(Icons.record_voice_over),
              label: const Text('Start work item with spoken steps')),
          const SizedBox(height: 12),
        ],
        if (t.why.isNotEmpty) Text('Why: ${t.why}', style: style.bodyLarge),
        Text('${t.effort.isEmpty ? '' : '${t.effort}. '}Where: ${t.places.map(placeName).join(', ')}${t.task != null ? ' · task #${t.task}' : ''}',
            style: style.bodySmall),
        const SizedBox(height: 12),
        Text('Steps', style: style.titleMedium),
        for (final (i, s) in t.steps.indexed)
          Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text('${i + 1}. $s', style: style.bodyLarge)),
        const SizedBox(height: 12),
        Text('Expected result', style: style.titleMedium),
        Text(t.expect, style: style.bodyLarge),
        if (t.lastNote.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('Your last note: ${t.lastNote}', style: style.bodySmall),
        ],
        const SizedBox(height: 16),
        TextField(
            controller: _note,
            minLines: 2,
            maxLines: 6,
            decoration: const InputDecoration(
                labelText: 'Note (what you saw)', helperText: 'Needed for Problem. Optional for the others.')),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          FilledButton.icon(
              onPressed: _sending ? null : () => _send('passed'),
              icon: const Icon(Icons.check),
              label: const Text('Passed')),
          FilledButton.icon(
              style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
              onPressed: _sending ? null : () => _send('problem'),
              icon: const Icon(Icons.error_outline),
              label: const Text('Problem')),
          OutlinedButton(onPressed: _sending ? null : () => _send('skipped'), child: const Text('Skip')),
        ]),
        Semantics(liveRegion: true, child: Text(_message)),
      ]),
    );
  }
}
