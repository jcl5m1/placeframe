import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';

// The phone's make, model and OS version (work item #308), so a map can list "Pixel 10a (Placeframe app)" as a
// capture device. It goes in the capture manifest ("device") and in the User-Agent of the app's requests, which the
// localization recorder keeps in the query logs. Only these values: no device ids, serials or the user's device name.
class PhoneDevice {
  const PhoneDevice({required this.manufacturer, required this.model, required this.os, required this.osVersion});

  final String manufacturer; // "Google"
  final String model; // "Pixel 10a"
  final String os; // "Android", "iOS"
  final String osVersion; // "16"

  static const unknown = PhoneDevice(manufacturer: '', model: '', os: '', osVersion: '');

  Map<String, String> toJson() => {
        'manufacturer': manufacturer,
        'model': model,
        'os': os,
        'os_version': osVersion,
        'app': 'placeframe_mobile',
      };

  // "placeframe_mobile (manufacturer=Google; model=Pixel 10a; os=Android 16)". capture_devices.py on the server
  // reads it. A header value must be printable ASCII; ';', '=', '(' and ')' separate the parts, so they are removed.
  String userAgent() {
    String clean(String s) => s.replaceAll(RegExp(r'[^\x20-\x7e]|[;=()]'), '').trim();
    return 'placeframe_mobile (manufacturer=${clean(manufacturer)}; model=${clean(model)}; '
        'os=${clean('$os $osVersion')})';
  }

  static Future<PhoneDevice>? _current;

  // The phone of this app run, read once. Never fails: unknown values are empty.
  static Future<PhoneDevice> current() => _current ??= _read();

  // Tests: a widget test runs in its own fake time; a future kept from another test would never complete there.
  @visibleForTesting
  static void debugReset() => _current = null;

  static Future<PhoneDevice> _read() async {
    try {
      final info = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final a = await info.androidInfo;
        return PhoneDevice(manufacturer: a.manufacturer, model: a.model, os: 'Android', osVersion: a.version.release);
      }
      if (Platform.isIOS) {
        final i = await info.iosInfo;
        return PhoneDevice(manufacturer: 'Apple', model: i.modelName, os: i.systemName, osVersion: i.systemVersion);
      }
      return PhoneDevice(manufacturer: '', model: '', os: Platform.operatingSystem, osVersion: '');
    } catch (e) {
      debugPrint('PF: device info not available: $e');
      return unknown;
    }
  }
}
