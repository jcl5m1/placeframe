// Geo-fence (#625): a 451 answer from any client of the app shows the region message.
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/region_block.dart';

void main() {
  setUp(() => regionBlocked.value = false);

  test('a 451 answer sets regionBlocked; other answers do not', () async {
    var status = 200;
    final c = RegionCheckClient(
      MockClient(
        (_) async => http.Response(
          '{"detail":"Placeframe is not available in your region.","extra":{"code":"region_not_available"}}',
          status,
        ),
      ),
    );
    await c.get(Uri.parse('https://placeframe.lgitech.net/api/v1/maps'));
    expect(regionBlocked.value, isFalse);
    status = 403;
    await c.get(Uri.parse('https://placeframe.lgitech.net/api/v1/maps'));
    expect(regionBlocked.value, isFalse);
    status = 451;
    final r = await c.get(Uri.parse('https://placeframe.lgitech.net/api/v1/maps'));
    expect(r.statusCode, 451);
    expect(regionBlocked.value, isTrue);
  });

  testWidgets('the screen shows the message', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: RegionBlockedScreen()));
    expect(find.text('Placeframe is not available in your region.'), findsOneWidget);
  });
}
