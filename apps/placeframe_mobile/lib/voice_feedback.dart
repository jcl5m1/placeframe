import 'issue_report.dart';
import 'sim.dart';

// Voice feedback (task #127): in any voice input of the app (Speak a destination, Points by voice, renaming a point),
// a phrase with the keyword 'feedback' or 'report an issue' is not a destination or a name. What follows the
// keyword goes out as an issue report (IssueReporter, source 'voice'), and the app thanks the user out loud. With
// nothing after the keyword ('feedback', 'I have feedback'), the app asks "What is the problem?" and sends the answer;
// it never sends an empty report (#317). A report that cannot be sent is kept on the phone and sent later
// (ReportOutbox, lib/issue_report.dart).
class VoiceFeedback {
  VoiceFeedback(
      {required this.say,
      IssueReporter? Function()? reporter,
      PendingReports? pending,
      Future<List<String>> Function(String question)? ask,
      ReportOutbox? outbox})
      : _reporter = reporter ?? (() => IssueReporter.maybe),
        _ask = ask, // ignore: prefer_initializing_formals
        pending = pending ?? outbox?.pending ?? PendingReports(),
        _outbox = outbox;

  static const thanks = 'Thank you for giving feedback to help us improve.';
  static const notSent = 'Your feedback could not be sent now. It is saved on the phone and will be sent later.';
  static const question = IssueReporter.question;
  static const nothing = 'No feedback was sent.';

  // 'feedback' (also 'feed back', 'feed-back': recognizers write it apart), 'report issue', 'report an issue',
  // 'reporting a problem', 'report a bug'.
  static final _keyword = RegExp(r'\b(?:feed[\s-]?back|report(?:ing)?\s+(?:an?\s+)?(?:issue|problem|bug))\b',
      caseSensitive: false);
  static final _lead = RegExp(r'^[\s,.:;!-]*(?:(?:is|that|about|on|for)\b[\s,:]*)?', caseSensitive: false);
  // Words before the keyword that say nothing about the problem ('I want to give feedback').
  static final _filler = RegExp(
      r"\b(?:i'd|i'm|i've|i|we|have|has|got|a|an|some|my|more|give|giving|send|sending|leave|here's|here|is|there's|there|"
      r"want|wanna|to|would|like|let|me|can|could|you|please|um|uh|ok|okay|so|and|new|quick|just|another)\b|[\s,.:;!?-]",
      caseSensitive: false);

  // The report text when [phrase] is feedback, else null. Empty: the keyword only, the app must ask for the text.
  static String? extract(String phrase) {
    final m = _keyword.firstMatch(phrase);
    if (m == null) return null;
    final rest = phrase.substring(m.end).replaceFirst(_lead, '').trim();
    if (rest.isNotEmpty) return rest;
    final before = phrase.substring(0, m.start);
    return before.replaceAll(_filler, '').isEmpty ? '' : phrase.trim();
  }

  // The first of the recognizer's alternatives that is feedback with a text (else '' when one is the keyword only).
  static String? fromAlternatives(List<String> said) {
    String? found;
    for (final s in said) {
      final text = extract(s);
      if (text != null && text.isNotEmpty) return text;
      found ??= text;
    }
    return found;
  }

  final void Function(String text) say;
  final IssueReporter? Function() _reporter;
  final Future<List<String>> Function(String question)? _ask;
  final PendingReports pending;
  final ReportOutbox? _outbox;
  ReportOutbox get outbox => _outbox ?? ReportOutbox.instance;

  Future<void> handle(String text) async {
    if (text.trim().isEmpty) {
      final answer = await _askText();
      if (answer == null) {
        Sim.event({'ev': 'voice_feedback_empty'});
        say(nothing);
        return;
      }
      text = answer;
    }
    final reporter = _reporter();
    final screen = reporter?.screen;
    Sim.event({'ev': 'voice_feedback', 'text': text, 'screen': screen});
    try {
      if (reporter == null || !reporter.available) {
        throw const IssueReportException('No map-updater URL in Settings');
      }
      // The new report first (the user waits for the answer); the kept ones follow, one at a time (the server takes
      // one report per 30 s).
      final id = await reporter.send(text, source: 'voice', screenName: screen);
      Sim.event({'ev': 'voice_feedback_sent', 'id': id});
      say(thanks);
    } on IssueReportException catch (e) {
      if (!e.keep) return say(nothing);
      await pending.add(text, screen);
      Sim.event({'ev': 'voice_feedback_kept', 'error': e.toString()});
      say(notSent);
    } on Exception catch (e) {
      await pending.add(text, screen);
      Sim.event({'ev': 'voice_feedback_kept', 'error': e.toString()});
      say(notSent);
    }
    if ((await pending.all()).isNotEmpty) outbox.later();
  }

  // "What is the problem?" and the answer; null when nothing (or only the keyword again) was said.
  Future<String?> _askText() async {
    final ask = _ask ?? IssueReporter.listen;
    if (ask == null) return null;
    Sim.event({'ev': 'voice_feedback_ask'});
    List<String> said;
    try {
      said = await ask(question);
    } catch (_) {
      return null;
    }
    if (said.isEmpty) return null;
    final text = (fromAlternatives(said) ?? said.first).trim();
    return text.isEmpty ? null : text;
  }
}
