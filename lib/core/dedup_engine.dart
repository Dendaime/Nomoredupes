import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:image/image.dart' as img;

import '../models/media_fingerprint.dart';

/// Motor de deduplicación multi-fuente de 3 capas:
/// 1) SHA-256 por chunks (2 MB) sin cargar archivos grandes en RAM.
/// 2) dHash perceptual de 64 bits con distancia de Hamming.
/// 3) Huella de video (3 keyframes 15%/50%/85% + duración ±0.5s).
class DedupEngine {
  const DedupEngine({
    this.chunkSizeBytes = 2 * 1024 * 1024,
    this.duplicateMaxHamming = 6,
    this.reviewMaxHamming = 10,
    this.videoDurationToleranceSec = 0.5,
  });

  final int chunkSizeBytes;
  final int duplicateMaxHamming;
  final int reviewMaxHamming;
  final double videoDurationToleranceSec;

  /// Capa 1: Calcula SHA-256 leyendo el archivo por bloques (por defecto 2 MB).
  Future<String> computeFileSha256Chunked(File file) async {
    final raf = await file.open();
    final output = _DigestSink();
    final input = sha256.startChunkedConversion(output);
    try {
      final buffer = Uint8List(chunkSizeBytes);
      while (true) {
        final bytesRead = await raf.readInto(buffer);
        if (bytesRead == 0) break;
        input.add(bytesRead == buffer.length
            ? buffer
            : Uint8List.sublistView(buffer, 0, bytesRead));
      }
      input.close();
      return output.value.toString();
    } finally {
      await raf.close();
    }
  }

  /// Capa 2: Calcula dHash de 64 bits a partir de bytes de imagen (JPG/PNG/WebP).
  /// Redimensiona a 9x8 en escala de grises y compara cada píxel con su vecino derecho.
  int? computeImageDHash64(Uint8List imageBytes) {
    final decoded = img.decodeImage(imageBytes);
    if (decoded == null) return null;

    final grayscale = img.grayscale(decoded);
    final resized = img.copyResize(
      grayscale,
      width: 9,
      height: 8,
      interpolation: img.Interpolation.average,
    );

    var hash = 0;
    var bitIndex = 0;
    for (var y = 0; y < 8; y++) {
      for (var x = 0; x < 8; x++) {
        final left = resized.getPixel(x, y).r;
        final right = resized.getPixel(x + 1, y).r;
        if (left > right) {
          hash |= (1 << bitIndex);
        }
        bitIndex++;
      }
    }
    return hash;
  }

  /// Distancia de Hamming entre dos enteros de 64 bits (soporta valores con signo).
  int hammingDistance64(int a, int b) {
    var diff = a ^ b;
    var count = 0;
    for (var i = 0; i < 64; i++) {
      if ((diff & 1) != 0) count++;
      diff >>>= 1;
    }
    return count;
  }

  /// Índice de Calidad (0 a 100 pts) para determinar la versión maestra:
  /// - EXIF de cámara presente: +40 pts
  /// - Resolución en megapíxeles (normalizada hasta 12 MP): +30 pts
  /// - Peso en bytes (normalizado hasta 10 MB en foto / 200 MB en video): +20 pts
  /// - Fecha de captura original válida: +10 pts
  int calculateQualityScore(MediaFingerprint media) {
    var score = 0;

    if (media.hasExif) {
      score += 40;
    }

    final megapixels = (media.width * media.height) / 1000000.0;
    final resPoints = ((megapixels / 12.0).clamp(0.0, 1.0) * 30).round();
    score += resPoints;

    final refBytes = media.mediaType == MediaType.video
        ? 200 * 1024 * 1024
        : 10 * 1024 * 1024;
    final sizePoints = ((media.sizeBytes / refBytes).clamp(0.0, 1.0) * 20).round();
    score += sizePoints;

    if (media.capturedAt != null && media.capturedAt!.year >= 2000) {
      score += 10;
    }

    return score.clamp(0, 100);
  }

