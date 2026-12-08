// The consent confirmations of the app (work item #611, user 12-07):
// - Terms and Privacy, and age 18 or older: one time after the first sign-in, and again when the Terms version
//   changes (TermsScreen). No "Always" option: it is one time for each Terms version.
// - Navigation safety: one time each calendar day (phone's local time), before the first directions of that day.
// - Upload consent: one time each calendar day, before the first upload of that day.
// - The two daily confirmations have a third button "Always accept, do not ask again" (owner 12-07). It is a
//   separate button, never pre-selected. Settings turns it off again. When the text of a confirmation changes (a new
//   text version below, for example after a Terms change), the confirmation is asked again, with the Always button.
// - The first-use notice of cloud voice is in lib/voice_llm.dart (VoiceNotice); ConsentStore records it too.
// - The Insta360 SDK (#516, licence clause 16, decision L2): one time, before the first Wi-Fi import from an Insta360
//   camera, the dialog Insta360SdkConsent ("Agree" / "Not now"). The SDK starts only after Agree. The native side
//   keeps this consent for the phone (Insta360Consent.kt) and refuses to start the SDK without it. Settings can
//   withdraw it. Both go to the server for the audit: kind insta360_sdk (Agree) and insta360_sdk_off (withdrawn).
//
// Each acceptance is kept on the phone (so a day's confirmation is not asked twice, also offline) and sent to the
// Placeframe API (POST /consents) for the audit: kind, Terms version, text version, time, local day, app version.
// Records that could not be sent wait on the phone and go with the next record or the next app start.
//
// The dialogs are for blind users first: full screen, the title is a header and the first thing TalkBack and
// VoiceOver read, buttons of at least 64 dp, no time limit. Without a screen reader the app's voice says the text and
// then listens for "I understand" or "Cancel" (the buttons work too).
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

// The version of the Terms of Service and the Privacy Policy that the app asks the user to accept. A new version
// asks for the acceptance again.
const termsVersion = '2026-12-07';
const termsUrl = 'https://placeframe.lgitech.net/terms';
const privacyUrl = 'https://placeframe.lgitech.net/privacy';

enum ConsentKind {
  terms('terms', '2026-12-07'),
  navigationSafety('navigation_safety', '2026-12-07'),
  upload('upload', '2026-12-07'),
  cloudVoiceNotice('cloud_voice_notice', '2026-12-07'),
  // The same text version as Insta360SdkConsent.textVersion.
  insta360Sdk('insta360_sdk', Insta360SdkConsent.textVersion);

  const ConsentKind(this.id, this.textVersion);
  // The kind on the server.
  final String id;
  // A new text version asks again (also when Always was chosen).
  final String textVersion;
}

// What the user chose in a daily confirmation.
enum ConsentAnswer { accept, always, cancel }

// ------------------------------------------------------------------------------------------------- the store

// The acceptances on the phone, for each account, and the queue of records for the server.
class ConsentStore {
  ConsentStore(this._prefs, {required this.user, this.send, DateTime Function()? now, this.appVersion = ''})
      : _now = now ?? DateTime.now;

  static ConsentStore? instance;

  final SharedPreferences _prefs;
  // The signed-in account (the records and the local state are for each account).
  final String Function() user;
  // Sends one record to the server; throws when it is not sent.
  Future<void> Function(Map<String, dynamic> record)? send;
  final DateTime Function() _now;
  final String appVersion;

  static const _pendingKey = 'consent.pending';
  static const maxPending = 200;

  String get _account => user().isEmpty ? '-' : user();
  String _key(ConsentKind k, String what) => 'consent.$_account.${k.id}.$what';

  // The phone's calendar day (local time), as 2026-12-07.
  String get today => localDay(_now());
  static String localDay(DateTime t) {
    final l = t.toLocal();
    return '${l.year.toString().padLeft(4, '0')}-${l.month.toString().padLeft(2, '0')}-${l.day.toString().padLeft(2, '0')}';
  }

  // ---- Terms and age

  bool get termsAccepted => _prefs.getString(_key(ConsentKind.terms, 'version')) == termsVersion;

  // An older Terms version was accepted: the Terms screen says that they changed.
  bool get termsChanged {
    final v = _prefs.getString(_key(ConsentKind.terms, 'version'));
    return v != null && v != termsVersion;
  }

