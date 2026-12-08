// #601: uploads never use mobile data. Settings has no switch for it; the Uploads button stays.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:placeframe_mobile/import_queue.dart';
import 'package:placeframe_mobile/localization.dart';
import 'package:placeframe_mobile/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'import_queue_fake.dart';

void main() {
  testWidgets('Settings: no switch for uploads on mobile data', (tester) async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.invalid'});
    final config = await Config.load();
    final fake = FakeTransfer();
    ImportQueue.instance = fake.queue();
    addTearDown(() => ImportQueue.instance = null);
    final session = LocalizationSession(config: config, api: PlaceframeApi(config, Auth(config)));
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: SettingsScreen(config: config, auth: Auth(config), onLogout: () {}, session: session))));
    await tester.pump();
    expect(find.text('Uploads'), findsOneWidget);
    expect(find.textContaining('mobile data'), findsNothing);
    expect(find.text('Upload recordings on mobile data'), findsNothing);
    for (final tile in tester.widgetList<SwitchListTile>(find.byType(SwitchListTile))) {
      expect((tile.title as Text?)?.data, isNot(contains('mobile data')));
    }
    expect(fake.calls, isNot(contains('settings')));
    session.dispose();
    await tester.pump(const Duration(seconds: 3)); // the voice's start timer
  });
}
