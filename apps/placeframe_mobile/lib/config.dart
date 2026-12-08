import 'package:shared_preferences/shared_preferences.dart';

// Server settings, persisted on the device. The defaults match a Placeframe stack behind one public HTTPS host
// (API at the root, Keycloak under /auth), as Placeframe's gateway serves it.
class Config {
  Config._(this._prefs);

  final SharedPreferences _prefs;

  static Future<Config> load() async => Config._(await SharedPreferences.getInstance());

  // Test builds can be made with --dart-define=PF_SERVER=... PF_USER=... PF_DEFAULT_MAP=... (with PF_SIM: sign-in
  // at the emulator test server as PF_USER, and a default map, for unattended testing). Release builds leave them empty.
  static const testServer = String.fromEnvironment('PF_SERVER');
  static const testUser = String.fromEnvironment('PF_USER');
  static const defaultMap = String.fromEnvironment('PF_DEFAULT_MAP');
  // Optional: the API of a map-updater service next to Placeframe (same login), e.g. https://host/mapper/api. It
  // lists map folders (GET <url>/maps: [{"id", "folder": "a/b"}, ...]) for the folder tree in the map picker, and
  // merges a phone capture into an existing map (POST <url>/phone-merges). Empty: no folders, new maps only.
  static const testMapperUrl = String.fromEnvironment('PF_MAPPER_URL');

  // The public Placeframe host: a new install signs in there without typing a server address.
  static const productionServer = 'https://placeframe.lgitech.net';
  String get serverUrl => _prefs.getString('serverUrl') ?? (testServer.isEmpty ? productionServer : testServer);
  set serverUrl(String v) => _prefs.setString('serverUrl', v.trim().replaceAll(RegExp(r'/+$'), ''));

  String get realm => _prefs.getString('realm') ?? 'placeframe-dev';
  set realm(String v) => _prefs.setString('realm', v.trim());

  // The public client for Google/Apple sign-in. 'placeframe-api' (the old password client, no longer for people) and
  // an empty setting fall back to it.
  static const defaultClientId = 'placeframe-mobile';
  String get clientId {
    final v = _prefs.getString('clientId') ?? '';
    return v.isEmpty || v == 'placeframe-api' ? defaultClientId : v;
  }

  set clientId(String v) => _prefs.setString('clientId', v.trim());

  String get username => _prefs.getString('username') ?? testUser;
  set username(String v) => _prefs.setString('username', v.trim());

  // Never empty when a server is set (user blocked 11-29: a build without PF_MAPPER_URL had no work items and no
  // feedback): the saved setting, else the build's value, else the map-updater next to the server.
  String get mapperUrl {
    final saved = (_prefs.getString('mapperUrl') ?? '').trim();
    if (saved.isNotEmpty) return saved;
    if (testMapperUrl.isNotEmpty) return testMapperUrl;
    return serverUrl.isEmpty ? '' : '$serverUrl/mapper/api';
  }
  set mapperUrl(String v) => _prefs.setString('mapperUrl', v.trim().replaceAll(RegExp(r'/+$'), ''));

  // The maps selected for localizing, kept between runs; null until maps were ever selected on this phone.
  List<String>? get selectedMaps => _prefs.getStringList('selectedMaps');
  set selectedMaps(List<String>? v) => v == null ? _prefs.remove('selectedMaps') : _prefs.setStringList('selectedMaps', v);

  // The floor plan layers switched on in the top-down view (FloorPlanLayer names); null: the defaults.
  List<String>? get floorPlanLayers => _prefs.getStringList('floorPlanLayers');
  set floorPlanLayers(List<String>? v) =>
      v == null ? _prefs.remove('floorPlanLayers') : _prefs.setStringList('floorPlanLayers', v);

  double get mapRadiusMeters => _prefs.getDouble('mapRadius') ?? 100;
  set mapRadiusMeters(double v) => _prefs.setDouble('mapRadius', v);

  // Captures list (#728): delete a capture's files on the phone by itself when its map is built and served for
  // localization. Off by default: the capture then only shows "Safe to delete".
  bool get autoDeleteServedCaptures => _prefs.getBool('autoDeleteServedCaptures') ?? false;
  set autoDeleteServedCaptures(bool v) => _prefs.setBool('autoDeleteServedCaptures', v);

