import 'dart:io';

import 'package:photo_manager/photo_manager.dart';

import '../core/dedup_engine.dart';
import '../models/media_fingerprint.dart';
import 'local_cache_service.dart';
import 'media_fingerprinter.dart';
import 'onedrive_service.dart';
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
/// 2) Cola de subida a OneDrive (Nuevos + Reemplazos superiores) + upsert en Supabase
/// 3) Borrado nativo por lotes de archivos verificados + limpieza de caché
/// 4) Sincronización incremental /delta de OneDrive
class SyncOrchestrator {
  SyncOrchestrator({
    required this.engine,
    required this.photoLibrary,
    required this.fingerprinter,
    required this.cache,
    this.oneDrive,
    this.supabaseIndex,
  });

  final DedupEngine engine;
  final PhotoLibraryService photoLibrary;
  final MediaFingerprinter fingerprinter;
  final LocalCacheService cache;
  final OneDriveService? oneDrive;
  final SupabaseIndexService? supabaseIndex;

  /// Construye la ruta remota ordenada por año y mes en OneDrive:
  /// `Nomoredupes/YYYY/MM/<fileName>`
  static String buildRemotePath(MediaFingerprint media) {
    final dt = media.capturedAt ?? DateTime.now();
    final year = dt.year.toString().padLeft(4, '0');
    final month = dt.month.toString().padLeft(2, '0');
    final safeName = media.fileName.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
    return 'Nomoredupes/$year/$month/$safeName';
  }

  /// Filtra los elementos que deben subir a OneDrive (🔵 Nuevos y 🟡 Reemplazos).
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

  /// Escanea la fototeca local y compara cada archivo contra el índice en Supabase.
  Future<List<DedupEvaluation>> scanLibrary({
    int pageSize = 100,
    void Function(SyncProgress progress)? onProgress,
  }) async {
    final granted = await photoLibrary.requestPermission();
    if (!granted) {
      throw StateError('Permiso de fototeca denegado en iOS.');
    }

    final assets = await photoLibrary.fetchRecentAssets(pageSize: pageSize);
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

      final cloudCandidates = supabaseIndex != null
          ? await supabaseIndex!.findSimilarMedia(fp)
          : const <MediaFingerprint>[];

      final eval = engine.evaluate(local: fp, cloudIndex: cloudCandidates);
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

  /// Sube a OneDrive la cola de archivos nuevos o reemplazos superiores y
  /// registra sus huellas en Supabase.
  Future<List<DedupEvaluation>> processUploadQueue({
    required List<DedupEvaluation> evaluations,
    String deviceLabel = 'iPhone',
    void Function(SyncProgress progress)? onProgress,
  }) async {
    if (oneDrive == null || supabaseIndex == null) {
      throw StateError('OneDrive y Supabase deben estar configurados.');
    }

    final queue = selectUploadQueue(evaluations);
    final updated = List<DedupEvaluation>.from(evaluations);

    for (var i = 0; i < queue.length; i++) {
      final item = queue[i];
      onProgress?.call(
        SyncProgress(
          processed: i,
          total: queue.length,
          currentFileName: item.localMedia.fileName,
          stage: 'Subiendo a OneDrive',
        ),
      );

      final asset = await AssetEntity.fromId(item.localMedia.localAssetId);
      final File? file = await (asset?.originFile ?? asset?.file);
      if (file == null || !await file.exists()) continue;

      final remotePath = buildRemotePath(item.localMedia);
      final driveItem = await oneDrive!.uploadFile(
        file: file,
        remotePath: remotePath,
      );

      final itemId = driveItem['id']?.toString() ?? remotePath;
      final cloudRecord = item.localMedia.copyWith(
        onedriveItemId: itemId,
        onedrivePath: '/$remotePath',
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
          reason: 'Subido e indexado en OneDrive (/$remotePath).',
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

  /// Ejecuta una sincronización incremental contra OneDrive (/delta) y persiste el nuevo deltaLink.
  Future<int> syncOneDriveDelta() async {
    if (oneDrive == null || supabaseIndex == null) {
      throw StateError('OneDrive y Supabase deben estar configurados.');
    }

    final currentLink = await supabaseIndex!.getDeltaLink();
    final payload = await oneDrive!.fetchDelta(deltaLink: currentLink);
    final items = (payload['value'] as List<dynamic>? ?? const []);
    final nextDeltaLink = payload['@odata.deltaLink'] as String?;

    if (nextDeltaLink != null && nextDeltaLink.isNotEmpty) {
      await supabaseIndex!.saveDeltaLink(nextDeltaLink);
    }
    return items.length;
  }
}
