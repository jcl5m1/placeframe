import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'config.dart';
import 'sim.dart';
import 'voice_feedback.dart';
import 'region_block.dart';

// 'Report an issue' (task #126): a report goes to the map-updater (POST <mapperUrl>/issues, the same login as the
// rest of the app), which stores it for triage (insta360 mapper/issues.py) and tells the team. A report holds the
// text, the current screen, the map, an optional screenshot of the app, the app version and git commit, the device,
// and the last log lines and errors. People in a screenshot are blurred on the server before anyone other than the
// reporter and the admins sees it.
//
//   IssueReporter.instance.send(text, source: 'voice')   for voice feedback (#127); returns the report id
//   IssueReporter.instance.screen / mapId                what the app shows now (set by the screens)
//   ClientLog.install()                                  keeps the last debugPrint lines and errors (in main())
//   IssueReportScreen                                    the form (top bar button and Settings)
//   ReportOutbox.instance                                reports that could not be sent: kept, sent again later
//
// A kept report keeps what was true when the user made it (#342): its time (spoken_at), the app version, the map,
// the session id and the log lines and errors of that session. When the outbox sends it later, the report has these
// values, plus resent: true, resent_at and the version and session that sent it (sent_by_version, sent_by_session).
// Thus triage does not think that the installed build or its session made the report.

// The last log lines and errors of this run, sent with a report.
class ClientLog {
  static const maxLines = 200, maxErrors = 50;
  static final List<String> lines = [], errors = [];
  static bool _installed = false;
  // This run of the app: a report carries it (session_id), and a kept report keeps the one of its own run.
  static final String session = _newSession();

  static String _newSession() {
    final r = Random();
    final t = DateTime.now().toUtc().toIso8601String().replaceAll(RegExp(r'[^0-9]'), '').substring(0, 14);
    return '$t-${List.generate(6, (_) => r.nextInt(16).toRadixString(16)).join()}';
  }

  static String _stamp() => DateTime.now().toIso8601String().substring(11, 23);

  static void add(String? line) {
    if (line == null) return;
    lines.add('${_stamp()} ${line.length > 1000 ? line.substring(0, 1000) : line}');
    if (lines.length > maxLines) lines.removeAt(0);
  }

  static void error(String e) {
    final s = e.length > 1000 ? e.substring(0, 1000) : e;
    errors.add('${_stamp()} $s');
    if (errors.length > maxErrors) errors.removeAt(0);
    add('ERROR $s');
  }

  // Wraps debugPrint and the error handlers; the original behaviour stays.
  static void install() {
    if (_installed) return;
    _installed = true;
    final print = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      add(message);
      print(message, wrapWidth: wrapWidth);
    };
    final flutterError = FlutterError.onError;
    FlutterError.onError = (details) {
      error(details.exceptionAsString());
      flutterError?.call(details);
    };
    final platformError = ui.PlatformDispatcher.instance.onError;
    ui.PlatformDispatcher.instance.onError = (e, st) {
      error('$e');
      return platformError?.call(e, st) ?? false;
    };
  }
}

class IssueReportException implements Exception {
  const IssueReportException(this.message, {this.retryAfter, this.keep = true});
  final String message;
  final Duration? retryAfter; // the server's limit (429, Retry-After): send again after this
  final bool keep; // false: sending it again cannot help (an empty report)
  @override
  String toString() => message;
}

class IssueReporter {
  IssueReporter({required this.baseUrl, required this.token, http.Client? client}) : _client = client ?? newHttpClient();