  Future<void> acceptTerms() async {
    await _prefs.setString(_key(ConsentKind.terms, 'version'), termsVersion);
    await _record(ConsentKind.terms, 'terms', {'age_confirmed': true});
  }

  // ---- the daily confirmations

  // Always accept is on for [k] with the text of now.
  bool always(ConsentKind k) => _prefs.getString(_key(k, 'always')) == k.textVersion;

  // Always accept was on for an older text of [k]: the next confirmation says that the text changed.
  bool alwaysForOlderText(ConsentKind k) {
    final v = _prefs.getString(_key(k, 'always'));
    return v != null && v != k.textVersion;
  }

  // Accepted today, with the text of now.
  bool acceptedToday(ConsentKind k) => _prefs.getString(_key(k, 'day')) == '$today ${k.textVersion}';

  bool needed(ConsentKind k) => !always(k) && !acceptedToday(k);

  Future<void> accept(ConsentKind k, {bool always = false, Map<String, dynamic> details = const {}}) async {
    await _prefs.setString(_key(k, 'day'), '$today ${k.textVersion}');
    if (always) await _prefs.setString(_key(k, 'always'), k.textVersion);
    await _record(k, always ? '${k.id}_always' : k.id, details);
  }

  // Settings: Always accept off. The confirmation comes again from the next time (not today again when it was
  // accepted today).
  Future<void> turnOffAlways(ConsentKind k) async {
    if (_prefs.getString(_key(k, 'always')) == null) return;
    await _prefs.remove(_key(k, 'always'));
    await _record(k, '${k.id}_always_off', const {});
  }

  // ---- the cloud voice notice (said by VoiceNotice in lib/voice_llm.dart)

  Future<void> cloudVoiceNoticeGiven() => _record(ConsentKind.cloudVoiceNotice, ConsentKind.cloudVoiceNotice.id, const {});

  // ---- the Insta360 SDK (#516): [given] true: Agree in the dialog (insta360_sdk); false: withdrawn in Settings
  // (insta360_sdk_off). The native side keeps the state; this is only the record for the audit.

  Future<void> insta360Sdk(bool given) =>
      _record(ConsentKind.insta360Sdk, given ? ConsentKind.insta360Sdk.id : '${ConsentKind.insta360Sdk.id}_off', const {});

  // ---- the records for the server

  List<Map<String, dynamic>> get pending => [
        for (final s in _prefs.getStringList(_pendingKey) ?? const <String>[]) jsonDecode(s) as Map<String, dynamic>
      ];

  Future<void> _record(ConsentKind k, String kind, Map<String, dynamic> details) async {
    final t = _now();
    final record = <String, dynamic>{
      'id': _uuid4(),
      'kind': kind,
      'terms_version': termsVersion,
      'text_version': k.textVersion,
      'accepted_at': t.toUtc().toIso8601String(),
      'local_day': localDay(t),
      'app_version': appVersion,
      'account': user(),
      ...details,
    };
    final list = [..._prefs.getStringList(_pendingKey) ?? const <String>[], jsonEncode(record)];
    // A phone that is offline for a long time keeps the newest records.
    await _prefs.setStringList(_pendingKey, list.length > maxPending ? list.sublist(list.length - maxPending) : list);
    unawaited(flush());
  }

  Future<void>? _flushing;

  // Sends the waiting records of the signed-in account, oldest first; stops at the first one that is not sent.
  // A record that is added while a flush runs is sent by the same flush (the list is read again at the end).
  Future<void> flush() => _flushing ??= _flush().whenComplete(() => _flushing = null);

  Future<void> _flush() async {
    final s = send;
    if (s == null) return;
    while (true) {
      final mine = [
        for (final raw in _prefs.getStringList(_pendingKey) ?? const <String>[])
          // Another account's records are sent when that account signs in again.
          if ((jsonDecode(raw) as Map<String, dynamic>)['account'] == user()) raw
      ];
      if (mine.isEmpty) return;
      for (final raw in mine) {
        try {
          await s(Map.of(jsonDecode(raw) as Map<String, dynamic>)..remove('account'));
        } catch (_) {
          return;
        }
        final now = [..._prefs.getStringList(_pendingKey) ?? const <String>[]]..remove(raw);
        await _prefs.setStringList(_pendingKey, now);
      }
    }
  }

