/// Tipo de archivo multimedia soportado por el motor de deduplicación.
enum MediaType { image, video }

/// Estado resultante tras comparar un archivo local contra el índice de la nube.
enum DedupStatus {
  /// 🟢 Exacto o copia de menor calidad: la versión maestra ya está en Google Drive.
  backedUpSafeToDelete,

  /// 🟡 En Google Drive solo existe una copia comprimida y el iPhone tiene el original superior.
  superiorReplacementAvailable,

  /// 🔵 No existe en el índice: encolar para subida a Google Drive.
  newUnique,

  /// 🟠 Similitud alta (Hamming 7..10, posible recorte o ráfaga): requiere revisión manual.
  reviewRequired,
}

/// Representa la ficha técnica y huellas de 3 capas de un archivo multimedia.
class MediaFingerprint {
  const MediaFingerprint({
    required this.localAssetId,
    required this.fileName,
    required this.mediaType,
    required this.sizeBytes,
    required this.width,
    required this.height,
    required this.sha256,
    this.durationSec,
    this.phashPrimary,
    this.phashFrame15,
    this.phashFrame85,
    this.hasExif = false,
    this.cameraModel,
    this.capturedAt,
    this.cloudItemId,
    this.cloudPath,
    this.qualityScore = 0,
    this.category = 'other',
  });

  final String localAssetId;
  final String fileName;
  final MediaType mediaType;
  final int sizeBytes;
  final int width;
  final int height;
  final double? durationSec;
  final String sha256;
  final int? phashPrimary;
  final int? phashFrame15;
  final int? phashFrame85;
  final bool hasExif;
  final String? cameraModel;
  final DateTime? capturedAt;
  final String? cloudItemId;
  final String? cloudPath;
  final int qualityScore;
  final String category;

  int get megapixelsRaw => width * height;

  MediaFingerprint copyWith({
    int? qualityScore,
    String? cloudItemId,
    String? cloudPath,
    String? category,
  }) {
    return MediaFingerprint(
      localAssetId: localAssetId,
      fileName: fileName,
      mediaType: mediaType,
      sizeBytes: sizeBytes,
      width: width,
      height: height,
      durationSec: durationSec,
      sha256: sha256,
      phashPrimary: phashPrimary,
      phashFrame15: phashFrame15,
      phashFrame85: phashFrame85,
      hasExif: hasExif,
      cameraModel: cameraModel,
      capturedAt: capturedAt,
      cloudItemId: cloudItemId ?? this.cloudItemId,
      cloudPath: cloudPath ?? this.cloudPath,
      qualityScore: qualityScore ?? this.qualityScore,
      category: category ?? this.category,
    );
  }

  Map<String, dynamic> toSupabaseRow({String? uploadedFromDevice}) {
    return {
      'cloud_item_id': cloudItemId,
      'cloud_path': cloudPath,
      'file_name': fileName,
      'media_type': mediaType == MediaType.image ? 'image' : 'video',
      'size_bytes': sizeBytes,
      'width': width,
      'height': height,
      'duration_sec': durationSec,
      'sha256': sha256,
      'phash_primary': phashPrimary,
      'phash_frame_15': phashFrame15,
      'phash_frame_85': phashFrame85,
      'has_exif': hasExif,
      'camera_model': cameraModel,
      'captured_at': capturedAt?.toUtc().toIso8601String(),
      'quality_score': qualityScore,
      'uploaded_from_device': uploadedFromDevice,
    };
  }

  factory MediaFingerprint.fromSupabaseRow(Map<String, dynamic> row) {
    return MediaFingerprint(
      localAssetId: (row['id'] ?? row['cloud_item_id'] ?? '').toString(),
      fileName: (row['file_name'] ?? '').toString(),
      mediaType: row['media_type'] == 'video' ? MediaType.video : MediaType.image,
      sizeBytes: (row['size_bytes'] as num?)?.toInt() ?? 0,
      width: (row['width'] as num?)?.toInt() ?? 0,
      height: (row['height'] as num?)?.toInt() ?? 0,
      durationSec: (row['duration_sec'] as num?)?.toDouble(),
      sha256: (row['sha256'] ?? '').toString(),
      phashPrimary: (row['phash_primary'] as num?)?.toInt(),
      phashFrame15: (row['phash_frame_15'] as num?)?.toInt(),
      phashFrame85: (row['phash_frame_85'] as num?)?.toInt(),
      hasExif: row['has_exif'] == true,
      cameraModel: row['camera_model'] as String?,
      capturedAt: row['captured_at'] != null
          ? DateTime.tryParse(row['captured_at'].toString())
          : null,
      cloudItemId: row['cloud_item_id'] as String?,
      cloudPath: row['cloud_path'] as String?,
      qualityScore: (row['quality_score'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Resultado de evaluación del motor de deduplicación para un archivo local.
class DedupEvaluation {
  const DedupEvaluation({
    required this.localMedia,
    required this.status,
    required this.reason,
    this.matchedCloudMedia,
    this.hammingDistance,
    this.matchLayer,
  });

  final MediaFingerprint localMedia;
  final DedupStatus status;
  final String reason;
  final MediaFingerprint? matchedCloudMedia;
  final int? hammingDistance;
  final String? matchLayer;
}