  // Set in main(): the map-updater URL (Config.mapperUrl) and the login's token.
  static IssueReporter? _instance;
  static IssueReporter get instance => _instance ?? (throw StateError('IssueReporter.instance is not set'));
  static set instance(IssueReporter r) {
    _instance = r;
    ReportOutbox.instance.later(ReportOutbox.startDelay); // reports kept from an earlier run
  }
  static IssueReporter? get maybe => _instance; // null in tests that do not set it
  // Says a text with the app's voice (set in main: the directions' speech queue); the form thanks the user with it.
  static void Function(String text) speak = (_) {};
  static const thanks = 'Thank you for submitting feedback.';
  // Says [question], opens the speech dialog and returns what was said (set by the Speaker, lib/voice.dart); null in
  // tests and without the directions' voice. Used by the form (microphone first, #317) and by voice feedback.
  static Future<List<String>> Function(String question)? listen;
  static const question = 'What is the problem?';
  // The server takes one report per user per 30 s (mapper/issues.py): no report goes out before this.
  static DateTime notBefore = DateTime.fromMillisecondsSinceEpoch(0);
  static const gap = Duration(seconds: 31);
  static bool get ready => _instance != null && _instance!.available;

  // Builds can carry the git commit: --dart-define=PF_GIT_COMMIT=$(git rev-parse --short=8 HEAD).
  static const commit = String.fromEnvironment('PF_GIT_COMMIT');
  static const appVersion = '1.0.0+1'; // pubspec.yaml version
  // The app's screen, for screenshots (MaterialApp.builder wraps the app in a RepaintBoundary with this key).
  static final boundaryKey = GlobalKey(debugLabel: 'issue-report-screenshot');

  final String Function() baseUrl;
  final Future<String> Function() token;
  final http.Client _client;
  static const timeout = Duration(seconds: 30);
  static const maxScreenshotBytes = 4 << 20;

  String screen = 'Localize'; // the app screen now (tab, or the page on top)
  String? mapId; // the map the phone is localized in, or the selected map

  bool get available => baseUrl().isNotEmpty;

  static String get version => commit.isEmpty ? appVersion : '$appVersion ($commit)';

  static Map<String, String> device() => {
        'platform': Platform.operatingSystem,
        'os_version': Platform.operatingSystemVersion,
        'locale': Platform.localeName,
        'dart': Platform.version.split(' ').first,
      };

  // The report as the server takes it (mapper/issues.py). [kept]: a report kept on the phone and sent now by the
  // outbox: its own time, version, map, session and log go out, not those of this run (#342).
  Map<String, dynamic> body(String text,
      {String source = 'app', Uint8List? screenshot, String? screenName, PendingReport? kept}) {
    final now = DateTime.now().toUtc().toIso8601String();
    return {
      'text': text,
      'source': source,
      'page': screenName ?? screen,
      'url': 'app:${screenName ?? screen}',
      'client': device(),
      if (kept == null) ...{
        'map_id': mapId,
        'version': version,
        'session_id': ClientLog.session,
        'spoken_at': now,
        'log': List<String>.of(ClientLog.lines),
        'errors': List<String>.of(ClientLog.errors),
      } else ...{
        'map_id': kept.mapId,
        // Kept by a build before #342: its version is not known; never the version of this build.
        'version': kept.version ?? PendingReport.unknownVersion,
        'session_id': kept.session,
        'spoken_at': kept.at,
        'log': kept.log ?? const <String>[],
        'errors': kept.errors ?? const <String>[],
        'resent': true,
        'resent_at': now,
        'sent_by_version': version,
        'sent_by_session': ClientLog.session,
      },
      if (screenshot != null) 'screenshot': base64Encode(screenshot),
    };
  }