  static final _random = Random.secure();
  static String _uuid4() {
    final b = List<int>.generate(16, (_) => _random.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }
}

// ------------------------------------------------------------------------------------------------- the texts

class ConsentText {
  static const navigationTitle = 'Before you get directions';
  static const navigationLines = [
    'Placeframe is an aid. It is not a safety device.',
    'Your position and the directions can be wrong or late.',
    'Maps can be old. Doors, stairs, furniture and people change. Placeframe does not find all obstacles and dangers.',
    'Always use your cane, your guide dog, or your orientation and mobility skills. Do not depend on Placeframe alone.',
    'Do not use Placeframe in an emergency. Call your local emergency number.',
  ];

  static const uploadTitle = 'Before you upload';
  static const uploadLines = [
    'You have the consent of the owner of the place, and of the people who are in the recording.',
    'You obey the local laws about recording.',
    'You did not record in restrooms, changing rooms or medical rooms. You did not record in schools or childcare '
        'places without permission, in places where recording is not allowed, or on private property without '
        'permission.',
    'Contributed recordings become part of shared maps. Data made from them may not be removable later.',
  ];
  static const wifiOnly = 'The app uploads only on Wi-Fi.';
  static const mobileDataToo = 'This upload can also use mobile data.';

  // The contribute switch of this upload: the account's default (the profile page changes it).
  static String contribute(bool? on) => switch (on) {
        true => 'Contribute switch: on. These recordings go to the shared public maps.',
        false => 'Contribute switch: off. These recordings stay private.',
        null => 'Contribute switch: not known now. Your profile page shows it.',
      };

  static const textChanged = 'This text changed. Please read it and confirm again.';
  static const accept = 'I understand';
  static const cancel = 'Cancel';
  static const always = 'Always accept, do not ask again';
  static const voicePrompt = 'Say: I understand. Or say: cancel.';
  static const navigationCancelled = 'Directions not started.';
  static const uploadCancelled = 'Upload not started.';
}

// The answer in the words the user said; null when it is not clear ("I do not understand" is not an acceptance).
ConsentAnswer? parseConsentAnswer(List<String> said, {bool allowAlways = true}) {
  for (final raw in said) {
    final s = ' ${raw.toLowerCase().replaceAll(RegExp(r"[^a-z' ]"), ' ')} ';
    if (RegExp(r'\bnot now\b').hasMatch(s)) return ConsentAnswer.cancel; // the button "Not now"
    if (RegExp(r"\b(not|don't|dont|do not)\b").hasMatch(s) && !RegExp(r'\b(cancel|stop)\b').hasMatch(s)) continue;
    if (RegExp(r'\b(cancel|no|stop|not now|back)\b').hasMatch(s)) return ConsentAnswer.cancel;
    if (RegExp(r'\balways\b').hasMatch(s)) return allowAlways ? ConsentAnswer.always : null;
    if (RegExp(r'\b(understand|understood|accept|agree|yes|ok|okay|confirm)\b').hasMatch(s)) return ConsentAnswer.accept;
  }
  return null;
}

// ------------------------------------------------------------------------------------------------- the gate

// The checks before an action. say: the app's voice; ask: says a question and returns the words heard (null without
// speech recognition). Both are used only when no screen reader is on (a screen reader reads the dialog itself).
class ConsentGate {
  ConsentGate({required this.store, this.say, this.ask, this.contributeDefault});

  static ConsentGate? instance;

  final ConsentStore store;
  void Function(String text)? say;
  Future<List<String>?> Function(String question)? ask;
  // The account's contribute default (GET {map-updater}/quota): true, false, or null when not known.
  Future<bool?> Function()? contributeDefault;

  // Before directions. True: go on.
  Future<bool> navigationSafety(BuildContext context) async {
    const k = ConsentKind.navigationSafety;
    if (!store.needed(k)) return true;
    final answer = await showConsentDialog(context,
        title: ConsentText.navigationTitle,
        lines: [if (store.alwaysForOlderText(k)) ConsentText.textChanged, ...ConsentText.navigationLines],
        say: say,
        ask: ask);
    if (answer == ConsentAnswer.cancel) {
      say?.call(ConsentText.navigationCancelled);
      return false;
    }
    await store.accept(k, always: answer == ConsentAnswer.always);
    return true;
  }

