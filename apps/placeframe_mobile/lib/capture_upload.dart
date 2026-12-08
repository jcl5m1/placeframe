import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'capture.dart';
import 'capture_status.dart';

// A capture kept on the device, with its upload and server status (saved next to the capture as `<id>.json`). The
// files are small and are read and written at once: the capture list asks for the status every second.
class LocalCapture {
  LocalCapture(this.json);
  final Map<String, dynamic> json;
  String get id => json['id'] as String;
  String get name => json['name'] as String;
  String? get status => json['status'] as String?;
  String get notes => (json['notes'] as String?) ?? '';
  bool get safeToDelete => json['safe_to_delete'] == true;
  bool get uploaded {
    if (json['sent_complete'] == true) return true;
    final up = json['up'] as Map<String, dynamic>?;
    return up != null && (up['complete'] == true || up['state'] == 'uploaded' || up['state'] == 'verifying');
  }

  static Future<List<LocalCapture>> all() async {
    final root = await CaptureSession.root();
    final files = root.listSync().whereType<File>().where((f) => f.path.endsWith('.json')).toList();
    final list = [for (final f in files) LocalCapture(jsonDecode(f.readAsStringSync()) as Map<String, dynamic>)];
    list.sort((a, b) => (b.json['recorded_at'] as String).compareTo(a.json['recorded_at'] as String));
    return list;
  }

  Future<void> save() async =>
      File('${(await CaptureSession.root()).path}/$id.json').writeAsStringSync(jsonEncode(json));
}

// The notes as the server takes them: one line, at most 500 characters.
String noteLine(String text) {
  final one = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return one.length > 500 ? one.substring(0, 500) : one;
}

// Wi-Fi only (#601): the phone capture upload runs only on an unmetered network with internet (MainActivity.kt).
Future<bool> unmeteredNetwork() async {
  try {
    return await const MethodChannel('placeframe/network').invokeMethod<bool>('unmetered') ?? false;
  } on MissingPluginException {
    return true; // not on a phone (unit tests)
  }
}

// The work of the capture list that needs no screen (#718, #728): the server status of the uploaded captures (one
// request for all), the mark "safe to delete" on the confirmed served state, the automatic delete when the setting
// is on, and the notes that could not be sent before.
class CaptureSync {
  CaptureSync(this.api, {Future<void> Function(String id)? delete}) : delete = delete ?? CaptureSession.delete;
  final PlaceframeApi api;
  final Future<void> Function(String id) delete;

  // Asks for the status of [captures] that need it, saves the changes. With [autoDelete], deletes the captures whose
  // map is served. Returns the names of the deleted captures.
  Future<List<String>> poll(List<LocalCapture> captures, {required bool autoDelete, Set<String> skip = const {}}) async {
    final pending = captures.where((c) => !skip.contains(c.id) && needsPoll(c.json)).toList();
    if (pending.isNotEmpty) {
      final answer = await api.uploadStatus(pending.map((c) => c.json['upload_id'] as String));
      final byId = {
        for (final u in (answer['uploads'] as List? ?? const []))
          if (u is Map<String, dynamic> && u['id'] is String) u['id'] as String: u,
      };
      for (final c in pending) {
        final u = byId[c.json['upload_id']];
        if (u != null && applyUploadStatus(c.json, u, held: answer['held'])) await c.save();
      }
    }
    for (final c in captures.where((c) => c.json['notes_dirty'] == true && c.json['upload_id'] != null)) {
      try {
        await api.uploadInfo(c.json['upload_id'] as String, {'location_note': noteLine(c.notes)});
        c.json.remove('notes_dirty');
        await c.save();
      } catch (e) {
        debugPrint('PF: capture ${c.id}: notes not sent: $e');
      }
    }
    final deleted = <String>[];
    if (autoDelete) {
      for (final c in captures.where((c) => !skip.contains(c.id) && c.safeToDelete && isServed(c.json['up'] as Map<String, dynamic>?))) {
        await delete(c.id);
        debugPrint('PF: capture ${c.id} deleted by itself: its map ${c.json['map_id']} is served');
        deleted.add(c.name);
      }
    }
    return deleted;
  }