  // Sends a report; returns its id. source: 'app' (the form) or 'voice' (voice feedback, #127). [kept]: the outbox
  // sends a kept report (body).
  Future<String> send(String text,
      {String source = 'app', Uint8List? screenshot, String? screenName, PendingReport? kept}) async {
    if (!available) throw const IssueReportException('No map-updater URL in Settings: the report cannot be sent');
    // Empty, or only trigger words ('feedback'): no report (#338). keep: false, so the outbox drops such a kept report.
    if (VoiceFeedback.isEmptyReport(text)) throw const IssueReportException('Say what went wrong first', keep: false);
    if (screenshot != null && screenshot.length > maxScreenshotBytes) screenshot = null;
    final String t;
    try {
      t = await token();
    } catch (e) {
      throw IssueReportException('Not signed in: $e');
    }
    final http.Response r;
    try {
      r = await _client
          .post(Uri.parse('${baseUrl()}/issues'),
              headers: {'Authorization': 'Bearer $t', 'Content-Type': 'application/json'},
              body: jsonEncode(
                  body(text.trim(), source: source, screenshot: screenshot, screenName: screenName, kept: kept)))
          .timeout(timeout);
    } on TimeoutException {
      throw const IssueReportException('The server did not answer: the report was not sent');
    } on SocketException {
      throw const IssueReportException('No network: the report was not sent');
    }
    if (r.statusCode != 200) {
      String why = 'error ${r.statusCode}';
      try {
        why = (jsonDecode(r.body) as Map)['detail']?.toString() ?? why;
      } catch (_) {}
      if (r.statusCode == 429) {
        // The server's text says how long to wait ("Please wait 20 s, then send your report again.").
        final secs = int.tryParse(r.headers['retry-after'] ?? '') ?? gap.inSeconds;
        final wait = Duration(seconds: secs.clamp(1, 3600));
        notBefore = DateTime.now().add(wait);
        throw IssueReportException(why.startsWith('error ') ? 'Too many reports: wait $secs s' : why, retryAfter: wait);
      }
      throw IssueReportException('Not sent: $why');
    }
    notBefore = DateTime.now().add(gap);
    final id = (jsonDecode(r.body) as Map)['id'] as String;
    debugPrint('PF: issue report $id sent ($source, ${screenName ?? screen}${kept == null ? '' : ', kept from ${kept.at}'})');
    Sim.event({'ev': 'issue_sent', 'source': source});
    return id;
  }

  // A PNG of the app's screen now (without the camera picture: platform views are not in it); null if it fails.
  static Future<Uint8List?> screenshot() async {
    try {
      final b = boundaryKey.currentContext?.findRenderObject();
      if (b is! RenderRepaintBoundary) return null;
      final view = ui.PlatformDispatcher.instance.implicitView;
      final ratio = view == null ? 1.0 : (1080 / view.physicalSize.shortestSide).clamp(0.3, 1.0) * view.devicePixelRatio;
      final img = await b.toImage(pixelRatio: ratio);
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      return png?.buffer.asUint8List();
    } catch (e) {
      debugPrint('PF: no screenshot for the report: $e');
      return null;
    }
  }
}

// Opens the form: takes the screenshot of the screen under it first. With "Microphone first in Report an issue"
// (Config.feedbackMicFirst, #317) the form opens the microphone at once.
Future<void> openIssueReport(BuildContext context, {String? screenName}) async {
  final shot = await IssueReporter.screenshot();
  bool micFirst = false;
  try {
    micFirst = (await Config.load()).feedbackMicFirst && IssueReporter.listen != null;
  } catch (_) {}
  if (!context.mounted) return;
  await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => IssueReportScreen(
          screenshot: shot,
          micFirst: micFirst,
          screenName: screenName ?? (IssueReporter.ready ? IssueReporter.instance.screen : null))));
}

// The top bar button: an icon with a label for TalkBack.
class ReportIssueButton extends StatelessWidget {
  const ReportIssueButton({super.key, this.screenName});
  final String? screenName;

  @override
  Widget build(BuildContext context) => IconButton(
      icon: const Icon(Icons.feedback_outlined),
      tooltip: 'Report an issue',
      onPressed: () => openIssueReport(context, screenName: screenName));
}