  // Before an upload. [wifiOnly]: the upload waits for Wi-Fi. True: go on.
  Future<bool> upload(BuildContext context, {bool wifiOnly = true}) async {
    const k = ConsentKind.upload;
    if (!store.needed(k)) return true;
    bool? contribute;
    try {
      contribute = await contributeDefault?.call().timeout(const Duration(seconds: 5));
    } catch (_) {}
    if (!context.mounted) return false;
    final answer = await showConsentDialog(context,
        title: ConsentText.uploadTitle,
        lines: [
          if (store.alwaysForOlderText(k)) ConsentText.textChanged,
          ...ConsentText.uploadLines,
          wifiOnly ? ConsentText.wifiOnly : ConsentText.mobileDataToo,
        ],
        status: ConsentText.contribute(contribute),
        say: say,
        ask: ask);
    if (answer == ConsentAnswer.cancel) {
      say?.call(ConsentText.uploadCancelled);
      return false;
    }
    await store.accept(k,
        always: answer == ConsentAnswer.always, details: {'contribute': contribute, 'wifi_only': wifiOnly});
    return true;
  }
}

// ------------------------------------------------------------------------------------------------- the dialog

// A full-screen confirmation: title, the lines, an optional status line (the contribute switch), and the buttons
// I understand, Cancel and (when [allowAlways]) Always accept. Back = Cancel.
// [acceptLabel], [cancelLabel], [voicePrompt]: other button texts (the Insta360 SDK dialog: Agree, Not now). [links]:
// buttons that open web pages (label, address) with [openLink].
Future<ConsentAnswer> showConsentDialog(BuildContext context,
    {required String title,
    required List<String> lines,
    String? status,
    bool allowAlways = true,
    String acceptLabel = ConsentText.accept,
    String cancelLabel = ConsentText.cancel,
    String voicePrompt = ConsentText.voicePrompt,
    List<(String, String)> links = const [],
    Future<bool> Function(String url)? openLink,
    void Function(String text)? say,
    Future<List<String>?> Function(String question)? ask}) async {
  final answer = await showDialog<ConsentAnswer>(
      context: context,
      barrierDismissible: false,
      useSafeArea: false,
      builder: (_) => ConsentDialog(
          title: title,
          lines: lines,
          status: status,
          allowAlways: allowAlways,
          acceptLabel: acceptLabel,
          cancelLabel: cancelLabel,
          voicePrompt: voicePrompt,
          links: links,
          openLink: openLink,
          say: say,
          ask: ask));
  return answer ?? ConsentAnswer.cancel;
}

class ConsentDialog extends StatefulWidget {
  const ConsentDialog(
      {super.key,
      required this.title,
      required this.lines,
      this.status,
      this.allowAlways = true,
      this.acceptLabel = ConsentText.accept,
      this.cancelLabel = ConsentText.cancel,
      this.voicePrompt = ConsentText.voicePrompt,
      this.links = const [],
      this.openLink,
      this.say,
      this.ask});
  final String title;
  final List<String> lines;
  final String? status;
  final bool allowAlways;
  final String acceptLabel, cancelLabel, voicePrompt;
  final List<(String, String)> links; // (button text, web address)
  final Future<bool> Function(String url)? openLink;
  final void Function(String text)? say;
  final Future<List<String>?> Function(String question)? ask;

  @override
  State<ConsentDialog> createState() => _ConsentDialogState();
}

class _ConsentDialogState extends State<ConsentDialog> {
  bool _started = false;
  String? _note;

  // Opens a link; when the phone cannot, copies the address.
  Future<void> _open(String url) async {
    final opened = await (widget.openLink?.call(url) ?? Future.value(false)).catchError((_) => false);
    if (opened) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (mounted) setState(() => _note = 'The address is copied: $url');
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    // A screen reader reads the dialog; the app's voice would speak over it.
    if (MediaQuery.maybeOf(context)?.accessibleNavigation ?? false) return;
    unawaited(_voice());
  }

  String get _spoken => [widget.title, ...widget.lines, ?widget.status].join(' ');

