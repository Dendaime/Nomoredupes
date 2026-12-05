import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/media_fingerprint.dart';

/// Caché local SQLite indexado por PHAsset.localIdentifier para evitar
/// recalcular SHA-256, EXIF y dHash en cada escaneo de la fototeca.
class LocalCacheService {
  LocalCacheService({Database? database}) : _db = database;

  static const _table = 'local_media_cache';
  static const _aiTagsTable = 'ai_tags_cache';
  Database? _db;

  Future<Database> _getDb() async {
    if (_db != null) return _db!;
    final dbPath = await getDatabasesPath();
    final fullPath = p.join(dbPath, 'nomoredupes_cache.db');
    _db = await openDatabase(
      fullPath,
      version: 2,
      onCreate: (db, version) async {
        await db.execute('''
          create table $_table (
            local_asset_id text primary key,
            modified_at_ms int not null,
            file_name text not null,
            media_type text not null,
            size_bytes int not null,
            width int not null,
            height int not null,
            duration_sec real,
            sha256 text not null,
            phash_primary int,
            phash_frame_15 int,
            phash_frame_85 int,
            has_exif int not null default 0,
            camera_model text,
            captured_at_ms int,
            quality_score int not null default 0
          )
        ''');
        await db.execute('''
          create table $_aiTagsTable (
            local_asset_id text primary key,
            tag text not null
          )
        ''');
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await db.execute('''
            create table if not exists $_aiTagsTable (
              local_asset_id text primary key,
              tag text not null
            )
          ''');
        }
      },
    );
    return _db!;
  }

  /// Devuelve la huella cacheada solo si coincide el `modifiedAtMs` del asset.
  Future<MediaFingerprint?> getByAssetId(
    String assetId, {
    required int modifiedAtMs,
  }) async {
    final db = await _getDb();
    final rows = await db.query(
      _table,
      where: 'local_asset_id = ? and modified_at_ms = ?',
      whereArgs: [assetId, modifiedAtMs],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final cachedName = (row['file_name'] as String?)?.trim() ?? '';
    if (cachedName.isEmpty) return null;
    return MediaFingerprint(
      localAssetId: row['local_asset_id'] as String,
      fileName: row['file_name'] as String,
      mediaType:
          row['media_type'] == 'video' ? MediaType.video : MediaType.image,
      sizeBytes: row['size_bytes'] as int,
      width: row['width'] as int,
      height: row['height'] as int,
      durationSec: (row['duration_sec'] as num?)?.toDouble(),
      sha256: row['sha256'] as String,
      phashPrimary: row['phash_primary'] as int?,
      phashFrame15: row['phash_frame_15'] as int?,
      phashFrame85: row['phash_frame_85'] as int?,
      hasExif: (row['has_exif'] as int) == 1,
      cameraModel: row['camera_model'] as String?,
      capturedAt: row['captured_at_ms'] != null
          ? DateTime.fromMillisecondsSinceEpoch(row['captured_at_ms'] as int)
          : null,
      qualityScore: row['quality_score'] as int,
    );
  }

  Future<void> upsert(
    MediaFingerprint fingerprint, {
    required int modifiedAtMs,
  }) async {
    final db = await _getDb();
    await db.insert(
      _table,
      {
        'local_asset_id': fingerprint.localAssetId,
        'modified_at_ms': modifiedAtMs,
        'file_name': fingerprint.fileName,
        'media_type':
            fingerprint.mediaType == MediaType.video ? 'video' : 'image',
        'size_bytes': fingerprint.sizeBytes,
        'width': fingerprint.width,
        'height': fingerprint.height,
        'duration_sec': fingerprint.durationSec,
        'sha256': fingerprint.sha256,
        'phash_primary': fingerprint.phashPrimary,
        'phash_frame_15': fingerprint.phashFrame15,
        'phash_frame_85': fingerprint.phashFrame85,
        'has_exif': fingerprint.hasExif ? 1 : 0,
        'camera_model': fingerprint.cameraModel,
        'captured_at_ms': fingerprint.capturedAt?.millisecondsSinceEpoch,
        'quality_score': fingerprint.qualityScore,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<Map<String, String>> loadAllAiTags() async {
    final db = await _getDb();
    final rows = await db.query(_aiTagsTable);
    return {
      for (final row in rows)
        row['local_asset_id'] as String: row['tag'] as String,
    };
  }

  Future<void> saveAiTags(Map<String, String> tags) async {
    if (tags.isEmpty) return;
    final db = await _getDb();
    final batch = db.batch();
    for (final entry in tags.entries) {
      batch.insert(
        _aiTagsTable,
        {'local_asset_id': entry.key, 'tag': entry.value},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  Future<void> deleteByAssetIds(List<String> assetIds) async {
    if (assetIds.isEmpty) return;
    final db = await _getDb();
    final batch = db.batch();
    for (final id in assetIds) {
      batch.delete(_table, where: 'local_asset_id = ?', whereArgs: [id]);
      batch.delete(_aiTagsTable, where: 'local_asset_id = ?', whereArgs: [id]);
    }
    await batch.commit(noResult: true);
  }

  Future<int> count() async {
    final db = await _getDb();
    final result = await db.rawQuery('select count(*) as total from $_table');
    return Sqflite.firstIntValue(result) ?? 0;
  }

  Future<void> clear() async {
    final db = await _getDb();
    await db.delete(_table);
  }
}