// The form. With micFirst (#317): the app asks "What is the problem?", the speech dialog opens, and what was said is
// sent 5 s after the speech ends; in these 5 s, Edit stops the sending (the text can be changed, then Send report),
// and Cancel closes the form without sending. "Speak" adds more spoken text at any time.
class IssueReportScreen extends StatefulWidget {
  const IssueReportScreen(
      {super.key, this.screenshot, this.screenName, this.reporter, this.micFirst = false, this.listen, this.outbox});
  final Uint8List? screenshot;
  final String? screenName;
  final IssueReporter? reporter; // tests; default IssueReporter.instance
  final bool micFirst;
  final Future<List<String>> Function(String question)? listen; // tests; default IssueReporter.listen
  final ReportOutbox? outbox; // tests; default ReportOutbox.instance

  static const autoSendDelay = Duration(seconds: 5);

  @override
  State<IssueReportScreen> createState() => _IssueReportScreenState();
}

class _IssueReportScreenState extends State<IssueReportScreen> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  bool _withShot = true, _busy = false, _listening = false;
  String? _status, _sentId;
  bool _bad = false;
  Timer? _autoSend;

  IssueReporter? get _reporter => widget.reporter ?? (IssueReporter.ready ? IssueReporter.instance : null);
  Future<List<String>> Function(String question)? get _listen => widget.listen ?? IssueReporter.listen;
  ReportOutbox get _outbox => widget.outbox ?? ReportOutbox.instance;

  @override
  void initState() {
    super.initState();
    if (widget.micFirst && _listen != null) WidgetsBinding.instance.addPostFrameCallback((_) => _dictate());
  }

  // The status line is a live region: TalkBack reads each new status.
  void _say(String msg, {bool bad = false}) {
    if (!mounted) return;
    setState(() {
      _status = msg;
      _bad = bad;
    });
  }

  // Asks, listens, and puts what was said in the text field (after the text already there). With micFirst it is
  // then sent by itself after autoSendDelay.
  Future<void> _dictate({bool again = false}) async {
    final listen = _listen;
    if (listen == null || _listening || _sentId != null) return;
    _stopAutoSend();
    setState(() => _listening = true);
    _say('Listening. Say what went wrong.');
    List<String> said;
    try {
      said = await listen(IssueReporter.question);
    } catch (_) {
      said = const [];
      if (mounted) setState(() => _listening = false);
      return _say('Speech recognition is not available on this phone. Type the problem.', bad: true);
    }
    if (!mounted) return;
    setState(() => _listening = false);
    // 'feedback' alone is no report: the keyword is taken away (VoiceFeedback.extract). Only trigger words ('feedback
    // feedback', 'report'): the app asks one more time (#338); nothing heard: the normal timeout, nothing is sent.
    var heard = said.isEmpty ? '' : (VoiceFeedback.fromAlternatives(said) ?? said.first).trim();
    if (VoiceFeedback.isEmptyReport(heard)) heard = '';
    Sim.event({'ev': 'issue_form_heard', 'text': heard});
    if (heard.isEmpty && said.isNotEmpty && !again) {
      return _dictate(again: true);
    }
    if (heard.isEmpty) return _say('Nothing was heard, and nothing was sent. Type the problem, or tap Speak.');
    final before = _text.text.trim();
    _text.text = before.isEmpty ? heard : '$before $heard';
    if (!widget.micFirst) return _say('Heard: $heard');
    _say('Sending in ${IssueReportScreen.autoSendDelay.inSeconds} seconds: $heard. Tap Edit to change it, or Cancel.');
    _autoSend = Timer(IssueReportScreen.autoSendDelay, () {
      _autoSend = null;
      if (mounted) _send();
    });
    setState(() {});
  }

  void _stopAutoSend() {
    _autoSend?.cancel();
    _autoSend = null;
  }

  void _edit() {
    _stopAutoSend();
    _say('Not sent yet. Change the text, then tap Send report.');
    _focus.requestFocus();
  }

  void _cancel() {
    _stopAutoSend();
    Sim.event({'ev': 'issue_form_cancelled'});
    IssueReporter.speak('No report was sent.');
    Navigator.of(context).maybePop();
  }

  Future<void> _send() async {
    _stopAutoSend();
    final r = _reporter;
    if (r == null || !r.available) return _say('Set the map-updater URL in Settings first. The report was not sent.', bad: true);
    if (VoiceFeedback.isEmptyReport(_text.text)) return _say('Write what went wrong first.', bad: true);
    setState(() => _busy = true);
    final screen = widget.screenName ?? r.screen;
    final shot = _withShot ? widget.screenshot : null;
    try {
      final id = await r.send(_text.text, screenshot: shot, screenName: screen);
      _sentId = id;
      _say('Thank you. Your report was sent.');
      _closeWith(IssueReporter.thanks);
    } on IssueReportException catch (e) {
      if (!e.keep) return _say('$e', bad: true);
      final wait = e.retryAfter;
      await _keep(screen, shot, wait == null ? '$e.' : 'Too many reports now.', wait);
    } catch (e) {
      await _keep(screen, shot, 'Not sent: $e.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // Not sent now (no network, the server's limit of one report per 30 s, ...): kept on the phone and sent later.
  Future<void> _keep(String screen, Uint8List? shot, String why, [Duration? wait]) async {
    await _outbox.pending.add(_text.text.trim(), screen, source: 'app', screenshot: shot, mapId: _reporter?.mapId);
    _outbox.later();
    _sentId = 'kept';
    Sim.event({'ev': 'issue_kept', 'error': why});
    _say('$why The report is saved on the phone and will be sent by itself '
        '${wait == null ? 'later' : 'in ${wait.inSeconds} s'}.', bad: true);
    _closeWith(kept);
  }

  static const kept = 'Your report is saved on the phone and will be sent later.';

  // The form closes by itself and the app says why (user feedback 11-29).
  void _closeWith(String text) {
    IssueReporter.speak(text);
    if (mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));
      Navigator.of(context).maybePop();
    }
  }

  @override
  void dispose() {
    _stopAutoSend();
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shot = widget.screenshot;
    final small = Theme.of(context).textTheme.bodySmall;
    final waiting = _autoSend != null;
    final canSpeak = _listen != null && _sentId == null;
    return Scaffold(
      appBar: AppBar(title: const Text('Report an issue')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        TextField(
          controller: _text,
          focusNode: _focus,
          autofocus: !widget.micFirst, // with the microphone first, no keyboard under the speech dialog
          minLines: 4,
          maxLines: 10,
          maxLength: 5000,
          enabled: _sentId == null,
          onChanged: (_) {
            if (waiting) _edit(); // typing stops the sending by itself
          },
          decoration: const InputDecoration(
              labelText: 'What went wrong? What did you expect?', border: OutlineInputBorder(), alignLabelWithHint: true),
        ),
        if (canSpeak)
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
                icon: const Icon(Icons.mic),
                onPressed: _listening || _busy ? null : _dictate,
                label: Text(_listening ? 'Listening…' : 'Speak')),
          ),
        if (shot != null) ...[
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: _withShot,
            onChanged: _sentId == null ? (v) => setState(() => _withShot = v ?? false) : null,
            title: const Text('Include a screenshot of the screen'),
          ),
          if (_withShot)
            ExcludeSemantics(
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 220),
                    child: Image.memory(shot, fit: BoxFit.contain, alignment: Alignment.centerLeft))),
        ] else
          Text('No screenshot: the screen could not be captured.', style: small),
        const SizedBox(height: 8),
        Text(
            'The report also has the screen (${widget.screenName ?? _reporter?.screen ?? '-'}), the map, the app version, '
            'the phone, and the last ${ClientLog.lines.length} log lines. The screenshot stays private: people in it are '
            'blurred before anyone other than you and the admins sees it.',
            style: small),
        const SizedBox(height: 12),
        Semantics(
          liveRegion: true,
          child: Text(_status ?? '',
              style: TextStyle(color: _bad ? Theme.of(context).colorScheme.error : Theme.of(context).colorScheme.primary)),
        ),
        const SizedBox(height: 12),
        if (_sentId != null)
          FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close'))
        else if (waiting)
          Row(children: [
            Expanded(child: FilledButton(onPressed: _edit, child: const Text('Edit'))),
            const SizedBox(width: 12),
            Expanded(child: OutlinedButton(onPressed: _cancel, child: const Text('Cancel'))),
          ])
        else
          FilledButton.icon(
              icon: const Icon(Icons.send),
              onPressed: _busy || _listening ? null : _send,
              label: Text(_busy ? 'Sending…' : 'Send report')),
      ]),
    );
  }
}

