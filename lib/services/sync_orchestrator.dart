import 'dart:io';

import 'package:photo_manager/photo_manager.dart';

import '../core/dedup_engine.dart';
import '../models/media_fingerprint.dart';
import 'google_drive_service.dart';
import 'local_cache_service.dart';
import 'media_fingerprinter.dart';
import 'photo_library_service.dart';
import 'supabase_index_service.dart';

/// Progreso reportado durante el escaneo de la fototeca o la cola de subida.
class SyncProgress {
  const SyncProgress({
    required this.processed,
    required this.total,
    required this.currentFileName,
    this.stage = '',
  });

  final int processed;
  final int total;
  final String currentFileName;
  final String stage;

  double get fraction => total == 0 ? 0 : (processed / total).clamp(0.0, 1.0);
}

/// Orquesta el flujo completo:
/// 1) Escaneo de fototeca iOS + caché SQLite + consulta a Supabase + DedupEngine
/// 2) Cola de subida a Google Drive (Nuevos + Reemplazos superiores) + upsert en Supabase
/// 3) Borrado nativo por lotes de archivos verificados + limpieza de caché
/// 4) Sincronización incremental /changes de Google Drive
class SyncOrchestrator {
  SyncOrchestrator({
    required this.engine,
    required this.photoLibrary,
    required this.fingerprinter,
    required this.cache,
    this.googleDrive,
    this.supabaseIndex,
  });

  final DedupEngine engine;
  final PhotoLibraryService photoLibrary;
  final MediaFingerprinter fingerprinter;
  final LocalCacheService cache;
  final GoogleDriveService? googleDrive;
  final SupabaseIndexService? supabaseIndex;

  /// Construye la ruta remota en Google Drive usando la fecha original de captura:
  /// `YYYY/MM/YYYYMMDD_HHMMSS.<ext>` (sin prefijo Nomoredupes).
  static String buildRemotePath(MediaFingerprint media) {
    final dt = media.capturedAt ?? DateTime.now();
    final year = dt.year.toString().padLeft(4, '0');
    final month = dt.month.toString().padLeft(2, '0');
    final day = dt.day.toString().padLeft(2, '0');
    final hour = dt.hour.toString().padLeft(2, '0');
    final minute = dt.minute.toString().padLeft(2, '0');
    final second = dt.second.toString().padLeft(2, '0');

    final dotIdx = media.fileName.lastIndexOf('.');
    final ext = (dotIdx != -1 && dotIdx < media.fileName.length - 1)
        ? media.fileName.substring(dotIdx)
        : (media.mediaType == MediaType.video ? '.mov' : '.jpg');

    return '$year/$month/$year$month${day}_$hour$minute$second$ext';
  }

  /// Filtra los elementos que deben subir a Google Drive (🔵 Nuevos y 🟡 Reemplazos).
  static List<DedupEvaluation> selectUploadQueue(
    List<DedupEvaluation> evaluations,
  ) {
    return evaluations
        .where(
          (e) =>
              e.status == DedupStatus.newUnique ||
              e.status == DedupStatus.superiorReplacementAvailable,
        )
        .toList();
  }

  /// Escanea la totalidad de la fototeca local y compara cada archivo contra Supabase.
  Future<List<DedupEvaluation>> scanLibrary({
    void Function(SyncProgress progress)? onProgress,
  }) async {
    final granted = await photoLibrary.requestPermission();
    if (!granted) {
      throw StateError('Permiso de fototeca denegado en iOS.');
    }

    final assets = await photoLibrary.fetchAllAssets();

    // Descargamos el índice de la nube en UNA sola llamada HTTP para evitar
    // cientos de sockets abiertos en iOS (Bad file descriptor) y acelerar 100x.
    onProgress?.call(
      SyncProgress(
        processed: 0,
        total: assets.length,
        currentFileName: 'Descargando índice de la nube...',
        stage: 'Conectando',
      ),
    );
    final cloudIndex = supabaseIndex != null
        ? await supabaseIndex!.fetchAllCloudMedia(limit: 10000)
        : const <MediaFingerprint>[];

    final results = <DedupEvaluation>[];

    for (var i = 0; i < assets.length; i++) {
      final asset = assets[i];
      onProgress?.call(
        SyncProgress(
          processed: i,
          total: assets.length,
          currentFileName: asset.title ?? asset.id,
          stage: 'Analizando huellas',
        ),
      );

      final fp = await fingerprinter.fingerprintAsset(asset);
      if (fp == null) continue;

      final eval = engine.evaluate(local: fp, cloudIndex: cloudIndex);
      results.add(eval);
    }

    onProgress?.call(
      SyncProgress(
        processed: assets.length,
        total: assets.length,
        currentFileName: 'Escaneo completado',
        stage: 'Listo',
      ),
    );
    return results;
  }

