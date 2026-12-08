import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/import_queue.dart';

// The native recording queue (TransferPlugin.kt) in memory: the channel methods and the events.
class FakeTransfer {
  FakeTransfer() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, _handle);
  }

  static const channel = MethodChannel('placeframe/transfer/test');
  final events = StreamController<dynamic>.broadcast();
  final rows = <int, Map<String, dynamic>>{};
  final calls = <String>[];
  bool signInNotice = false;
  String? unsupported;
  Map<String, dynamic>? picked = {'path': '/data/imports/1_VID_9.insv', 'name': 'VID_9.insv', 'size': 3 << 30, 'modified_ms': 77};
  PlatformException? failNext;
  Map<String, dynamic>? lastEnqueue;
  final infos = <Map<String, dynamic>>[]; // the 'info' calls: {id, fields}
  Map<String, String> notApplied = {}; // the next 'info' answer's not_applied
  final shared = <Map<String, dynamic>>[]; // the 'addToShared' calls
  bool sharedWaitsForCamera = false;

  // The camera side (Import from camera).
  List<Map<String, dynamic>> sources = [
    {'id': 'insta360', 'label': 'Insta360 camera over Wi-Fi', 'available': false, 'note': 'Not in this build.'},
    {'id': 'saf', 'label': 'Use a cable or a card', 'available': false, 'note': 'Not in this build.'},
    {'id': 'fake', 'label': 'Test camera', 'available': true, 'note': null},
  ];
  bool sdkConsent = false; // the consent to the Insta360 SDK (Insta360Consent.kt)
  Map<String, dynamic> cameraInfo = {'source': 'fake', 'model': 'X5', 'serial': 'S1', 'battery_percent': 80, 'waiting': 0, 'copying': false};
  List<Map<String, dynamic>> recordings = [];
  int freeBytes = 61 << 30;
  String? serverCheckBody; // null: the server does not answer
  List<String> connectEvents = ['searching', 'found', 'connecting']; // camera events before the connect answer
  String? connectDialog; // a system dialog kind that the source opens during connect
  Completer<void>? connectGate; // set: connect waits for it
  PlatformException? connectError; // set: connect fails with it
  Map<String, dynamic>? copyNotice;
  Map<String, dynamic>? lastEnqueueCamera;
  Map<String, dynamic>? lastConnect;
  int skipLast = 0; // enqueueCamera: this many of the newest recordings do not fit

  Map<String, dynamic> rec(String name, int ms, {int size = 2 << 30, double? seconds = 720, bool supported = true, String? queue}) {
    final r = <String, dynamic>{
      'path': 'http://cam/DCIM/Camera01/$name', 'name': name, 'size': size, 'modified_ms': ms, 'duration_s': seconds,
      'supported': supported, 'note': supported ? null : 'A recording of two files. Not supported yet.', 'has_thumbnail': false,
      'queue_state': queue, 'row_id': null,
    };
    recordings.add(r);
    return r;
  }

  void cameraEvent(String state, [String? detail]) => events.add({'type': 'camera', 'state': state, 'detail': detail});

  // [uploadWindow]: no wait in the tests unless a test checks the batching of the 'Uploaded' lines.
  ImportQueue queue({Duration uploadWindow = Duration.zero}) =>
      ImportQueue(channel: channel, events: events.stream, uploadWindow: uploadWindow);

  Map<String, dynamic> add(int id, String state, {String name = 'VID_1.insv', int size = 1 << 30, int uploaded = 0, String? code, String? text}) {
    final r = <String, dynamic>{
      'id': id, 'name': name, 'size': size, 'state': state, 'uploaded_bytes': uploaded, 'error_code': code,
      'error_text': text, 'user': 'ann', 'server': 'https://pf.test/mapper/api', 'has_copy': true, 'map_id': 'gps',
    };
    rows[id] = r;
    return r;
  }

  // A change of a row as the native side sends it.
  void change(int id, Map<String, dynamic> values) {
    rows[id] = {...rows[id]!, ...values};
    events.add({'type': 'row', 'row': rows[id]});
  }

  Future<dynamic> _handle(MethodCall call) async {
    final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? const <String, dynamic>{};
    calls.add(args['id'] == null ? call.method : '${call.method} ${args['id']}');
    final f = failNext;
    if (f != null) {
      failNext = null;
      throw f;
    }
    final id = args['id'] as int?;
    switch (call.method) {
      case 'unsupported':
        return unsupported;
      case 'queue':
        return rows.values.toList();
      case 'pause':
        change(id!, {'state': 'paused'});
      case 'resume':
        change(id!, {'state': 'copied'});
      case 'retry':
        change(id!, {'state': 'copied', 'error_code': null, 'error_text': null});
      case 'cancel':
        change(id!, {'state': 'cancelled', 'has_copy': false});
      case 'remove':
        rows.remove(id);
        events.add({'type': 'removed', 'id': id});
      case 'takeSignInNotice':
        final v = signInNotice;
        signInNotice = false;
        return v;
      case 'takeCopyNotice':
        final v = copyNotice;
        copyNotice = null;
        return v;
      case 'sources':
        return sources;
      case 'insta360Consent':
        if (args['given'] != null) {
          sdkConsent = args['given'] as bool;
          sources = [for (final s in sources) s['id'] == 'insta360' ? {...s, 'needs_consent': !sdkConsent} : s];
        }
        return {'given': sdkConsent, 'in_build': true};
      case 'connect':
        lastConnect = args;
        for (final e in connectEvents) {
          cameraEvent(e, e == 'searching' ? null : cameraInfo['model'] as String);
        }
        if (connectDialog != null) cameraEvent('dialog', connectDialog);
        await connectGate?.future;
        if (connectError != null) throw connectError!;
        return cameraInfo;
      case 'list':
        return {'recordings': recordings, 'free_bytes': freeBytes};
      case 'serverCheck':
        if (serverCheckBody == null) throw PlatformException(code: 'network', message: 'no answer');
        return serverCheckBody;
      case 'enqueueCamera':
        lastEnqueueCamera = args;
        final paths = (args['paths'] as List).cast<String>();
        final keep = paths.take(paths.length - skipLast).toList();
        final ids = <int>[];
        for (final p in keep) {
          final n = rows.length + 1;
          final r = recordings.firstWhere((r) => r['path'] == p);
          add(n, 'selected', name: r['name'] as String, size: r['size'] as int);
          rows[n]!['camera_path'] = p;
          events.add({'type': 'row', 'row': rows[n]});
          ids.add(n);
        }
        return {'ids': ids, 'skipped': [for (final p in paths.skip(keep.length)) p.split('/').last], 'missing_bytes': skipLast > 0 ? 3 << 30 : 0};
      case 'info':
        final fields = (args['fields'] as Map).cast<String, dynamic>();
        infos.add({'id': id, 'fields': fields});
        final na = notApplied;
        notApplied = {};
        if (fields.containsKey('location_note')) change(id!, {'location_note': fields['location_note']});
        if (na.isEmpty && (fields.containsKey('map_id') || fields.containsKey('new_map'))) {
          change(id!, {'map_id': fields['new_map'] == true ? null : fields['map_id'], 'new_map': fields['new_map'] == true,
            'new_name': fields['new_name'] ?? '', 'folder': fields['folder'] ?? '', 'replace': fields['replace'] == true});
        }
        return {'applied': [for (final k in fields.keys) if (!na.containsKey(k == 'map_id' || k == 'new_map' ? 'map' : k)) k],
          'not_applied': na, 'sent': rows[id]?['upload_id'] != null};
      case 'addToShared':
        shared.add({'id': id, 'map_id': args['map_id']});
        final n = rows.length + 1;
        add(n, 'copied', name: rows[id]!['name'] as String, size: rows[id]!['size'] as int);
        rows[n]!['map_id'] = args['map_id'];
        rows[n]!['allow_shared'] = true;
        events.add({'type': 'row', 'row': rows[n]});
        return {'id': n, 'waits_for_camera': sharedWaitsForCamera};
      case 'pickLocalFile':
        return picked;
      case 'enqueue':
        lastEnqueue = args;
        final n = rows.length + 1;
        final file = (args['files'] as List).first as Map;
        add(n, 'copied', name: file['name'] as String, size: file['size'] as int);
        events.add({'type': 'row', 'row': rows[n]});
        return [n];
    }
    return null;
  }
}