// A report kept on the phone. It keeps the values of when the user made it (#342): at (UTC, sent as spoken_at), the
// app version, the map, the session id and the last log lines and errors of that session. Reports kept by a build
// before #342 have only text, screen, at, source and shot (version, log, ... null).
class PendingReport {
  const PendingReport(this.text, this.screen, this.at,
      {this.source = 'voice', this.shot, this.version, this.mapId, this.session, this.log, this.errors});
  final String text;
  final String? screen;
  final String at;
  final String source; // 'voice' or 'app' (the form)
  final String? shot; // the screenshot's file (form reports), or null
  final String? version; // IssueReporter.version when it was kept
  final String? mapId;
  final String? session; // ClientLog.session when it was kept
  final List<String>? log, errors; // the last lines of that session

  static const unknownVersion = 'unknown (kept by a build before #342)';
  // The log excerpt that a kept report keeps (in the app's preferences, so not all 200 lines of 1000 characters).
  static const logLines = 100, errorLines = 20, lineMax = 500;

  static List<String> excerpt(List<String> lines, int n) => [
        for (final l in lines.length > n ? lines.sublist(lines.length - n) : lines)
          l.length > lineMax ? l.substring(0, lineMax) : l,
      ];

  Map<String, dynamic> toJson() => {
        'text': text,
        'screen': screen,
        'at': at,
        'source': source,
        if (shot != null) 'shot': shot,
        if (version != null) 'version': version,
        if (mapId != null) 'map_id': mapId,
        if (session != null) 'session': session,
        if (log != null) 'log': log,
        if (errors != null) 'errors': errors,
      };

