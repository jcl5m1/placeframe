// Simulator smoke test (task #594, iOS CI): the app starts and shows its first screen without an exception.
// No camera, ARKit/ARCore, Bluetooth, Insta360 or server: the screen must come up without them.
// Run: flutter test integration_test -d <simulator or emulator id>
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:placeframe_mobile/main.dart' as app;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('app starts and shows its first screen', (tester) async {
    await app.main();
    // Not pumpAndSettle: the first screen can have animations (progress indicators) that never stop.
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(find.byType(MaterialApp), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
