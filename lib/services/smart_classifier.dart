import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../models/media_fingerprint.dart';

/// Clasificador inteligente dinámico de fotos y videos:
/// - Genera etiquetas dinámicas en español (1-2 palabras) en lotes de hasta 10
///   miniaturas por llamada a Gemini Vision (10x más rápido).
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

  /// Clasifica un lote de hasta 10 imágenes en UNA sola llamada a Gemini Vision.
  /// Devuelve la lista de etiquetas en el mismo orden que `thumbnails`.
  /// Lanza [HttpException] con el detalle real si la API key o el modelo fallan.
  Future<List<String>> classifyBatchWithVision(
    List<Uint8List> thumbnails,
  ) async {
    if (!hasVisionAi || thumbnails.isEmpty) {
      return List.filled(thumbnails.length, 'Sin clasificar');
    }

    final parts = <Map<String, dynamic>>[
      {
        'text':
            'Vas a ver ${thumbnails.length} imágenes numeradas en orden (1 a ${thumbnails.length}). '
                'Para CADA imagen, asigna UNA categoría corta en español (1 o 2 palabras, '
                'mayúscula inicial). Ejemplos: Mercadería (bebidas, botellas, packs, pallets, '
                'cajas, estanterías, depósito de distribución), Comprobantes (facturas, tickets, '
                'remitos, documentos, transferencias), Capturas, Memes, Dibujos, Personas, '
                'Paisajes, Viajes, Comida, Mascotas, Vehículos; o crea la categoría que mejor '
                'corresponda dinámicamente.\n'
                'RESPONDE ÚNICAMENTE un JSON array de exactamente ${thumbnails.length} strings, '
                'sin markdown ni texto extra. Ejemplo: ["Mercadería", "Comprobantes"]',
      },
      for (final bytes in thumbnails)
        {
          'inline_data': {
            'mime_type': 'image/jpeg',
            'data': base64Encode(bytes),
          },
        },
    ];

    final uri = Uri.parse(
      'https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent?key=$geminiApiKey',
    );
    final response = await _http.post(
      uri,
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'contents': [
          {'parts': parts},
        ],
        'generationConfig': {
          'responseMimeType': 'application/json',
        },
      }),
    );

    if (response.statusCode != 200) {
      String detail = response.body;
      try {
        final err = jsonDecode(response.body) as Map<String, dynamic>;
        detail = (err['error']?['message'] ?? response.body).toString();
      } catch (_) {}
      throw HttpException(
        'Gemini API error (${response.statusCode}): $detail',
      );
    }

    final json = jsonDecode(response.body) as Map<String, dynamic>;
    final rawText = (json['candidates']?[0]?['content']?['parts']?[0]?['text']
            as String?)
        ?.trim();
    if (rawText == null || rawText.isEmpty) {
      throw const FormatException('Gemini devolvió una respuesta vacía.');
    }

    final cleanedJson = rawText
        .replaceAll(RegExp(r'^```json\s*'), '')
        .replaceAll(RegExp(r'^```\s*'), '')
        .replaceAll(RegExp(r'\s*```$'), '')
        .trim();

    final decoded = jsonDecode(cleanedJson) as List<dynamic>;
    return List<String>.generate(thumbnails.length, (i) {
      if (i < decoded.length) {
        final tag = decoded[i].toString().trim();
        if (tag.isNotEmpty) return tag;
      }
      return 'Otros';
    });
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