  Future<void> _voice() async {
    final ask = widget.ask;
    if (ask == null) {
      widget.say?.call('$_spoken ${_buttonsLine()}');
      return;
    }
    var question = '$_spoken ${widget.voicePrompt}';
    for (var i = 0; i < 2 && mounted; i++) {
      final said = await ask(question);
      if (!mounted || said == null) return; // no speech recognition: the buttons
      final a = parseConsentAnswer(said, allowAlways: widget.allowAlways);
      if (a != null) {
        _close(a);
        return;
      }
      question = widget.voicePrompt;
    }
    // Not clear two times: the dialog stays open (no time limit), the buttons answer.
  }

  String _buttonsLine() => 'Buttons: ${widget.acceptLabel}. ${widget.cancelLabel}.'
      '${widget.allowAlways ? ' ${ConsentText.always}.' : ''}';

  void _close(ConsentAnswer a) {
    if (mounted && (ModalRoute.of(context)?.isCurrent ?? true)) Navigator.of(context).pop(a);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget button(Key key, String label, String hint, ConsentAnswer a, {bool filled = false}) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Semantics(
            key: key,
            button: true,
            label: label,
            hint: hint,
            excludeSemantics: true,
            onTap: () => _close(a),
            child: (filled
                ? FilledButton(
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(72), textStyle: theme.textTheme.titleLarge),
                    onPressed: () => _close(a),
                    child: Text(label, textAlign: TextAlign.center))
                : OutlinedButton(
                    style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(64), textStyle: theme.textTheme.titleMedium),
                    onPressed: () => _close(a),
                    child: Text(label, textAlign: TextAlign.center)))));
    return PopScope<ConsentAnswer>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close(ConsentAnswer.cancel); // Back = Cancel
      },
      child: Dialog.fullscreen(
        child: Scaffold(
          body: SafeArea(
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              // Not a lazy list: every line is in the accessibility tree, also the ones below the screen.
              Expanded(
                child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Semantics(
                      header: true,
                      namesRoute: true,
                      child: Text(widget.title, key: const Key('consent-title'), style: theme.textTheme.headlineMedium)),
                  const SizedBox(height: 16),
                  for (final l in widget.lines)
                    Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(l, style: theme.textTheme.titleMedium)),
                  if (widget.status != null)
                    Container(
                        key: const Key('consent-status'),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                            border: Border.all(color: theme.colorScheme.primary), borderRadius: BorderRadius.circular(8)),
                        child: Text(widget.status!, style: theme.textTheme.titleMedium)),
                  for (final (label, url) in widget.links)
                    Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(64)),
                            icon: const Icon(Icons.open_in_new),
                            label: Text(label),
                            onPressed: () => _open(url))),
                  if (_note != null)
                    Semantics(liveRegion: true, child: Padding(padding: const EdgeInsets.only(top: 8), child: Text(_note!))),
                ])),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  button(const Key('consent-accept'), widget.acceptLabel, 'Confirms that you read this text and goes on',
                      ConsentAnswer.accept, filled: true),
                  button(const Key('consent-cancel'), widget.cancelLabel, 'Does not go on', ConsentAnswer.cancel),
                  if (widget.allowAlways)
                    button(const Key('consent-always'), ConsentText.always,
                        'Confirms now and does not show this text again. Settings can turn this off',
                        ConsentAnswer.always),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------------------------------------- the Insta360 SDK

// The one-time consent to the Insta360 SDK before the first Wi-Fi import (licence clause 16, decision L2 of #516).
// The answer is kept by the native side (Insta360Consent.kt, channel method insta360Consent).
abstract final class Insta360SdkConsent {
  // Change together with Insta360Consent.TEXT_VERSION in Insta360Consent.kt.
  static const textVersion = '2026-12-07';
  static const insta360PrivacyUrl = 'https://www.insta360.com/support/supportcourse?post_id=20166';

