import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import 'sim.dart';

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

// The last log lines and errors of this run, sent with a report.
class ClientLog {
  static const maxLines = 200, maxErrors = 50;
  static final List<String> lines = [], errors = [];
  static bool _installed = false;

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
  const IssueReportException(this.message);
  final String message;
  @override
  String toString() => message;
}

class IssueReporter {
  IssueReporter({required this.baseUrl, required this.token, http.Client? client}) : _client = client ?? http.Client();

  // Set in main(): the map-updater URL (Config.mapperUrl) and the login's token.
  static IssueReporter? _instance;
  static IssueReporter get instance => _instance ?? (throw StateError('IssueReporter.instance is not set'));
  static set instance(IssueReporter r) => _instance = r;
  static IssueReporter? get maybe => _instance; // null in tests that do not set it
  // Says a text with the app's voice (set in main: the directions' speech queue); the form thanks the user with it.
  static void Function(String text) speak = (_) {};
  static const thanks = 'Thank you for submitting feedback.';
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

  // The report as the server takes it (mapper/issues.py).
  Map<String, dynamic> body(String text, {String source = 'app', Uint8List? screenshot, String? screenName}) => {
        'text': text,
        'source': source,
        'page': screenName ?? screen,
        'url': 'app:${screenName ?? screen}',
        'map_id': mapId,
        'version': version,
        'client': device(),
        'log': List<String>.of(ClientLog.lines),
        'errors': List<String>.of(ClientLog.errors),
        if (screenshot != null) 'screenshot': base64Encode(screenshot),
      };

  // Sends a report; returns its id. source: 'app' (the form) or 'voice' (voice feedback, #127).
  Future<String> send(String text, {String source = 'app', Uint8List? screenshot, String? screenName}) async {
    if (!available) throw const IssueReportException('No map-updater URL in Settings: the report cannot be sent');
    if (text.trim().isEmpty) throw const IssueReportException('Say what went wrong first');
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
              body: jsonEncode(body(text.trim(), source: source, screenshot: screenshot, screenName: screenName)))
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
      throw IssueReportException(r.statusCode == 429 ? 'Too many reports: wait a while' : 'Not sent: $why');
    }
    final id = (jsonDecode(r.body) as Map)['id'] as String;
    debugPrint('PF: issue report $id sent ($source, ${screenName ?? screen})');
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

// Opens the form: takes the screenshot of the screen under it first.
Future<void> openIssueReport(BuildContext context, {String? screenName}) async {
  final shot = await IssueReporter.screenshot();
  if (!context.mounted) return;
  await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => IssueReportScreen(screenshot: shot, screenName: screenName ?? (IssueReporter.ready ? IssueReporter.instance.screen : null))));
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

class IssueReportScreen extends StatefulWidget {
  const IssueReportScreen({super.key, this.screenshot, this.screenName, this.reporter});
  final Uint8List? screenshot;
  final String? screenName;
  final IssueReporter? reporter; // tests; default IssueReporter.instance

  @override
  State<IssueReportScreen> createState() => _IssueReportScreenState();
}

class _IssueReportScreenState extends State<IssueReportScreen> {
  final _text = TextEditingController();
  bool _withShot = true, _busy = false;
  String? _status, _sentId;
  bool _bad = false;

  IssueReporter? get _reporter => widget.reporter ?? (IssueReporter.ready ? IssueReporter.instance : null);

  // The status line is a live region: TalkBack reads each new status.
  void _say(String msg, {bool bad = false}) {
    setState(() {
      _status = msg;
      _bad = bad;
    });
  }

  Future<void> _send() async {
    final r = _reporter;
    if (r == null || !r.available) return _say('Set the map-updater URL in Settings first. The report was not sent.', bad: true);
    if (_text.text.trim().isEmpty) return _say('Write what went wrong first.', bad: true);
    setState(() => _busy = true);
    try {
      final id = await r.send(_text.text,
          screenshot: _withShot ? widget.screenshot : null, screenName: widget.screenName ?? r.screen);
      _sentId = id;
      _say('Thank you. Your report was sent.');
      // The form closes by itself and the app says thank you (user feedback 11-29).
      IssueReporter.speak(IssueReporter.thanks);
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text(IssueReporter.thanks)));
        Navigator.of(context).maybePop();
      }
    } on IssueReportException catch (e) {
      _say('$e', bad: true);
    } catch (e) {
      _say('Not sent: $e', bad: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shot = widget.screenshot;
    final small = Theme.of(context).textTheme.bodySmall;
    return Scaffold(
      appBar: AppBar(title: const Text('Report an issue')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        TextField(
          controller: _text,
          autofocus: true,
          minLines: 4,
          maxLines: 10,
          maxLength: 5000,
          enabled: _sentId == null,
          decoration: const InputDecoration(
              labelText: 'What went wrong? What did you expect?', border: OutlineInputBorder(), alignLabelWithHint: true),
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
        if (_sentId == null)
          FilledButton.icon(
              icon: const Icon(Icons.send),
              onPressed: _busy ? null : _send,
              label: Text(_busy ? 'Sending…' : 'Send report'))
        else
          FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
      ]),
    );
  }
}