  /// Evalúa un archivo local contra una lista de candidatos del índice en la nube.
  DedupEvaluation evaluate({
    required MediaFingerprint local,
    required List<MediaFingerprint> cloudIndex,
  }) {
    final localScored = local.qualityScore > 0
        ? local
        : local.copyWith(qualityScore: calculateQualityScore(local));

    // Capa 1: Coincidencia exacta por SHA-256
    for (final cloud in cloudIndex) {
      if (cloud.sha256 == localScored.sha256) {
        return DedupEvaluation(
          localMedia: localScored,
          matchedCloudMedia: cloud,
          status: DedupStatus.backedUpSafeToDelete,
          reason: 'Copia exacta (SHA-256) ya respaldada en Google Drive.',
          hammingDistance: 0,
          matchLayer: 'exact_sha256',
        );
      }
    }

    // Capa 2 (imágenes) o Capa 3 (videos)
    MediaFingerprint? bestMatch;
    int? bestDistance;
    String? bestLayer;

    for (final cloud in cloudIndex) {
      if (cloud.mediaType != localScored.mediaType) continue;

      if (localScored.mediaType == MediaType.image) {
        if (localScored.phashPrimary == null || cloud.phashPrimary == null) {
          continue;
        }
        final dist =
            hammingDistance64(localScored.phashPrimary!, cloud.phashPrimary!);
        if (dist <= reviewMaxHamming &&
            (bestDistance == null || dist < bestDistance)) {
          bestMatch = cloud;
          bestDistance = dist;
          bestLayer = 'perceptual_image';
        }
      } else {
        final match = _matchVideoPerceptual(localScored, cloud);
        if (match != null &&
            (bestDistance == null || match < bestDistance)) {
          bestMatch = cloud;
          bestDistance = match;
          bestLayer = 'perceptual_video';
        }
      }
    }

    if (bestMatch == null || bestDistance == null) {
      return DedupEvaluation(
        localMedia: localScored,
        status: DedupStatus.newUnique,
        reason: 'Archivo único: no existe en el índice de Google Drive.',
      );
    }

    if (bestDistance > duplicateMaxHamming) {
      return DedupEvaluation(
        localMedia: localScored,
        matchedCloudMedia: bestMatch,
        status: DedupStatus.reviewRequired,
        reason:
            'Similitud alta (Hamming $bestDistance): posible recorte o ráfaga. Revisar antes de borrar.',
        hammingDistance: bestDistance,
        matchLayer: bestLayer,
      );
    }

    final cloudScore = bestMatch.qualityScore > 0
        ? bestMatch.qualityScore
        : calculateQualityScore(bestMatch);

    if (localScored.qualityScore > cloudScore) {
      return DedupEvaluation(
        localMedia: localScored,
        matchedCloudMedia: bestMatch.copyWith(qualityScore: cloudScore),
        status: DedupStatus.superiorReplacementAvailable,
        reason:
            'Versión local superior (${localScored.qualityScore} pts vs $cloudScore pts en nube). Subir original y reemplazar.',
        hammingDistance: bestDistance,
        matchLayer: bestLayer,
      );
    }

    return DedupEvaluation(
      localMedia: localScored,
      matchedCloudMedia: bestMatch.copyWith(qualityScore: cloudScore),
      status: DedupStatus.backedUpSafeToDelete,
      reason:
          'Duplicado perceptual (Hamming $bestDistance) con versión igual o superior en Google Drive ($cloudScore pts).',
      hammingDistance: bestDistance,
      matchLayer: bestLayer,
    );
  }

  /// Capa 3: Dos videos coinciden si la duración difiere <= 0.5s y al menos 2 de 3 keyframes están en umbral.
  int? _matchVideoPerceptual(MediaFingerprint local, MediaFingerprint cloud) {
    if (local.durationSec == null || cloud.durationSec == null) return null;
    if ((local.durationSec! - cloud.durationSec!).abs() >
        videoDurationToleranceSec) {
      return null;
    }

    final pairs = <(int?, int?)>[
      (local.phashFrame15, cloud.phashFrame15),
      (local.phashPrimary, cloud.phashPrimary),
      (local.phashFrame85, cloud.phashFrame85),
    ];

    final distances = <int>[];
    for (final (a, b) in pairs) {
      if (a != null && b != null) {
        final d = hammingDistance64(a, b);
        if (d <= reviewMaxHamming) {
          distances.add(d);
        }
      }
    }

    if (distances.length < 2) return null;
    final avg =
        (distances.reduce((x, y) => x + y) / distances.length).round();
    return avg;
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}
