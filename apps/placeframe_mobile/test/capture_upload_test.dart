// The phone capture upload with the map-updater's upload API straight to R2 (#711, #728), and the capture view's
// robust, smooth zoom (#721).

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:placeframe_mobile/api.dart';
import 'package:placeframe_mobile/auth.dart';
import 'package:placeframe_mobile/capture_upload.dart';
import 'package:placeframe_mobile/capture_view.dart';
import 'package:placeframe_mobile/config.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Auth extends Auth {
  _Auth(super.config);
  @override
  Future<String> token() async => 'token';
}

// A map-updater and an R2 upload address: POST /uploads, PATCH r2.url (pieces); [onPiece] can change an answer.
class FakeServer {
  FakeServer(this.size);
  final int size;
  final starts = <Map<String, dynamic>>[];
  final pieces = <http.Request>[];
  final received = BytesBuilder();
  int offset = 0;
  int grant = 0;
  (int, Map<String, dynamic>)? Function(http.Request req)? onPiece;

  Future<http.Response> handle(http.Request req) async {
    if (req.method == 'POST' && req.url.path == '/mapper/api/uploads') {
      starts.add(jsonDecode(req.body) as Map<String, dynamic>);
      expect(req.headers['Authorization'], 'Bearer token');
      grant++;
      return http.Response(
          jsonEncode({
            'id': 'u1',
            'offset': offset,
            'size': size,
            'resumed': starts.length > 1,
            'store': 'r2',
            'r2': {'url': 'https://r2.example/up/u1', 'grant': 'g$grant', 'exp': 0}
          }),
          200);
    }
    if (req.method == 'PATCH' && req.url.toString() == 'https://r2.example/up/u1') {
      pieces.add(req);
      expect(req.headers.containsKey('Authorization'), isFalse); // the grant is the sign-in
      expect(req.headers['Content-Type'], 'application/offset+octet-stream');
      final special = onPiece?.call(req);
      if (special != null) return http.Response(jsonEncode(special.$2), special.$1);
      if (req.headers['X-Upload-Grant'] != 'g$grant') return http.Response('{"detail": "grant"}', 403);
      if (int.parse(req.headers['Upload-Offset']!) != offset) return http.Response(jsonEncode({'offset': offset}), 409);
      expect(req.headers['X-Chunk-SHA256'], sha256.convert(req.bodyBytes).toString());
      received.add(req.bodyBytes);
      offset += req.bodyBytes.length;
      return http.Response(jsonEncode({'offset': offset, 'complete': offset >= size}), 200);
    }
    return http.Response('not found', 404);
  }
}

