import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/phone_device.dart';

void main() {
  test('user agent names make, model and OS version, in the form capture_devices.py reads', () {
    const d = PhoneDevice(manufacturer: 'Google', model: 'Pixel 10a', os: 'Android', osVersion: '16');
    expect(d.userAgent(), 'placeframe_mobile (manufacturer=Google; model=Pixel 10a; os=Android 16)');
    expect(d.toJson(), {
      'manufacturer': 'Google',
      'model': 'Pixel 10a',
      'os': 'Android',
      'os_version': '16',
      'app': 'placeframe_mobile',
    });
  });

  test('separators and non-ASCII letters are removed from the user agent', () {
    const d = PhoneDevice(manufacturer: 'Acme;', model: 'Phone (5G)=é', os: 'Android', osVersion: '15');
    expect(d.userAgent(), 'placeframe_mobile (manufacturer=Acme; model=Phone 5G; os=Android 15)');
  });

  test('current() never fails off a phone', () async {
    final d = await PhoneDevice.current();
    expect(d.model, '');
  });
}
