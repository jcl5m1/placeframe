import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'issue_report.dart';
import 'sim.dart';

// Voice feedback (task #127): in any voice input of the app (Speak a destination, Points by voice, renaming a point),
// a phrase with the keyword 'feedback' or 'report an issue' is not a destination or a name. What follows the
// keyword (or, with nothing after it, the whole phrase) goes out as an issue report (IssueReporter, source 'voice'),
// and the app thanks the user out loud. A report that cannot be sent is kept on the phone and sent with the next one.
class VoiceFeedback {
  VoiceFeedback({required this.say, IssueReporter? Function()? reporter, PendingReports? pending})
      : _reporter = reporter ?? (() => IssueReporter.maybe),
        pending = pending ?? PendingReports();

  static const thanks = 'Thank you for giving feedback to help us improve.';
  static const notSent = 'Your feedback could not be sent now. It is saved on the phone and will be sent later.';

  // 'feedback' (also 'feed back', 'feed-back': recognizers write it apart), 'report issue', 'report an issue',
  // 'reporting a problem', 'report a bug'.
  static final _keyword = RegExp(r'\b(?:feed[\s-]?back|report(?:ing)?\s+(?:an?\s+)?(?:issue|problem|bug))\b',
      caseSensitive: false);
  static final _lead = RegExp(r'^[\s,.:;!-]*(?:(?:is|that|about|on|for)\b[\s,:]*)?', caseSensitive: false);

  // The report text when [phrase] is feedback, else null.
  static String? extract(String phrase) {
    final m = _keyword.firstMatch(phrase);
    if (m == null) return null;
    final rest = phrase.substring(m.end).replaceFirst(_lead, '').trim();
    return rest.isEmpty ? phrase.trim() : rest;
  }

  // The first of the recognizer's alternatives that is feedback.
  static String? fromAlternatives(List<String> said) {
    for (final s in said) {
      final text = extract(s);
      if (text != null) return text;
    }
    return null;
  }

  final void Function(String text) say;
  final IssueReporter? Function() _reporter;
  final PendingReports pending;

  Future<void> handle(String text) async {
    final reporter = _reporter();
    final screen = reporter?.screen;
    Sim.event({'ev': 'voice_feedback', 'text': text, 'screen': screen});
    try {
      if (reporter == null || !reporter.available) {
        throw const IssueReportException('No map-updater URL in Settings');
      }
      await sendPending(reporter);
      final id = await reporter.send(text, source: 'voice', screenName: screen);
      Sim.event({'ev': 'voice_feedback_sent', 'id': id});
      say(thanks);
    } on Exception catch (e) {
      await pending.add(text, screen);
      Sim.event({'ev': 'voice_feedback_kept', 'error': e.toString()});
      say(notSent);
    }
  }

  // Sends the kept reports, oldest first; stops at the first that fails (it stays kept). Throws that failure.
  Future<void> sendPending([IssueReporter? reporter]) async {
    final r = reporter ?? _reporter();
    if (r == null || !r.available) return;
    for (final p in await pending.all()) {
      await r.send(p.text, source: 'voice', screenName: p.screen);
      await pending.remove(p);
    }
  }
}

class PendingReport {
  const PendingReport(this.text, this.screen, this.at);
  final String text;
  final String? screen;
  final String at;
  Map<String, dynamic> toJson() => {'text': text, 'screen': screen, 'at': at};
}

// Voice reports that could not be sent, in the app's preferences.
class PendingReports {
  static const key = 'pf_pending_voice_reports';

  Future<List<PendingReport>> all() async {
    final raw = (await SharedPreferences.getInstance()).getStringList(key) ?? const [];
    return [
      for (final s in raw)
        if (jsonDecode(s) case {'text': final String t, 'at': final String at} && final Map m)
          PendingReport(t, m['screen'] as String?, at),
    ];
  }

  Future<void> add(String text, String? screen) async {
    final prefs = await SharedPreferences.getInstance();
    final item = jsonEncode(PendingReport(text, screen, DateTime.now().toUtc().toIso8601String()).toJson());
    await prefs.setStringList(key, [...prefs.getStringList(key) ?? const [], item]);
  }

  Future<void> remove(PendingReport p) async {
    final prefs = await SharedPreferences.getInstance();
    final keep = (prefs.getStringList(key) ?? const []).where((s) {
      final m = jsonDecode(s) as Map;
      return !(m['text'] == p.text && m['at'] == p.at);
    }).toList();
    await prefs.setStringList(key, keep);
  }
}
