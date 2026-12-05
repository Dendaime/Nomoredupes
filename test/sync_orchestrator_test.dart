import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:nomoredupes/core/dedup_engine.dart';
import 'package:nomoredupes/models/media_fingerprint.dart';
import 'package:nomoredupes/services/sync_orchestrator.dart';

void main() {
  group('SyncOrchestrator helpers', () {
    test('buildRemotePath usa YYYY/MM/YYYYMMDD_HHMMSS.<ext> sin prefijo Nomoredupes', () {
      final media = MediaFingerprint(
        localAssetId: 'a1',
        fileName: 'IMG_2025_08_01.HEIC',
        mediaType: MediaType.image,
        sizeBytes: 1024,
        width: 100,
        height: 100,
        sha256: 'abc',
        capturedAt: DateTime(2025, 8, 1, 14, 5, 9),
      );

      expect(
        SyncOrchestrator.buildRemotePath(media),
        '2025/08/20250801_140509.HEIC',
      );
    });

    test('selectUploadQueue incluye únicamente nuevos y reemplazos superiores', () {
      const dummy = MediaFingerprint(
        localAssetId: 'x',
        fileName: 'x.jpg',
        mediaType: MediaType.image,
        sizeBytes: 100,
        width: 10,
        height: 10,
        sha256: 'h',
      );
      final evals = [
        const DedupEvaluation(
          localMedia: dummy,
          status: DedupStatus.backedUpSafeToDelete,
          reason: 'safe',
        ),
        const DedupEvaluation(
          localMedia: dummy,
          status: DedupStatus.newUnique,
          reason: 'new',
        ),
        const DedupEvaluation(
          localMedia: dummy,
          status: DedupStatus.superiorReplacementAvailable,
          reason: 'better',
        ),
        const DedupEvaluation(
          localMedia: dummy,
          status: DedupStatus.reviewRequired,
          reason: 'review',
        ),
      ];

      final queue = SyncOrchestrator.selectUploadQueue(evals);
      expect(queue.length, 2);
      expect(
        queue.map((e) => e.status),
        containsAll([
          DedupStatus.newUnique,
          DedupStatus.superiorReplacementAvailable,
        ]),
      );
    });
  });

  group('DedupEngine · dHash perceptual con imágenes reales', () {
    test('imágenes con el mismo gradiente en distinta resolución tienen Hamming <= 2', () {
      const engine = DedupEngine();

      img.Image makeGradient(int w, int h) {
        final image = img.Image(width: w, height: h);
        for (var y = 0; y < h; y++) {
          for (var x = 0; x < w; x++) {
            final v = ((x / w) * 255).round();
            image.setPixelRgb(x, y, v, v, v);
          }
        }
        return image;
      }

      final highResPng = Uint8List.fromList(img.encodePng(makeGradient(200, 150)));
      final lowResJpg = Uint8List.fromList(img.encodeJpg(makeGradient(80, 60), quality: 65));

      final h1 = engine.computeImageDHash64(highResPng);
      final h2 = engine.computeImageDHash64(lowResJpg);

      expect(h1, isNotNull);
      expect(h2, isNotNull);
      expect(engine.hammingDistance64(h1!, h2!), lessThanOrEqualTo(2));
    });
  });
}
