import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'device_tests.dart';

// The spoken test guide (task #236): the user picks a test in Settings > What to test and starts it. The guide then
// speaks the test, step by step, through the app's speech queue (the same voice as the directions, so it works with
// the screen off and while walking). A bar on top of every tab shows the step and has Repeat, Back, Next step and
// Stop buttons for TalkBack. After the last step it speaks the expected result and opens the result page. The start
// is sent to the map-updater, so each walk is matched to the test it was for.
class TestGuide extends ChangeNotifier {
  TestGuide._();
  static final instance = TestGuide._();
  static const cueKey = 'test_guide'; // the key of the guide's own spoken texts (observe ignores them)
  static const autoDelay = Duration(milliseconds: 1500); // after the step's event, before the next step is said
  Timer? _auto;

  // Set by the app: speaks a text (the Localize screen's speech queue), and shows the result page of a test.
  void Function(String text) say = (_) {};
  // A text that does not answer a button (the next step after the app saw a step done): it waits for what is being
  // said, for example 'Starting directions to ...' (task #283). Null: [say].
  void Function(String text)? sayQueued;
  void Function(DeviceTest test, String? started)? onFinished;
  // Says a question, then opens the speech dialog: what the user said, best first (empty: nothing heard). Throws
  // without speech recognition. Set by the app (the directions' voice); null: no voice result, the result page opens.
  Future<List<String>> Function(String question)? ask;
  DeviceTestsClient? _client;
  void Function()? onStarted; // e.g. go to the Localize tab, where the steps happen
  // Set by the app: true when what a step waits for is so already (localization runs from the app's start, so the
  // step 'localizing' is done before it is said). Such a step goes on by itself, as when its event comes.
  bool Function(String want)? isDone;

  DeviceTest? test;
  int step = 0; // index into test.steps
  String? started; // the server's start time (ISO), or null when the start could not be sent

  bool get active => test != null;
  int get count => test?.steps.length ?? 0;
  bool get last => step >= count - 1;

  static String intro(DeviceTest t) =>
      'Work item: ${t.title}. ${t.why.isEmpty ? '' : '${t.why} '}${t.effort.isEmpty ? '' : '${t.effort}. '}'
      '${t.steps.length} ${t.steps.length == 1 ? 'step' : 'steps'}. Expected result: ${t.expect}';

  static String stepText(DeviceTest t, int i) => 'Step ${i + 1} of ${t.steps.length}. ${t.steps[i]}';

  // A step the app can see done (#281 feedback): the guide goes on by itself; else the user taps Next step.
  static String stepPrompt(DeviceTest t, int i) =>
      stepText(t, i) +
      (t.doneOf(i) != null
          ? ' The next step starts by itself when you have done this.'
          : i == t.steps.length - 1
              ? ' This is the last step. Tap Done when you have finished it.'
              : ' Tap Next step when you have done this.');

  // An app event (Sim.event: every 'PF:EV' line). When it is what the current step waits for, the guide moves on.
  // A matcher is 'ev' or 'ev:prefix'; the prefix is compared, without case, with the event's text, name, label,
  // source or certain ('certain:true': the phone knows where it is). The guide's own spoken texts do not count.
  void observe(Map<String, dynamic> e) {
    final t = test;
    final want = t?.doneOf(step);
    if (t == null || want == null || e['key'] == cueKey) return;
    final i = want.indexOf(':');
    final ev = i < 0 ? want : want.substring(0, i);
    if (e['ev'] != ev) return;
    if (i >= 0) {
      final prefix = want.substring(i + 1).toLowerCase();
      final value = (e['text'] ?? e['name'] ?? e['label'] ?? e['source'] ?? e['certain'] ?? '').toString().toLowerCase();
      if (!value.startsWith(prefix)) return;
    }
    _advanceSoon(t);
  }

  void _advanceSoon(DeviceTest t) {
    final at = step;
    _auto?.cancel();
    _auto = Timer(autoDelay, () {
      if (identical(test, t) && step == at) next(queued: true);
    });
  }

  // The step just said waits for something that is so already: on by itself.
  void _skipIfDone() {
    final t = test, want = t?.doneOf(step);
    if (t != null && want != null && (isDone?.call(want) ?? false)) _advanceSoon(t);
  }

  static String allSteps(DeviceTest t) =>
      [intro(t), for (var i = 0; i < t.steps.length; i++) stepText(t, i)].join(' ');

  Future<void> start(DeviceTest t, DeviceTestsClient? client) async {
    test = t;
    step = 0;
    started = null;
    _client = client;
    notifyListeners();
    onStarted?.call();
    say('${intro(t)} ${t.steps.isEmpty ? '' : stepPrompt(t, 0)}');
    _skipIfDone();
    try {
      started = await client?.start(t.id);
    } catch (_) {
      // The guide works without the server; the result then has no start time.
    }
  }

  void repeat() {
    final t = test;
    if (t == null || t.steps.isEmpty) return;
    say(stepPrompt(t, step));
  }

  void next({bool queued = false}) {
    final t = test;
    if (t == null) return;
    if (last) {
      finish();
      return;
    }
    step++;
    notifyListeners();
    (queued ? sayQueued ?? say : say)(stepPrompt(t, step));
    _skipIfDone();
  }

  void back() {
    final t = test;
    if (t == null || step == 0) return;
    step--;
    notifyListeners();
    say(stepPrompt(t, step));
  }