  /// Sube a Google Drive los archivos seleccionados (o toda la cola si no se
  /// especifica `selectedAssetIds`) y registra sus huellas en Supabase.
  Future<List<DedupEvaluation>> processUploadQueue({
    required List<DedupEvaluation> evaluations,
    Set<String>? selectedAssetIds,
    String deviceLabel = 'iPhone',
    void Function(SyncProgress progress)? onProgress,
  }) async {
    if (googleDrive == null || supabaseIndex == null) {
      throw StateError('Google Drive y Supabase deben estar configurados.');
    }

    final queue = selectedAssetIds != null && selectedAssetIds.isNotEmpty
        ? evaluations
            .where((e) => selectedAssetIds.contains(e.localMedia.localAssetId))
            .toList()
        : selectUploadQueue(evaluations);
    final updated = List<DedupEvaluation>.from(evaluations);

    for (var i = 0; i < queue.length; i++) {
      final item = queue[i];
      onProgress?.call(
        SyncProgress(
          processed: i,
          total: queue.length,
          currentFileName: item.localMedia.fileName,
          stage: 'Subiendo a Google Drive',
        ),
      );

      final asset = await AssetEntity.fromId(item.localMedia.localAssetId);
      final File? file = await (asset?.originFile ?? asset?.file);
      if (file == null || !await file.exists()) continue;

      final remotePath = buildRemotePath(item.localMedia);
      final driveItem = await googleDrive!.uploadFile(
        file: file,
        remotePath: remotePath,
      );

      final itemId = driveItem['id']?.toString() ?? remotePath;
      final cloudRecord = item.localMedia.copyWith(
        cloudItemId: itemId,
        cloudPath: '/$remotePath',
      );

      await supabaseIndex!.upsertCloudMedia(
        cloudRecord,
        uploadedFromDevice: deviceLabel,
      );

      final idx = updated.indexWhere(
        (e) => e.localMedia.localAssetId == item.localMedia.localAssetId,
      );
      if (idx != -1) {
        updated[idx] = DedupEvaluation(
          localMedia: item.localMedia,
          matchedCloudMedia: cloudRecord,
          status: DedupStatus.backedUpSafeToDelete,
          reason: 'Subido e indexado en Google Drive (/$remotePath).',
          hammingDistance: 0,
          matchLayer: 'uploaded_now',
        );
      }
    }

    onProgress?.call(
      SyncProgress(
        processed: queue.length,
        total: queue.length,
        currentFileName: 'Subida finalizada',
        stage: 'Listo',
      ),
    );
    return updated;
  }

  /// Borra por lotes en PhotoKit los archivos seleccionados y limpia el caché local.
  Future<List<String>> deleteVerifiedBatch(List<String> assetIds) async {
    final deleted = await photoLibrary.deleteBatchByIds(assetIds);
    if (deleted.isNotEmpty) {
      await cache.deleteByAssetIds(deleted);
    }
    return deleted;
  }

  /// Ejecuta una sincronización incremental contra Google Drive (/changes) y persiste el token.
  Future<int> syncGoogleDriveChanges() async {
    if (googleDrive == null || supabaseIndex == null) {
      throw StateError('Google Drive y Supabase deben estar configurados.');
    }

    final currentToken = await supabaseIndex!.getSyncToken();
    final payload = await googleDrive!.fetchChanges(pageToken: currentToken);
    final changes = (payload['changes'] as List<dynamic>? ?? const []);
    final nextToken = (payload['newStartPageToken'] ??
        payload['nextPageToken']) as String?;

    if (nextToken != null && nextToken.isNotEmpty) {
      await supabaseIndex!.saveSyncToken(nextToken);
    }
    return changes.length;
  }
}
