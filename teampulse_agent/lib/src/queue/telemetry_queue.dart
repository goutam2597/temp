import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:synchronized/synchronized.dart';
import 'package:uuid/uuid.dart';

class QueueItem {
  QueueItem({required this.uuid, required this.kind, required this.payload, this.attempts = 0});

  final String uuid;
  final String kind; // activity | clock_out | break_start | break_end | ...
  final Map<String, dynamic> payload;
  final int attempts;

  Map<String, dynamic> toJson() => {'uuid': uuid, 'kind': kind, 'payload': payload};
}

/// Offline-first queue. Everything the tracker produces is written here first
/// and drained to `/sync/batch` when the server is reachable.
class TelemetryQueue {
  TelemetryQueue({String? dbPathOverride}) : _dbPathOverride = dbPathOverride;

  final String? _dbPathOverride;
  final _lock = Lock();
  final _uuid = const Uuid();
  Database? _db;

  Future<void> open() async {
    if (_db != null) return;
    sqfliteFfiInit();
    final dir = _dbPathOverride ?? p.join((await getApplicationSupportDirectory()).path, 'teampulse.db');
    _db = await databaseFactoryFfi.openDatabase(
      dir,
      options: OpenDatabaseOptions(
        version: 1, // PRAGMA user_version = 1
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE telemetry_queue (
              uuid TEXT PRIMARY KEY,
              kind TEXT NOT NULL,
              payload TEXT NOT NULL,
              attempts INTEGER NOT NULL DEFAULT 0,
              created_at TEXT NOT NULL,
              batch_uuid TEXT
            )''');
          await db.execute('''
            CREATE TABLE pending_screenshots (
              uuid TEXT PRIMARY KEY,
              path TEXT NOT NULL,
              width INTEGER,
              height INTEGER,
              captured_at TEXT NOT NULL,
              uploaded INTEGER NOT NULL DEFAULT 0,
              attempts INTEGER NOT NULL DEFAULT 0
            )''');
        },
      ),
    );
  }

  Database get _d {
    final db = _db;
    if (db == null) throw StateError('TelemetryQueue.open() was not called');
    return db;
  }

  Future<String> enqueue(String kind, Map<String, dynamic> payload) => _lock.synchronized(() async {
        final id = _uuid.v4();
        await _d.insert('telemetry_queue', {
          'uuid': id,
          'kind': kind,
          'payload': jsonEncode(payload),
          'created_at': DateTime.now().toUtc().toIso8601String(),
        });
        return id;
      });

  Future<int> depth() async {
    final r = await _d.rawQuery('SELECT COUNT(*) AS c FROM telemetry_queue');
    return (r.first['c'] as int?) ?? 0;
  }

  Future<bool> hasPending(String kind) async {
    final r = await _d.rawQuery('SELECT 1 FROM telemetry_queue WHERE kind = ? LIMIT 1', [kind]);
    return r.isNotEmpty;
  }

  /// Claims up to [max] items for upload under a new batch uuid.
  Future<({String batchUuid, List<QueueItem> items})?> nextBatch(int max) =>
      _lock.synchronized(() async {
        final rows = await _d.query('telemetry_queue',
            where: 'batch_uuid IS NULL', orderBy: 'created_at ASC', limit: max);
        if (rows.isEmpty) return null;
        final batch = _uuid.v4();
        final ids = rows.map((r) => r['uuid'] as String).toList();
        await _d.rawUpdate(
          'UPDATE telemetry_queue SET batch_uuid = ? WHERE uuid IN (${List.filled(ids.length, '?').join(',')})',
          [batch, ...ids],
        );
        return (
          batchUuid: batch,
          items: [
            for (final r in rows)
              QueueItem(
                uuid: r['uuid'] as String,
                kind: r['kind'] as String,
                payload: jsonDecode(r['payload'] as String) as Map<String, dynamic>,
                attempts: r['attempts'] as int,
              ),
          ],
        );
      });

  /// Server accepted the batch.
  Future<void> handleBatch(String batchUuid) =>
      _lock.synchronized(() => _d.delete('telemetry_queue', where: 'batch_uuid = ?', whereArgs: [batchUuid]));

  /// Upload failed: make the items eligible again and count the attempt.
  Future<void> releaseBatch(String batchUuid) => _lock.synchronized(() => _d.rawUpdate(
        'UPDATE telemetry_queue SET batch_uuid = NULL, attempts = attempts + 1 WHERE batch_uuid = ?',
        [batchUuid],
      ));

  // ---- screenshots --------------------------------------------------------

  Future<void> addPendingScreenshot({
    required String uuid,
    required String path,
    required int width,
    required int height,
    required DateTime capturedAt,
  }) =>
      _d.insert('pending_screenshots', {
        'uuid': uuid,
        'path': path,
        'width': width,
        'height': height,
        'captured_at': capturedAt.toUtc().toIso8601String(),
      });

  Future<List<Map<String, Object?>>> pendingScreenshots({int limit = 10}) =>
      _d.query('pending_screenshots', where: 'uploaded = 0', orderBy: 'captured_at ASC', limit: limit);

  Future<int> pendingScreenshotCount() async {
    final r = await _d.rawQuery('SELECT COUNT(*) AS c FROM pending_screenshots WHERE uploaded = 0');
    return (r.first['c'] as int?) ?? 0;
  }

  Future<void> markScreenshotUploaded(String uuid) =>
      _d.delete('pending_screenshots', where: 'uuid = ?', whereArgs: [uuid]);

  Future<void> bumpScreenshotAttempt(String uuid) => _d.rawUpdate(
      'UPDATE pending_screenshots SET attempts = attempts + 1 WHERE uuid = ?', [uuid]);

  Future<void> close() async {
    await _db?.close();
    _db = null;
  }
}
