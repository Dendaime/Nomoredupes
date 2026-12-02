import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nomoredupes/core/dedup_engine.dart';
import 'package:nomoredupes/models/media_fingerprint.dart';

void main() {
  const engine = DedupEngine();

  group('DedupEngine · Distancia de Hamming y Calidad', () {
    test('calcula distancia de Hamming 64-bit correctamente', () {
      expect(engine.hammingDistance64(0x0, 0x0), 0);
      expect(engine.hammingDistance64(0xF, 0x0), 4);
      expect(engine.hammingDistance64(0x0F0F, 0x0F00), 4);
      expect(engine.hammingDistance64(-1, 0), 64);
    });

    test('prioriza original con EXIF y alta resolución sobre copia comprimida', () {
      final original = MediaFingerprint(
        localAssetId: 'orig',
        fileName: 'IMG_001.HEIC',
        mediaType: MediaType.image,
        sizeBytes: 6 * 1024 * 1024,
        width: 4032,
        height: 3024,
        sha256: 'hash-orig',
        hasExif: true,
        capturedAt: DateTime(2025, 5, 1),
      );
      final whatsappCopy = const MediaFingerprint(
        localAssetId: 'wa',
        fileName: 'WA_001.jpg',
        mediaType: MediaType.image,
        sizeBytes: 200 * 1024,
        width: 1280,
        height: 960,
        sha256: 'hash-wa',
        hasExif: false,
      );

      final origScore = engine.calculateQualityScore(original);
      final waScore = engine.calculateQualityScore(whatsappCopy);

      expect(origScore, greaterThan(80));
      expect(waScore, lessThan(20));
      expect(origScore, greaterThan(waScore));
    });
  });

  group('DedupEngine · Evaluación de 3 Capas', () {
    test('Capa 1: detecta duplicado exacto por SHA-256', () {
      final cloud = [
        const MediaFingerprint(
          localAssetId: 'c1',
          fileName: 'foto.heic',
          mediaType: MediaType.image,
          sizeBytes: 4000000,
          width: 4032,
          height: 3024,
          sha256: 'same-sha256',
          hasExif: true,
        ),
      ];
      final local = const MediaFingerprint(
        localAssetId: 'l1',
        fileName: 'copia.heic',
        mediaType: MediaType.image,
        sizeBytes: 4000000,
        width: 4032,
        height: 3024,
        sha256: 'same-sha256',
      );

      final res = engine.evaluate(local: local, cloudIndex: cloud);
      expect(res.status, DedupStatus.backedUpSafeToDelete);
      expect(res.matchLayer, 'exact_sha256');
      expect(res.hammingDistance, 0);
    });

    test('Capa 2: detecta reemplazo superior cuando el original local supera la copia en nube', () {
      final cloud = [
        const MediaFingerprint(
          localAssetId: 'c2',
          fileName: 'wa.jpg',
          mediaType: MediaType.image,
          sizeBytes: 250000,
          width: 1280,
          height: 960,
          sha256: 'sha-wa',
          phashPrimary: 0x1111111111111111,
          hasExif: false,
        ),
      ];
      final local = MediaFingerprint(
        localAssetId: 'l2',
        fileName: 'IMG_orig.HEIC',
        mediaType: MediaType.image,
        sizeBytes: 5000000,
        width: 4032,
        height: 3024,
        sha256: 'sha-orig',
        phashPrimary: 0x1111111111111113, // Hamming = 1
        hasExif: true,
        capturedAt: DateTime(2025, 6, 1),
      );

      final res = engine.evaluate(local: local, cloudIndex: cloud);
      expect(res.status, DedupStatus.superiorReplacementAvailable);
      expect(res.matchLayer, 'perceptual_image');
      expect(res.hammingDistance, 1);
    });

    test('Capa 2: marca como Revisar cuando Hamming está entre 7 y 10', () {
      final cloud = [
        const MediaFingerprint(
          localAssetId: 'c3',
          fileName: 'base.jpg',
          mediaType: MediaType.image,
          sizeBytes: 2000000,
          width: 3000,
          height: 2000,
          sha256: 'sha-base',
          phashPrimary: 0x0,
        ),
      ];
      final local = const MediaFingerprint(
        localAssetId: 'l3',
        fileName: 'recorte.jpg',
        mediaType: MediaType.image,
        sizeBytes: 1000000,
        width: 2000,
        height: 1500,
        sha256: 'sha-crop',
        phashPrimary: 0xFF, // 8 bits de diferencia
      );

      final res = engine.evaluate(local: local, cloudIndex: cloud);
      expect(res.status, DedupStatus.reviewRequired);
      expect(res.hammingDistance, 8);
    });

    test('Capa 3: detecta video duplicado por duración ±0.5s y >=2/3 keyframes', () {
      final cloud = [
        MediaFingerprint(
          localAssetId: 'v-cloud',
          fileName: 'VID_orig.mov',
          mediaType: MediaType.video,
          sizeBytes: 120000000,
          width: 3840,
          height: 2160,
          durationSec: 30.0,
          sha256: 'sha-v-orig',
          phashFrame15: 0xAAAA,
          phashPrimary: 0xBBBB,
          phashFrame85: 0xCCCC,
          hasExif: true,
          capturedAt: DateTime(2025, 7, 1),
        ),
      ];
      final local = const MediaFingerprint(
        localAssetId: 'v-local',
        fileName: 'VID_wa.mp4',
        mediaType: MediaType.video,
        sizeBytes: 15000000,
        width: 1280,
        height: 720,
        durationSec: 29.7,
        sha256: 'sha-v-wa',
        phashFrame15: 0xAAAB, // Hamming = 1
        phashPrimary: 0xBBBA, // Hamming = 1
        phashFrame85: 0xFFFF, // distinto, pero ya coinciden 2 de 3
      );

      final res = engine.evaluate(local: local, cloudIndex: cloud);
      expect(res.status, DedupStatus.backedUpSafeToDelete);
      expect(res.matchLayer, 'perceptual_video');
    });

    test('calcula SHA-256 por chunks en un archivo temporal', () async {
      final tempDir = await Directory.systemTemp.createTemp('nomoredupes_test');
      try {
        final file = File('${tempDir.path}/sample.bin');
        await file.writeAsBytes(List<int>.generate(1024, (i) => i % 256));
        final hash1 = await engine.computeFileSha256Chunked(file);
        final hash2 = await const DedupEngine(chunkSizeBytes: 128)
            .computeFileSha256Chunked(file);
        expect(hash1, isNotEmpty);
        expect(hash1, equals(hash2));
      } finally {
        await tempDir.delete(recursive: true);
      }
    });
  });
}