  // Saves new notes for [c]; sends them at once when the capture is uploaded (else with the upload, or at the next
  // poll when the network failed).
  Future<void> setNotes(LocalCapture c, String text) async {
    c.json['notes'] = text.trim();
    c.json['notes_dirty'] = true;
    await c.save();
    if (c.json['upload_id'] == null) {
      c.json.remove('notes_dirty');
      await c.save();
      return;
    }
    try {
      await api.uploadInfo(c.json['upload_id'] as String, {'location_note': noteLine(c.notes)});
      c.json.remove('notes_dirty');
      await c.save();
    } catch (e) {
      debugPrint('PF: capture ${c.id}: notes not sent: $e');
    }
  }
}

// Sends a phone capture tar with the map-updater's upload API, as the web upload page does (#728): one POST to start
// (or to resume: the same body gives the same upload id and the server's offset), then pieces of 8 MiB to the
// storage URL of the answer. The server then checks the tar and builds or merges the map by the capture's GPS.
class CaptureUploader {
  CaptureUploader(this.api, {this.pieceSize = piece});
  final PlaceframeApi api;
  final int pieceSize;

  // The storage takes pieces of the same size (5 MiB or more), the last one can be shorter.
  static const piece = 8 * 1024 * 1024;
  static const _tries = 4;

  // The body of the start request. [captureId] is stable: with the file name and the size it is the resume key.
  static Map<String, dynamic> startBody(String captureId, int size, String sha256, {String notes = '', String? name}) => {
        'filename': '$captureId.tar',
        'size': size,
        'sha256': sha256,
        'source': 'phone',
        'client': 'placeframe_mobile',
        'last_modified': captureId,
        'store': 'r2',
        'map_id': 'gps', // the server picks the user's nearest map (500 m), else it makes a new map
        if (name != null && name.trim().isNotEmpty) 'new_name': name.trim(), // the name of a new map
        if (noteLine(notes).isNotEmpty) 'location_note': noteLine(notes),
      };

  // Uploads [tar]; returns the upload id. [onStart] gets the id as soon as the server gives it (it is saved with the
  // capture). [onProgress]: bytes the server has, of all. [sha256]: the hex SHA-256 of the tar when it is known.
  Future<String> upload(File tar, String captureId,
      {String notes = '',
      String? name,
      String? sha256,
      void Function(String id, String sha256)? onStart,
      void Function(int sent, int total)? onProgress}) async {
    final size = await tar.length();
    final hash = sha256 ?? (await sha256Of(tar));
    var start = await api.startUpload(startBody(captureId, size, hash, notes: notes, name: name));
    final id = start['id'] as String;
    onStart?.call(id, hash);
    var offset = (start['offset'] as num?)?.toInt() ?? 0;
    onProgress?.call(offset, size);
    final file = await tar.open();
    try {
      var failures = 0;
      while (offset < size) {
        final r2 = start['r2'] as Map<String, dynamic>?;
        if (r2 == null) throw ApiException(0, 'The server gave no storage address for the upload.');
        await file.setPosition(offset);
        final bytes = await file.read(offset + pieceSize > size ? size - offset : pieceSize);
        final (code, answer) = await api.uploadPiece(
            r2['url'] as String, r2['grant'] as String, offset, bytes, sha256Bytes(bytes));
        if (code == 200) {
          offset = (answer['offset'] as num?)?.toInt() ?? offset + bytes.length;
          failures = 0;
          onProgress?.call(offset, size);
          if (answer['complete'] == true) break;
          continue;
        }
        if (++failures >= _tries) throw ApiException(code, 'The upload stopped: HTTP $code ${answer['detail'] ?? ''}'.trim());
        if (code == 409 && answer['offset'] is num) {
          offset = (answer['offset'] as num).toInt(); // the server has another offset: go on from there
        } else if (code == 422) {
          // the piece arrived damaged: send it again
        } else {
          // An old grant (401, 403) or another error: start again; the server gives its offset and a new grant.
          start = await api.startUpload(startBody(captureId, size, hash, notes: notes, name: name));
          offset = (start['offset'] as num?)?.toInt() ?? offset;
        }
        onProgress?.call(offset, size);
      }
    } finally {
      await file.close();
    }
    return id;
  }

  static Future<String> sha256Of(File f) async => (await sha256.bind(f.openRead()).first).toString();
  static String sha256Bytes(List<int> b) => sha256.convert(b).toString();
}