  static List<String>? _strings(Object? v) => v is List ? [for (final x in v) '$x'] : null;

  static PendingReport? fromJson(Map m) {
    if (m case {'text': final String t, 'at': final String at}) {
      return PendingReport(t, m['screen'] as String?, at,
          source: m['source'] as String? ?? 'voice',
          shot: m['shot'] as String?,
          version: m['version'] as String?,
          mapId: m['map_id'] as String?,
          session: m['session'] as String?,
          log: _strings(m['log']),
          errors: _strings(m['errors']));
    }
    return null;
  }

  Future<Uint8List?> screenshot() async {
    try {
      return shot == null ? null : await File(shot!).readAsBytes();
    } catch (_) {
      return null;
    }
  }
}

// Reports that could not be sent (voice feedback and the form), in the app's preferences; a form report's screenshot
// is a file in the app's support folder. Never an empty report.
class PendingReports {
  static const key = 'pf_pending_voice_reports';

  Future<List<PendingReport>> all() async {
    final raw = (await SharedPreferences.getInstance()).getStringList(key) ?? const [];
    return [
      for (final s in raw)
        if (jsonDecode(s) case final Map m)
          if (PendingReport.fromJson(m) case final PendingReport p) p,
    ];
  }

  // Keeps a report with the values of now: time, app version, map ([mapId], default the reporter's), session and log.
  Future<void> add(String text, String? screen, {String source = 'voice', Uint8List? screenshot, String? mapId}) async {
    if (VoiceFeedback.isEmptyReport(text)) return;
    final at = DateTime.now().toUtc().toIso8601String();
    String? shot;
    if (screenshot != null) {
      try {
        final dir = Directory('${(await getApplicationSupportDirectory()).path}/pending_reports');
        await dir.create(recursive: true);
        final f = File('${dir.path}/${at.replaceAll(RegExp(r'[^0-9]'), '')}.png');
        await f.writeAsBytes(screenshot);
        shot = f.path;
      } catch (_) {} // no folder (tests): kept without the screenshot
    }
    final prefs = await SharedPreferences.getInstance();
    final item = jsonEncode(PendingReport(text, screen, at,
            source: source,
            shot: shot,
            version: IssueReporter.version,
            mapId: mapId ?? IssueReporter.maybe?.mapId,
            session: ClientLog.session,
            log: PendingReport.excerpt(ClientLog.lines, PendingReport.logLines),
            errors: PendingReport.excerpt(ClientLog.errors, PendingReport.errorLines))
        .toJson());
    await prefs.setStringList(key, [...prefs.getStringList(key) ?? const [], item]);
  }

