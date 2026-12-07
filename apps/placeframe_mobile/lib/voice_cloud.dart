// The cloud back end of voice understanding (work item #566): one request to the Placeframe server
// (POST {map-updater}/voice/route) with the user's normal sign-in token. The server adds the vendor key and calls
// the cloud model (Claude Haiku 5.5 from 2026-12-07); the app has no vendor key and no vendor name, so the server
// can change the vendor with no app update.
//
// What the request has (design section 5.4): the recognized text, the place names of the present map, three state
// values (position known, directions running and to which place of the map, a pending question), and the versions
// of the prompt and the tool list. Not in it: audio, images, coordinates, routes, the map id, the user's name.
//
// Errors are never spoken: the caller uses the on-device model or the string matcher. After a refusal of the
// server (503 cloud voice off, 429 over the limit) or a failed connection, the back end is "not ready" for a while,
// so the next requests do not wait for it.
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'voice_llm.dart';
import 'voice_tools.dart';
import 'region_block.dart';

class CloudBackend implements LlmBackend {
  CloudBackend({required this.endpoint, required this.headers, http.Client? client, DateTime Function()? clock})
      : _client = client ?? newHttpClient(),
        _clock = clock ?? DateTime.now;

  // {map-updater}/voice/route; null: no server set.
  final Uri? Function() endpoint;
  final Future<Map<String, String>> Function() headers; // the sign-in token
  final http.Client _client;
  final DateTime Function() _clock;
  DateTime? _pauseUntil;
  String lastProblem = '';

  // How long the back end rests after a problem.
  static const pauseOff = Duration(minutes: 10), pauseLimit = Duration(minutes: 5), pauseNetwork = Duration(seconds: 30);

  @override
  String get id => 'cloud:proxy';
  @override
  bool get offline => false;

  @override
  Future<bool> ready() async {
    final until = _pauseUntil;
    return endpoint() != null && (until == null || _clock().isAfter(until));
  }

  @override
  Future<LlmReply> route(LlmRequest request, {required Duration timeout}) async {
    final uri = endpoint();
    final sw = Stopwatch()..start();
    if (uri == null) return LlmReply(const [], backendId: id, error: 'no_server');
    http.Response r;
    try {
      r = await _client
          .post(uri, headers: {...await headers(), 'Content-Type': 'application/json'}, body: jsonEncode(request.toJson()))
          .timeout(timeout);
    } on TimeoutException {
      return LlmReply(const [], backendId: id, millis: sw.elapsedMilliseconds, error: 'timeout');
    } catch (_) {
      _pause(pauseNetwork, 'network');
      return LlmReply(const [], backendId: id, millis: sw.elapsedMilliseconds, error: 'network');
    }
    if (r.statusCode != 200) {
      if (r.statusCode == 503 || r.statusCode == 404) _pause(pauseOff, 'http_${r.statusCode}');
      if (r.statusCode == 429) _pause(pauseLimit, 'http_429');
      return LlmReply(const [], backendId: id, millis: sw.elapsedMilliseconds, error: 'http_${r.statusCode}');
    }
    try {
      final j = jsonDecode(r.body) as Map<String, dynamic>;
      final calls = [for (final c in (j['calls'] as List? ?? const [])) ToolCall.fromJson(c as Map<String, dynamic>)];
      _pauseUntil = null;
      return LlmReply(calls, backendId: '$id/${j['backend'] ?? '?'}', millis: sw.elapsedMilliseconds,
          raw: jsonEncode(j['calls']));
    } catch (_) {
      return LlmReply(const [], backendId: id, millis: sw.elapsedMilliseconds, error: 'bad_answer');
    }
  }

  void _pause(Duration d, String why) {
    _pauseUntil = _clock().add(d);
    lastProblem = why;
  }
}
