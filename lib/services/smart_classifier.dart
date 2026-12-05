import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../models/media_fingerprint.dart';

/// Categorías inteligentes para filtrar fotos y videos en UniAlbum.
enum MediaCategory {
  receipts('receipts', 'Comprobantes'),
  merchandise('merchandise', 'Mercadería'),
  screenshots('screenshots', 'Capturas'),
  memes('memes', 'Memes / Dibujos'),
  people('people', 'Personas'),
  landscapes('landscapes', 'Paisajes / Viajes'),
  videos('videos', 'Videos'),
  other('other', 'Otros');

  const MediaCategory(this.id, this.label);

  final String id;
  final String label;

  static MediaCategory fromId(String? raw) {
    return MediaCategory.values.firstWhere(
      (c) => c.id == raw,
      orElse: () => MediaCategory.other,
    );
  }
}

/// Clasificador inteligente de fotos y videos:
/// - Usa heurística local instantánea (0 costo, offline).
/// - Si se provee `GEMINI_API_KEY` vía `--dart-define`, clasifica visualmente
///   con Gemini Vision (comprobantes, mercadería de depósito de bebidas,
///   capturas, memes, dibujos, paisajes, viajes, personas).
class SmartClassifier {
  SmartClassifier({
    this.geminiApiKey = '',
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String geminiApiKey;
  final http.Client _http;

  bool get hasVisionAi => geminiApiKey.isNotEmpty;

  /// Clasificación rápida local basada en metadatos y características del archivo.
  MediaCategory classifyHeuristic(MediaFingerprint media) {
    if (media.mediaType == MediaType.video) {
      return MediaCategory.videos;
    }

    final lower = media.fileName.toLowerCase();
    if (lower.contains('screenshot') ||
        lower.contains('captura') ||
        (lower.endsWith('.png') && !media.hasExif)) {
      return MediaCategory.screenshots;
    }

    if (lower.contains('wa') ||
        lower.contains('whatsapp') ||
        lower.contains('meme') ||
        lower.contains('sticker') ||
        (!media.hasExif && media.sizeBytes < 350 * 1024)) {
      return MediaCategory.memes;
    }

    if (lower.contains('scan') ||
        lower.contains('doc') ||
        lower.contains('factura') ||
        lower.contains('recibo') ||
        lower.contains('ticket')) {
      return MediaCategory.receipts;
    }

    if (media.hasExif) {
      return MediaCategory.landscapes;
    }

    return MediaCategory.other;
  }

  /// Clasificación visual con Gemini Vision (opcional si `GEMINI_API_KEY` está configurada).
  Future<MediaCategory> classifyWithVision({
    required MediaFingerprint media,
    required Uint8List thumbnailBytes,
  }) async {
    if (!hasVisionAi || media.mediaType == MediaType.video) {
      return classifyHeuristic(media);
    }

    try {
      final uri = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.0-flash:generateContent?key=$geminiApiKey',
      );
      final response = await _http.post(
        uri,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'contents': [
            {
              'parts': [
                {
                  'text': 'Clasifica esta imagen en exactamente UNA de estas categorías '
                      'y responde solo con el ID exacto en minúsculas:\n'
                      '- receipts (comprobantes, facturas, tickets, documentos)\n'
                      '- merchandise (mercadería, bebidas, pallets, estanterías, depósito de distribución)\n'
                      '- screenshots (capturas de pantalla de celular o PC)\n'
                      '- memes (memes, dibujos, ilustraciones, stickers)\n'
                      '- people (personas, retratos, selfies, grupos)\n'
                      '- landscapes (paisajes, viajes, naturaleza, edificios)\n'
                      '- other (cualquier otra cosa)',
                },
                {
                  'inline_data': {
                    'mime_type': 'image/jpeg',
                    'data': base64Encode(thumbnailBytes),
                  },
                },
              ],
            },
          ],
        }),
      );

      if (response.statusCode == 200) {
        final json = jsonDecode(response.body) as Map<String, dynamic>;
        final text = (json['candidates']?[0]?['content']?['parts']?[0]?['text']
                as String?)
            ?.trim()
            .toLowerCase();
        if (text != null) {
          for (final cat in MediaCategory.values) {
            if (text.contains(cat.id)) return cat;
          }
        }
      }
    } catch (_) {
      // Fallback silencioso a heurística local
    }

    return classifyHeuristic(media);
  }
}