void main() {
  late Directory dir;
  late File tar;
  late List<int> bytes;
  late Config config;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'https://pf.example', 'mapperUrl': 'https://pf.example/mapper/api'});
    config = await Config.load();
    dir = Directory.systemTemp.createTempSync('pf_capture_upload');
    bytes = List<int>.generate(25 * 1000 + 17, (i) => (i * 31 + 7) % 256);
    tar = File('${dir.path}/c1.tar')..writeAsBytesSync(bytes);
  });

  tearDown(() => dir.deleteSync(recursive: true));

  CaptureUploader uploader(FakeServer s) =>
      CaptureUploader(PlaceframeApi(config, _Auth(config), client: MockClient(s.handle)), pieceSize: 10000);

  test('the start body of the contract: phone source, R2, map by GPS, the SHA-256 of the tar, the notes', () async {
    final s = FakeServer(bytes.length);
    final progress = <int>[];
    String? started;
    final id = await uploader(s).upload(tar, '2026-12-08T02-14-04Z',
        name: 'Kitchen walk',
        notes: 'second floor\nnear the stairs', onStart: (id, sha) => started = id, onProgress: (n, _) => progress.add(n));
    expect(id, 'u1');
    expect(started, 'u1');
    expect(s.starts.single, {
      'filename': '2026-12-08T02-14-04Z.tar',
      'size': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
      'source': 'phone',
      'client': 'placeframe_mobile',
      'last_modified': '2026-12-08T02-14-04Z',
      'store': 'r2',
      'map_id': 'gps',
      'new_name': 'Kitchen walk',
      'location_note': 'second floor near the stairs',
    });
    expect(s.received.toBytes(), bytes);
    expect(s.pieces.map((p) => p.bodyBytes.length), [10000, 10000, 5017]); // same size, the last shorter
    expect(progress, [0, 10000, 20000, 25017]);
  });

  test('409: goes on from the server offset; 422: sends the piece again', () async {
    final s = FakeServer(bytes.length);
    var n = 0;
    s.onPiece = (req) {
      n++;
      if (n == 2) return (422, {'detail': 'piece damaged'});
      return null;
    };
    await uploader(s).upload(tar, 'c1');
    expect(s.received.toBytes(), bytes);

    // The server has more than the phone knows (an earlier try arrived): 409 with its offset.
    final s2 = FakeServer(bytes.length)..offset = 0;
    s2.onPiece = (req) {
      if (s2.pieces.length == 1) {
        s2.received.add(req.bodyBytes);
        s2.offset = 10000;
        return (409, {'offset': 10000});
      }
      return null;
    };
    await uploader(s2).upload(tar, 'c1');
    expect(s2.received.toBytes(), bytes);
  });

  test('an old grant: start again with the same body (resume): a new grant and the server offset', () async {
    final s = FakeServer(bytes.length);
    s.onPiece = (req) {
      if (s.pieces.length == 2 && s.grant == 1) {
        s.grant = 99; // the grant ran out
        return null;
      }
      return null;
    };
    await uploader(s).upload(tar, 'c1');
    expect(s.starts.length, 2);
    expect(s.starts[1], s.starts[0]);
    expect(s.received.toBytes(), bytes);
  });

  test('resume after the app was closed: the server offset, only the rest is sent', () async {
    final s = FakeServer(bytes.length)..offset = 20000;
    s.received.add(bytes.sublist(0, 20000));
    await uploader(s).upload(tar, 'c1');
    expect(s.pieces.single.headers['Upload-Offset'], '20000');
    expect(s.received.toBytes(), bytes);
  });

  test('a server that refuses: an error after a few tries, no endless loop', () async {
    final s = FakeServer(bytes.length)..onPiece = (req) => (500, {'detail': 'down'});
    await expectLater(uploader(s).upload(tar, 'c1'), throwsA(isA<ApiException>()));
    expect(s.pieces.length, lessThanOrEqualTo(4));
  });

  test('notes are one line of at most 500 characters', () {
    expect(noteLine('  a\n b\t c  '), 'a b c');
    expect(noteLine('x' * 600).length, 500);
    expect(CaptureUploader.startBody('c1', 1, 'h').containsKey('location_note'), isFalse);
  });

  group('capture view zoom (#721)', () {
    test('a few far points do not zoom the view out: 90 % of the points stay in view', () {
      final xs = [for (var i = 0; i < 100; i++) (i % 10).toDouble()];
      final zs = [for (var i = 0; i < 100; i++) (i ~/ 10).toDouble()];
      final plain = robustView(xs, zs, [5, 5]);
      xs.addAll([500, -400, 300]);
      zs.addAll([-600, 450, 200]);
      final v = robustView(xs, zs, [5, 5]);
      expect(v.span, lessThan(15));
      expect(v.span, closeTo(plain.span, 1.5));
      expect(robustView(xs, zs, [5, 5], keep: 1).span, greaterThan(1000)); // all points: the old zoom
    });

    test('the phone is always in view, and the view is at least 4 m across', () {
      final v = robustView([0, 1, 2], [0, 1, 2], [30, 0]);
      expect(v.cx - v.span / 2, lessThanOrEqualTo(0));
      expect(v.cx + v.span / 2, greaterThanOrEqualTo(30));
      expect(robustView([0], [0], [0, 0]).span, 4);
    });

    test('zoom changes are smooth: the shown view moves to the target over about a second', () {
      var now = DateTime(2026);
      final z = ZoomSmoother(tau: 0.8, clock: () => now);
      expect(z.step(const CaptureViewBox(0, 0, 10)).span, 10); // the first view at once
      now = now.add(const Duration(milliseconds: 500));
      final a = z.step(const CaptureViewBox(0, 0, 30)).span;
      expect(a, greaterThan(10));
      expect(a, lessThan(30 - 5)); // not a jump
      expect(z.settledAt(const CaptureViewBox(0, 0, 30)), isFalse);
      for (var i = 0; i < 20; i++) {
        now = now.add(const Duration(milliseconds: 500));
        z.step(const CaptureViewBox(0, 0, 30));
      }
      expect(z.settledAt(const CaptureViewBox(0, 0, 30)), isTrue);
    });
  });
}