  // After the last step: the guide asks for the result by voice (user feedback 11-29: saying 'passed' or 'failed'
  // ends the work item). Not understood, or no voice: the result page opens.
  Future<void> finish() async {
    final t = test;
    if (t == null) return;
    final s = started, client = _client;
    stop(silent: true);
    if (ask == null) {
      say('That was the last step. Expected result: ${t.expect} Now say if it worked as expected.');
      onFinished?.call(t, s);
      return;
    }
    final heard = await _askResult(t, 'That was the last step. Expected result: ${t.expect} Did it work? '
        'Say passed or failed, and what you saw.');
    if (heard == null || client == null || !await _send(client, t, heard.$1, heard.$2, s)) onFinished?.call(t, s);
  }

  // Ends the running work item with a result: the bar's Passed and Failed buttons (Failed asks what went wrong).
  Future<void> endWith(String result) async {
    final t = test;
    if (t == null) return;
    final s = started, client = _client;
    stop(silent: true);
    var note = '';
    if (result == 'problem') {
      final heard = await _askResult(t, 'What went wrong?', freeText: true);
      note = heard?.$2 ?? '';
    }
    if (client == null || !await _send(client, t, result, note, s)) onFinished?.call(t, s);
  }

  // (result, note) from the speech dialog: 'passed' / 'it worked' / 'yes' -> passed; 'failed' / 'problem' / 'no' ->
  // problem; 'skip' -> skipped. The whole phrase is the note. freeText: any phrase is the note of a problem.
  Future<(String, String)?> _askResult(DeviceTest t, String question, {bool freeText = false}) async {
    final a = ask;
    if (a == null) return null;
    List<String> said;
    try {
      said = await a(question);
    } catch (_) {
      return null;
    }
    final phrase = said.map((x) => x.trim()).where((x) => x.isNotEmpty).firstOrNull;
    if (phrase == null) return null;
    if (freeText) return ('problem', phrase);
    final r = resultOf(phrase);
    return r == null ? null : (r, phrase);
  }

  static String? resultOf(String phrase) {
    final p = ' ${phrase.toLowerCase().replaceAll(RegExp(r"[^a-z' ]"), ' ')} ';
    bool has(List<String> words) => words.any((w) => p.contains(' $w '));
    if (has(['skip', 'skipped', 'skipping'])) return 'skipped';
    if (has(['fail', 'failed', 'fails', 'problem', 'problems', 'no', "didn't", 'not', 'wrong', 'broken'])) return 'problem';
    if (has(['pass', 'passed', 'passes', 'yes', 'worked', 'works', 'ok', 'okay', 'good', 'fine'])) return 'passed';
    return null;
  }

  Future<bool> _send(DeviceTestsClient client, DeviceTest t, String result, String note, String? s) async {
    try {
      await client.result(t.id, result, note, started: s);
    } catch (_) {
      say('The result could not be sent. Please use the result page.');
      return false;
    }
    final word = result == 'passed' ? 'passed' : result == 'problem' ? 'failed' : 'skipped';
    say('Saved: $word. Thank you.');
    onResult?.call();
    return true;
  }

  void Function()? onResult; // a result was sent (the first screen's list loads again)

  void stop({bool silent = false}) {
    if (test == null) return;
    _auto?.cancel();
    if (!silent) say('Work item stopped.');
    test = null;
    step = 0;
    notifyListeners();
  }
}

// The bar on top of every tab while a test runs.
class TestGuideBar extends StatelessWidget {
  const TestGuideBar({super.key, this.guide});
  final TestGuide? guide; // tests; default TestGuide.instance

  @override
  Widget build(BuildContext context) {
    final g = guide ?? TestGuide.instance;
    return ListenableBuilder(
      listenable: g,
      builder: (context, _) {
        final t = g.test;
        if (t == null) return const SizedBox.shrink();
        final scheme = Theme.of(context).colorScheme;
        return Material(
          color: scheme.secondaryContainer,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Semantics(
                liveRegion: true,
                child: Text(
                    t.steps.isEmpty ? 'Work item: ${t.title}' : 'Work item: ${t.title}\n${TestGuide.stepText(t, g.step)}',
                    style: Theme.of(context).textTheme.bodyLarge),
              ),
              const SizedBox(height: 6),
              Wrap(spacing: 8, runSpacing: 8, children: [
                OutlinedButton(onPressed: g.repeat, child: const Text('Repeat')),
                OutlinedButton(onPressed: g.step == 0 ? null : g.back, child: const Text('Back')),
                FilledButton(onPressed: g.next, child: Text(g.last ? 'Done' : 'Next step')),
                // End at any step with a result (user feedback 11-29).
                OutlinedButton(onPressed: () => g.endWith('passed'), child: const Text('Passed')),
                OutlinedButton(onPressed: () => g.endWith('problem'), child: const Text('Failed')),
                TextButton(onPressed: g.stop, child: const Text('Stop work item')),
              ]),
            ]),
          ),
        );
      },
    );
  }
}

// The app's frame while a test runs: the bar above every page, below the status bar. The page under it gets no top
// padding then (the bar has taken the status bar's space). Without a running test, only the page.
class TestGuideFrame extends StatelessWidget {
  const TestGuideFrame({super.key, required this.child, this.guide});
  final Widget? child;
  final TestGuide? guide; // tests; default TestGuide.instance

  @override
  Widget build(BuildContext context) {
    final g = guide ?? TestGuide.instance;
    return ListenableBuilder(
      listenable: g,
      builder: (context, _) {
        final page = child ?? const SizedBox.shrink();
        if (!g.active) return page;
        return Column(children: [
          SafeArea(bottom: false, child: TestGuideBar(guide: g)),
          // The page is its own semantics container: a pushed route's barrier hides (BlockSemantics) what was
          // painted before it up to the next container, which would take the bar out of TalkBack's view.
          Expanded(
              child: Semantics(
                  container: true,
                  child: MediaQuery.removePadding(context: context, removeTop: true, child: page))),
        ]);
      },
    );
  }
}