  double get captureIntervalSeconds => _prefs.getDouble('captureInterval') ?? 0.5;
  set captureIntervalSeconds(double v) => _prefs.setDouble('captureInterval', v);

  // Spoken directions: the route style ("direct" across open rooms, or "edges": along the walls) and the speech
  // rate (1.0 = the system's normal rate).
  // Barge-in (user 11-29): the user can interrupt a question, the suggestions or "Where am I?" by speaking. The
  // microphone is open only while such a text is said (a few seconds), and only the sound level is used on the phone:
  // nothing is recorded or sent. Cost: a few percent of one CPU core while it listens. On by default.
  bool get bargeIn => _prefs.getBool('bargeIn') ?? true;
  set bargeIn(bool v) => _prefs.setBool('bargeIn', v);

  // Microphone first in Report an issue (#317, user 11-29): the feedback form opens the microphone at once, and the report
  // is sent when the speech ends (5 s to edit or cancel it first). On by default.
  bool get feedbackMicFirst => _prefs.getBool('feedbackMicFirst') ?? true;
  set feedbackMicFirst(bool v) => _prefs.setBool('feedbackMicFirst', v);

  String get directionsStyle => _prefs.getString('directionsStyle') ?? 'direct';
  set directionsStyle(String v) => _prefs.setString('directionsStyle', v);

  double get speechRate => _prefs.getDouble('speechRate') ?? 1.0;
  set speechRate(double v) => _prefs.setDouble('speechRate', v);

  // Verbose speech (lib/speech_level.dart): on, the app also says every tracking change, the reassurance, the work
  // item steps it goes to by itself, and confirmations. Off by default: only the speech a blind user needs.
  bool get verboseSpeech => _prefs.getBool('verboseSpeech') ?? false;
  set verboseSpeech(bool v) => _prefs.setBool('verboseSpeech', v);

  // Voice understanding (#562, #566; the user's decision of 2026-12-07): 'cloud' (default: the cloud model through
  // the Placeframe server; offline or at the time limit the model on the phone when it is there, else the string
  // matcher), 'device' (the model on the phone only), 'off' (the string matcher only). See VoicePolicy in lib/voice_llm.dart.
  String get voiceUnderstanding => _prefs.getString('voiceUnderstanding') ?? 'cloud';
  set voiceUnderstanding(String v) => _prefs.setString('voiceUnderstanding', v);

  // The one-time notice that spoken requests go as text to the server and the cloud model was said (VoiceNotice).
  bool get voiceNoticeGiven => _prefs.getBool('voiceNoticeGiven') ?? false;
  set voiceNoticeGiven(bool v) => _prefs.setBool('voiceNoticeGiven', v);

  // The voice model on the phone (#573, lib/voice_local.dart): off by default; on after the user approved the
  // download in Settings. voiceModel: the server's manifest entry of the model (JSON). voiceModelDevice: gpu (default)
  // or cpu; voiceModelMode: json (default) or tools (a test setting).
  bool get voiceModelEnabled => _prefs.getBool('voiceModelEnabled') ?? false;
  set voiceModelEnabled(bool v) => _prefs.setBool('voiceModelEnabled', v);
  String get voiceModel => _prefs.getString('voiceModel') ?? '';
  set voiceModel(String v) => _prefs.setString('voiceModel', v);
  String get voiceModelDevice => _prefs.getString('voiceModelDevice') ?? 'gpu';
  set voiceModelDevice(String v) => _prefs.setString('voiceModelDevice', v);
  String get voiceModelMode => _prefs.getString('voiceModelMode') ?? 'json';
  set voiceModelMode(String v) => _prefs.setString('voiceModelMode', v);

  String get tokenUrl => '$serverUrl/auth/realms/$realm/protocol/openid-connect/token';
  String get authorizeUrl => '$serverUrl/auth/realms/$realm/protocol/openid-connect/auth';
  String get logoutUrl => '$serverUrl/auth/realms/$realm/protocol/openid-connect/logout';
}
