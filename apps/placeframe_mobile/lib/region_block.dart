import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import 'geofence_policy.g.dart';

// Geo-fence (work item #625): the server answers HTTP 451 when Placeframe is not offered where the phone is (the
// list is ops/geofence.json in placeframe-insta360: by IP location at the edge, by GPS for uploads and maps). Every
// HTTP client of the app is a RegionCheckClient (newHttpClient), so one 451 answer from any of them sets
// [regionBlocked], and the app shows [RegionBlockedScreen] in place of all other screens. The server decides; the
// screen shows the server's text ("detail" of the 451 answer), else [geofenceDefaultMessage] (made from the same
// policy file by ops/geofence.py build).

const regionBlockedMessage = geofenceDefaultMessage;

// The text of the last 451 answer.
final regionBlockedText = ValueNotifier<String>(regionBlockedMessage);

// True after a 451 answer. It stays true until the app starts again.
final regionBlocked = ValueNotifier<bool>(false);

bool isRegionBlockedStatus(int status) => status == 451;

class RegionCheckClient extends http.BaseClient {
  RegionCheckClient(this._inner);
  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final r = await _inner.send(request);
    if (!isRegionBlockedStatus(r.statusCode)) return r;
    // A 451 answer is short: read it for its text, then give the caller the same bytes.
    final bytes = await r.stream.toBytes();
    regionBlockedText.value = regionTextOf(bytes);
    regionBlocked.value = true;
    return http.StreamedResponse(http.ByteStream.fromBytes(bytes), r.statusCode,
        contentLength: bytes.length, request: r.request, headers: r.headers, reasonPhrase: r.reasonPhrase);
  }

  @override
  void close() => _inner.close();
}

// The "detail" text of a 451 answer (the API's error JSON), else the default text.
String regionTextOf(List<int> body) {
  try {
    final j = jsonDecode(utf8.decode(body));
    final d = j is Map ? j['detail'] : null;
    if (d is String && d.trim().isNotEmpty && d.length <= 300) return d.trim();
  } catch (_) {}
  return regionBlockedMessage;
}

// The app's HTTP client: package:http with the 451 check.
http.Client newHttpClient() => RegionCheckClient(http.Client());

class RegionBlockedScreen extends StatelessWidget {
  const RegionBlockedScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.public_off, size: 48),
              const SizedBox(height: 16),
              ValueListenableBuilder<String>(
                valueListenable: regionBlockedText,
                builder: (context, text, _) =>
                    Text(text, textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
              ),
              const SizedBox(height: 12),
              const Text('Questions: support@lgitech.net', textAlign: TextAlign.center),
            ],
          ),
        ),
      ),
    ),
  );
}
