import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../api/api_client.dart';
import '../platform/platform_probe.dart';
import '../queue/telemetry_queue.dart';
import 'app_exclusions.dart';

/// Captures screens, stores them on disk until uploaded, then pushes them the
/// way the live server expects:
///   POST /screenshots/initiate -> POST /screenshots/{id}/upload (multipart)
///   -> POST /screenshots/{id}/complete, or /failed once we give up.
class ScreenshotUploader {
  ScreenshotUploader({required this.probe, required this.queue});

  final PlatformProbe probe;
  final TelemetryQueue queue;
  final _uuid = const Uuid();

  /// A screenshot the server keeps refusing is reported as failed and dropped
  /// after this many tries, so one bad file never blocks the rest.
  static const maxAttempts = 5;

  /// Called after every successful capture with the app shown on each monitor
  /// (in monitor order; an entry is null where the app could not be named).
  void Function(List<String?> apps)? onCaptured;

  /// Called after each upload pass: null when everything went up, otherwise
  /// the server's reason for the last failure.
  void Function(String? error)? onUploadResult;

  /// Appends a line to `upload.log` next to the queue (no tokens or URLs).
  Future<void> _log(String line) async {
    try {
      final base = await getApplicationSupportDirectory();
      final f = File(p.join(base.path, 'upload.log'));
      if (await f.exists() && await f.length() > 200 * 1024) {
        await f.rename(p.join(base.path, 'upload.old.log'));
      }
      await File(f.path)
          .writeAsString('${DateTime.now().toIso8601String()} $line\n', mode: FileMode.append);
    } catch (_) {
      // Logging must never break uploading.
    }
  }

  Future<Directory> _dir() async {
    final base = await getApplicationSupportDirectory();
    final d = Directory(p.join(base.path, 'screenshots'));
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  Future<int> captureNow({int quality = 70}) async {
    List<CapturedScreen> screens;
    try {
      screens = await probe.captureScreens(
        quality: quality,
        excludeAppPrefixes: localExcludedAppPrefixes,
      );
    } catch (e) {
      throw Exception('Screenshot failed: $e');
    }
    if (screens.isEmpty) return 0;
    final dir = await _dir();
    for (final s in screens) {
      final id = _uuid.v4();
      final file = File(p.join(dir.path, '$id.jpg'));
      await file.writeAsBytes(s.bytes, flush: true);
      await queue.addPendingScreenshot(
        uuid: id,
        path: file.path,
        width: s.width,
        height: s.height,
        capturedAt: s.capturedAt,
      );
    }
    await probe.showCaptureNotice(screens.length);
    onCaptured?.call([for (final s in screens) s.app]);
    return screens.length;
  }

  /// Uploads everything pending. Stops at the first network or sign-in error
  /// so the next sync retries; anything else is recorded, retried a few
  /// times, then reported to the server as failed and dropped.
  Future<void> uploadPending(ApiClient api) async {
    String? lastError;
    try {
      for (final row in await queue.pendingScreenshots()) {
        final id = row['uuid'] as String;
        final attempts = (row['attempts'] as int?) ?? 0;
        final file = File(row['path'] as String);
        if (!await file.exists()) {
          await _log('$id dropped: image file is missing');
          await queue.markScreenshotUploaded(id);
          continue;
        }
        var serverId = id;
        var step = 'initiate';
        try {
          final bytes = await file.readAsBytes();
          final meta = {
            'screenshot_uuid': id,
            'captured_at': row['captured_at'],
            'screen_width': row['width'],
            'screen_height': row['height'],
            'size_bytes': bytes.length,
            'mime_type': 'image/jpeg',
          };
          final init = await api.initiateScreenshot(meta);
          final nested = init['screenshot'];
          serverId = (init['screenshot_uuid'] ??
                  init['uuid'] ??
                  init['id'] ??
                  (nested is Map ? nested['uuid'] ?? nested['screenshot_uuid'] ?? nested['id'] : null) ??
                  id)
              .toString();

          step = 'upload';
          final url = init['upload_url']?.toString();
          await api.uploadScreenshot(
            url != null && url.isNotEmpty ? url : '/screenshots/$serverId/upload',
            bytes,
            method: (init['upload_method'] ?? init['method'] ?? 'POST').toString().toUpperCase(),
            fields: {
              'screenshot_uuid': id,
              'mime_type': 'image/jpeg',
              if (row['captured_at'] != null) 'captured_at': '${row['captured_at']}',
            },
            headers: {
              if (init['headers'] is Map)
                for (final e in (init['headers'] as Map).entries) '${e.key}': '${e.value}',
            },
          );

          step = 'complete';
          await api.completeScreenshot(serverId, {'size_bytes': bytes.length, 'mime_type': 'image/jpeg'});
          await queue.markScreenshotUploaded(id);
          await file.delete();
          await _log('$id uploaded');
        } on ApiException catch (e) {
          if (e.code == 'network_error' || e.isAuthError) {
            lastError = e.code == 'network_error' ? 'Offline: will retry' : e.message;
            await _log('$id $step paused: ${e.code} ${e.message}');
            rethrow;
          }
          lastError = '$step failed (${e.status ?? '-'} ${e.code}): ${e.message}';
          await _log('$id $lastError [attempt ${attempts + 1}/$maxAttempts]');
          if (attempts + 1 >= maxAttempts) {
            try {
              await api.failScreenshot(serverId, '$step: ${e.code}');
            } on ApiException catch (_) {
              // Best effort; we drop it locally either way.
            }
            await queue.markScreenshotUploaded(id);
            await file.delete();
            await _log('$id dropped after $maxAttempts attempts, reported as failed');
          } else {
            await queue.bumpScreenshotAttempt(id);
          }
        }
      }
    } finally {
      onUploadResult?.call(lastError);
    }
  }
}