  static const title = 'Before the Insta360 connection starts';
  static const lines = [
    'For the import over Wi-Fi, Placeframe uses the Insta360 Camera SDK. This is software from Insta360 '
        '(Arashi Vision Inc.) in the app.',
    'The SDK connects to your camera by Bluetooth and by the camera\'s Wi-Fi. It starts only after you choose Agree.',
    'The SDK can send data to Insta360: identifiers of the phone and of the camera, the IP address, and data about '
        'how the SDK is used. Insta360 keeps this data under its own privacy policy and can process it outside the '
        'United States. Your recordings do not go to Insta360.',
    'If you choose Not now, the SDK stays off. The import with a cable or a card works without it.',
    'You can withdraw this consent in Settings.',
  ];
  static const agree = 'Agree';
  static const notNow = 'Not now';
  static const voicePrompt = 'Say: agree. Or say: not now.';
  static const links = [
    ('Open the Placeframe Privacy Policy', privacyUrl),
    ('Open the Insta360 Privacy Policy', insta360PrivacyUrl),
  ];

  // Shows the dialog. True: the user chose Agree.
  static Future<bool> ask(BuildContext context,
      {Future<bool> Function(String url)? openLink,
      void Function(String text)? say,
      Future<List<String>?> Function(String question)? ask}) async {
    final answer = await showConsentDialog(context,
        title: title,
        lines: lines,
        allowAlways: false,
        acceptLabel: agree,
        cancelLabel: notNow,
        voicePrompt: voicePrompt,
        links: links,
        openLink: openLink ?? openLinkDefault,
        say: say,
        ask: ask);
    return answer == ConsentAnswer.accept;
  }
}

// ------------------------------------------------------------------------------------------------- Terms and age

// Opens a web page in the phone's browser (Android: MainActivity, channel placeframe/links). False when it cannot.
const Future<bool> Function(String url) openLinkDefault = openLink;
Future<bool> openLink(String url) async {
  try {
    return await const MethodChannel('placeframe/links').invokeMethod<bool>('open', {'url': url}) ?? false;
  } catch (_) {
    return false;
  }
}

// After the sign-in, before the app: accept the Terms and the Privacy Policy, and confirm age 18 or older. Both
// boxes are needed for Accept. Sign out leaves without accepting.
class TermsScreen extends StatefulWidget {
  const TermsScreen({super.key, required this.store, required this.onAccepted, required this.onSignOut, this.openLink});
  final ConsentStore store;
  final VoidCallback onAccepted;
  final VoidCallback onSignOut;
  // Opens a web page; false when it cannot (then the address is copied).
  final Future<bool> Function(String url)? openLink;

  @override
  State<TermsScreen> createState() => _TermsScreenState();
}

class _TermsScreenState extends State<TermsScreen> {
  bool _terms = false, _age = false, _busy = false;
  String? _note;

  static const intro = 'To use Placeframe, read and accept the Terms of Service and the Privacy Policy. '
      'You must be 18 years or older.';

  Future<void> _open(String name, String url) async {
    final opened = await (widget.openLink?.call(url) ?? Future.value(false)).catchError((_) => false);
    if (opened) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (mounted) setState(() => _note = 'The $name address is copied: $url');
  }

  Future<void> _accept() async {
    setState(() => _busy = true);
    await widget.store.acceptTerms();
    widget.onAccepted();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final changed = widget.store.termsChanged;
    Widget check(Key key, String label, bool value, void Function(bool) set) => Semantics(
        key: key,
        label: label,
        checked: value,
        excludeSemantics: true,
        onTap: () => setState(() => set(!value)),
        child: CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            minTileHeight: 64,
            controlAffinity: ListTileControlAffinity.leading,
            value: value,
            onChanged: (v) => setState(() => set(v ?? false)),
            title: Text(label, style: theme.textTheme.titleMedium)));
    Widget link(String label, String name, String url) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(64)),
            icon: const Icon(Icons.open_in_new),
            label: Text(label),
            onPressed: () => _open(name, url)));
    return Scaffold(
      appBar: AppBar(title: const Text('Terms and privacy')),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        Semantics(header: true, child: Text('Terms and privacy', style: theme.textTheme.headlineMedium)),
        const SizedBox(height: 12),
        if (changed) Text('The Terms changed. Please read them and accept again.', style: theme.textTheme.titleMedium),
        Text(intro, style: theme.textTheme.titleMedium),
        link('Open the Terms of Service', 'Terms of Service', termsUrl),
        link('Open the Privacy Policy', 'Privacy Policy', privacyUrl),
        if (_note != null) Semantics(liveRegion: true, child: Padding(padding: const EdgeInsets.only(top: 8), child: Text(_note!))),
        const SizedBox(height: 16),
        check(const Key('terms-check'), 'I accept the Terms of Service and the Privacy Policy', _terms, (v) => _terms = v),
        check(const Key('age-check'), 'I am 18 years or older', _age, (v) => _age = v),
        const SizedBox(height: 16),
        Semantics(
          key: const Key('terms-accept'),
          button: true,
          enabled: _terms && _age && !_busy,
          label: 'Accept and continue',
          hint: _terms && _age ? 'Opens the app' : 'First select both boxes above',
          excludeSemantics: true,
          onTap: _terms && _age && !_busy ? _accept : null,
          child: FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(72)),
              onPressed: _terms && _age && !_busy ? _accept : null,
              child: const Text('Accept and continue')),
        ),
        const SizedBox(height: 12),
        OutlinedButton(
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(64)),
            onPressed: widget.onSignOut,
            child: const Text('Sign out')),
      ]),
    );
  }
}

