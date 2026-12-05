import 'dart:io';

import 'package:exif/exif.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:video_thumbnail/video_thumbnail.dart';

import '../core/dedup_engine.dart';
import '../models/media_fingerprint.dart';
import 'local_cache_service.dart';

/// Extrae las huellas de 3 capas (SHA-256 por chunks, EXIF, dHash 64-bit y
/// 3 keyframes de video al 15%/50%/85%) para un AssetEntity de PhotoKit,
/// aprovechando el caché local SQLite.
class MediaFingerprinter {
  MediaFingerprinter({
    required this.engine,
    required this.cache,
  });

  final DedupEngine engine;
  final LocalCacheService cache;

  Future<MediaFingerprint?> fingerprintAsset(AssetEntity asset) async {
    final modifiedAtMs = asset.modifiedDateTime.millisecondsSinceEpoch;
    final cached = await cache.getByAssetId(
      asset.id,
      modifiedAtMs: modifiedAtMs,
    );
    if (cached != null) return cached;

    final file = await asset.originFile ?? await asset.file;
    if (file == null || !await file.exists()) return null;

    final isVideo = asset.type == AssetType.video;
    final sizeBytes = await file.length();
    final sha256Hex = await engine.computeFileSha256Chunked(file);
    final rawTitle = asset.title?.trim();
    final fileName = (rawTitle != null && rawTitle.isNotEmpty)
        ? rawTitle
        : file.uri.pathSegments.last;

    var hasExif = false;
    String? cameraModel;
    DateTime? capturedAt = asset.createDateTime;

    int? phashPrimary;
    int? phashFrame15;
    int? phashFrame85;

    if (!isVideo) {
      // EXIF: leer metadatos de cámara sin decodificar toda la imagen
      try {
        final tags = await readExifFromFile(file);
        final make = tags['Image Make']?.printable.trim();
        final model = tags['Image Model']?.printable.trim();
        final dateOrig = tags['EXIF DateTimeOriginal']?.printable.trim();
        hasExif = (make != null && make.isNotEmpty) ||
            (model != null && model.isNotEmpty) ||
            (dateOrig != null && dateOrig.isNotEmpty);
        if (dateOrig != null && dateOrig.isNotEmpty) {
          final parsed = _parseExifDateTime(dateOrig);
          if (parsed != null) capturedAt = parsed;
        }
        if (model != null && model.isNotEmpty) {
          cameraModel =
              make != null && make.isNotEmpty && !model.startsWith(make)
                  ? '$make $model'
                  : model;
        }
      } catch (_) {
        // Algunos formatos (PNG, capturas, WebP) no contienen EXIF.
      }

      // Capa 2: usar thumbnail JPEG nativo de PhotoKit (soporta HEIC con bajo uso de RAM)
      final thumbBytes = await asset.thumbnailDataWithSize(
        const ThumbnailSize(128, 128),
        format: ThumbnailFormat.jpeg,
        quality: 85,
      );
      if (thumbBytes != null) {
        phashPrimary = engine.computeImageDHash64(thumbBytes);
      }
    } else {
      // Capa 3: extraer 3 keyframes al 15%, 50% y 85% de la duración
      final durationMs = asset.videoDuration.inMilliseconds;
      if (durationMs > 0) {
        phashFrame15 = await _videoKeyframeDHash(
          file,
          (durationMs * 0.15).round(),
        );
        phashPrimary = await _videoKeyframeDHash(
          file,
          (durationMs * 0.50).round(),
        );
        phashFrame85 = await _videoKeyframeDHash(
          file,
          (durationMs * 0.85).round(),
        );
      }

      // Fallback si el codec nativo no devuelve frame en el 50%
      if (phashPrimary == null) {
        final thumbBytes = await asset.thumbnailDataWithSize(
          const ThumbnailSize(128, 128),
          format: ThumbnailFormat.jpeg,
          quality: 85,
        );
        if (thumbBytes != null) {
          phashPrimary = engine.computeImageDHash64(thumbBytes);
        }
      }
    }

    final raw = MediaFingerprint(
      localAssetId: asset.id,
      fileName: fileName,
      mediaType: isVideo ? MediaType.video : MediaType.image,
      sizeBytes: sizeBytes,
      width: asset.width,
      height: asset.height,
      durationSec: isVideo ? asset.videoDuration.inMilliseconds / 1000.0 : null,
      sha256: sha256Hex,
      phashPrimary: phashPrimary,
      phashFrame15: phashFrame15,
      phashFrame85: phashFrame85,
      hasExif: hasExif,
      cameraModel: cameraModel,
      capturedAt: capturedAt,
    );

    final scored = raw.copyWith(
      qualityScore: engine.calculateQualityScore(raw),
    );

    await cache.upsert(scored, modifiedAtMs: modifiedAtMs);
    return scored;
  }

  Future<int?> _videoKeyframeDHash(File videoFile, int timeMs) async {
    try {
      final bytes = await VideoThumbnail.thumbnailData(
        video: videoFile.path,
        imageFormat: ImageFormat.JPEG,
        maxWidth: 128,
        quality: 80,
        timeMs: timeMs,
      );
      if (bytes == null) return null;
      return engine.computeImageDHash64(bytes);
    } catch (_) {
      return null;
    }
  }

  /// Parsea fechas EXIF con formato estándar `YYYY:MM:DD HH:MM:SS`.
  DateTime? _parseExifDateTime(String raw) {
    final match = RegExp(
      r'^(\d{4}):(\d{2}):(\d{2})\s+(\d{2}):(\d{2}):(\d{2})',
    ).firstMatch(raw);
    if (match == null) return null;
    return DateTime(
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
      int.parse(match.group(3)!),
      int.parse(match.group(4)!),
      int.parse(match.group(5)!),
      int.parse(match.group(6)!),
    );
  }
}
