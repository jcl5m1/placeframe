import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

// Geo-fence (work item #625): the server answers HTTP 451 when Placeframe is not offered where the phone is (the
// list is ops/geofence.json in placeframe-insta360: by IP location at the edge, by GPS for uploads and maps). Every
// HTTP client of the app is a RegionCheckClient (newHttpClient), so one 451 answer from any of them sets
// [regionBlocked], and the app shows [RegionBlockedScreen] in place of all other screens.

const regionBlockedMessage = 'Placeframe is not available in your region.';

// True after a 451 answer. It stays true until the app starts again.
final regionBlocked = ValueNotifier<bool>(false);

bool isRegionBlockedStatus(int status) => status == 451;

class RegionCheckClient extends http.BaseClient {
  RegionCheckClient(this._inner);
  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final r = await _inner.send(request);
    if (isRegionBlockedStatus(r.statusCode)) regionBlocked.value = true;
    return r;
  }

  @override
  void close() => _inner.close();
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
              Text(regionBlockedMessage, textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 12),
              const Text('Questions: support@lgitech.net', textAlign: TextAlign.center),
            ],
          ),
        ),
      ),
    ),
  );
}