// ------------------------------------------------------------------------------------------------- Settings

// Settings: the Terms version accepted, the links, and the two Always accept switches. A switch can only be turned
// off here (on comes from the confirmation itself); off asks the confirmation again from the next time.
class ConsentSettings extends StatefulWidget {
  const ConsentSettings({super.key, required this.store, this.openLink, this.sdkConsent, this.withdrawSdk});
  final ConsentStore store;
  final Future<bool> Function(String url)? openLink;
  // The consent to the Insta360 SDK: true or false, null when the build has no SDK. withdrawSdk withdraws it.
  final Future<bool?> Function()? sdkConsent;
  final Future<void> Function()? withdrawSdk;

  @override
  State<ConsentSettings> createState() => _ConsentSettingsState();
}

class _ConsentSettingsState extends State<ConsentSettings> {
  bool? _sdk; // null: no SDK in this build, or not known

  @override
  void initState() {
    super.initState();
    _loadSdk();
  }

  Future<void> _loadSdk() async {
    try {
      final v = await widget.sdkConsent?.call();
      if (mounted) setState(() => _sdk = v);
    } catch (_) {}
  }

  Widget _sdkSwitch() {
    final on = _sdk ?? false;
    return SwitchListTile(
      key: const Key('insta360-sdk-consent'),
      contentPadding: EdgeInsets.zero,
      value: on,
      onChanged: on && widget.withdrawSdk != null
          ? (_) async {
              await widget.withdrawSdk!();
              await widget.store.insta360Sdk(false);
              await _loadSdk();
            }
          : null,
      title: const Text('Insta360 SDK for the Wi-Fi import'),
      subtitle: Text(on
          ? 'On: you agreed. The SDK can start for an import over Wi-Fi. Turn off to withdraw your consent.'
          : 'Off: the SDK does not start. The app asks before the next import over Wi-Fi.'),
    );
  }
  Widget _always(Key key, ConsentKind k, String title) {
    final on = widget.store.always(k);
    return SwitchListTile(
      key: key,
      contentPadding: EdgeInsets.zero,
      value: on,
      onChanged: on
          ? (_) async {
              await widget.store.turnOffAlways(k);
              if (mounted) setState(() {});
            }
          : null,
      title: Text(title),
      subtitle: Text(on
          ? 'On: the app does not ask. Turn off to confirm each day again.'
          : 'Off: the app asks one time each day. To turn on, choose "${ConsentText.always}" when the app asks.'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Semantics(header: true, child: Text('Safety and consent', style: theme.textTheme.titleMedium)),
      _always(const Key('always-navigation'), ConsentKind.navigationSafety, 'Always accept the directions safety text'),
      _always(const Key('always-upload'), ConsentKind.upload, 'Always accept the upload consent'),
      if (_sdk != null) _sdkSwitch(),
      Text(widget.store.termsAccepted ? 'Terms and Privacy accepted: version $termsVersion.' : 'Terms not accepted.',
          style: theme.textTheme.bodySmall),
      Wrap(spacing: 8, children: [
        TextButton(onPressed: () => widget.openLink?.call(termsUrl), child: const Text('Terms of Service')),
        TextButton(onPressed: () => widget.openLink?.call(privacyUrl), child: const Text('Privacy Policy')),
      ]),
    ]);
  }
}
