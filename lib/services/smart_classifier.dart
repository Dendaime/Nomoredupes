import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../models/media_fingerprint.dart';

/// Clasificador inteligente dinámico de fotos y videos:
/// - Genera etiquetas dinámicas en español (1-2 palabras) según el contenido real
///   de cada imagen usando Gemini Vision.
/// - Mantiene una heurística local instantánea como punto de partida offline.
class SmartClassifier {
  SmartClassifier({
    this.geminiApiKey = '',
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String geminiApiKey;
  final http.Client _http;

  bool get hasVisionAi => geminiApiKey.isNotEmpty;

  /// Clasificación rápida local basada en metadatos antes de correr Gemini Vision.
  String classifyHeuristic(MediaFingerprint media) {
    if (media.mediaType == MediaType.video) return 'Videos';

    final lower = media.fileName.toLowerCase();
    if (lower.contains('screenshot') ||
        lower.contains('captura') ||
        (lower.endsWith('.png') && !media.hasExif)) {
      return 'Capturas';
    }
    if (lower.contains('wa') ||
        lower.contains('whatsapp') ||
        lower.contains('meme') ||
        (!media.hasExif && media.sizeBytes < 350 * 1024)) {
      return 'Memes';
    }
    if (lower.contains('scan') ||
        lower.contains('doc') ||
        lower.contains('factura') ||
        lower.contains('recibo') ||
        lower.contains('ticket')) {
      return 'Comprobantes';
    }
    return 'Sin clasificar';
  }

  /// Clasificación visual dinámica con Gemini Vision (devuelve 1 etiqueta corta en español).
  Future<String> classifyWithVision({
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
                  'text':
                      'Observa esta foto y asigna UNA sola categoría corta en español '
                          '(1 o 2 palabras, con mayúscula inicial, sin punto final ni explicaciones). '
                          'Ejemplos de categorías útiles: Mercadería (si ves bebidas, botellas, packs, pallets, '
                          'cajas, estanterías o un depósito de distribución), Comprobantes (facturas, tickets, '
                          'remitos, documentos, transferencias), Capturas (capturas de pantalla), Memes, '
                          'Dibujos, Personas, Paisajes, Viajes, Comida, Mascotas, Vehículos. '
                          'Si la foto pertenece a otro tema claro, crea la categoría adecuada dinámicamente.',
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
        final raw = (json['candidates']?[0]?['content']?['parts']?[0]?['text']
                as String?)
            ?.trim();
        if (raw != null && raw.isNotEmpty) {
          final cleaned = raw
              .split('\n')
              .first
              .replaceAll(RegExp(r'[*_`".:]'), '')
              .trim();
          if (cleaned.isNotEmpty && cleaned.length <= 28) {
            return cleaned;
          }
        }
      }
    } catch (_) {
      // Fallback silencioso a heurística local
    }

    return classifyHeuristic(media);
  }

  /// Devuelve un ícono acorde a la etiqueta dinámica.
  static IconData iconForTag(String tag) {
    final lower = tag.toLowerCase();
    if (lower.contains('comprobante') ||
        lower.contains('factura') ||
        lower.contains('documento') ||
        lower.contains('ticket')) {
      return Icons.receipt_long_outlined;
    }
    if (lower.contains('mercader') ||
        lower.contains('bebida') ||
        lower.contains('depósito') ||
        lower.contains('deposito') ||
        lower.contains('stock')) {
      return Icons.inventory_2_outlined;
    }
    if (lower.contains('captura') || lower.contains('screenshot')) {
      return Icons.screenshot_outlined;
    }
    if (lower.contains('meme') || lower.contains('dibujo')) {
      return Icons.emoji_emotions_outlined;
    }
    if (lower.contains('persona') || lower.contains('selfie')) {
      return Icons.people_outline;
    }
    if (lower.contains('paisaje') || lower.contains('viaje')) {
      return Icons.landscape_outlined;
    }
    if (lower.contains('video')) {
      return Icons.videocam_outlined;
    }
    if (lower.contains('comida')) {
      return Icons.restaurant_outlined;
    }
    if (lower.contains('mascota')) {
      return Icons.pets_outlined;
    }
    if (lower.contains('vehículo') ||
        lower.contains('vehiculo') ||
        lower.contains('auto')) {
      return Icons.directions_car_outlined;
    }
    return Icons.label_outline;
  }
}