  Future<void> remove(PendingReport p) async {
    final prefs = await SharedPreferences.getInstance();
    final keep = (prefs.getStringList(key) ?? const []).where((s) {
      final m = jsonDecode(s) as Map;
      return !(m['text'] == p.text && m['at'] == p.at);
    }).toList();
    await prefs.setStringList(key, keep);
    if (p.shot != null) {
      try {
        await File(p.shot!).delete();
      } catch (_) {}
    }
  }
}

// Sends the kept reports again (#317): oldest first and one at a time, never before the server allows the next report
// (IssueReporter.notBefore: one per 30 s, and its Retry-After). It starts 15 s after the app starts and again after
// each report; after other failures (no network) it tries every 2 minutes while reports are kept.
class ReportOutbox {
  ReportOutbox({PendingReports? pending, IssueReporter? Function()? reporter})
      : pending = pending ?? PendingReports(),
        _reporter = reporter ?? (() => IssueReporter.maybe);

  static final instance = ReportOutbox();
  static const startDelay = Duration(seconds: 15), retryDelay = Duration(minutes: 2);

  final PendingReports pending;
  final IssueReporter? Function() _reporter;
  Timer? _timer;
  bool _busy = false;
  bool get scheduled => _timer != null;

  // Sends the next kept report when the server allows it, or after [delay].
  void later([Duration? delay]) {
    final wait = IssueReporter.notBefore.difference(DateTime.now());
    final d = delay == null || wait > delay ? (wait.isNegative ? Duration.zero : wait) : delay;
    _timer?.cancel();
    _timer = Timer(d, () {
      _timer = null;
      unawaited(flush());
    });
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
  }

  // Sends one kept report (if the server allows it now); true when one was sent. Plans the next try.
  Future<bool> flush() async {
    if (_busy) return false;
    final r = _reporter();
    if (r == null || !r.available) return false;
    if (IssueReporter.notBefore.isAfter(DateTime.now())) {
      later();
      return false;
    }
    _busy = true;
    try {
      final all = await pending.all();
      for (final p in all) {
        try {
          final id = await r.send(p.text,
              source: p.source, screenName: p.screen, screenshot: await p.screenshot(), kept: p);
          Sim.event({'ev': 'pending_report_sent', 'id': id, 'source': p.source, 'spoken_at': p.at});
          await pending.remove(p);
          if (all.length > 1) later(); // the next one when the server allows it
          return true;
        } on IssueReportException catch (e) {
          if (!e.keep) {
            await pending.remove(p);
            continue;
          }
          later(e.retryAfter ?? retryDelay);
          return false;
        } catch (_) {
          later(retryDelay);
          return false;
        }
      }
      return false;
    } finally {
      _busy = false;
    }
  }
}
