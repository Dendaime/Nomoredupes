import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:http/http.dart' as http;

/// Cliente Google Drive API v3:
/// - OAuth 2.0 Authorization Code + PKCE (sin client secret en iOS)
/// - Creación automática de carpetas Nomoredupes/YYYY/MM
/// - Subida reanudable por fragmentos múltiplos de 256 KiB (5 MiB) para videos grandes
/// - Sincronización incremental mediante Drive Changes API (pageToken)
class GoogleDriveService {
  GoogleDriveService({
    required this.clientId,
    required this.redirectUri,
    FlutterSecureStorage? secureStorage,
    http.Client? httpClient,
  })  : _storage = secureStorage ?? const FlutterSecureStorage(),
        _http = httpClient ?? http.Client();

  static const _tokenKey = 'gdrive_access_token';
  static const _refreshTokenKey = 'gdrive_refresh_token';
  // 20 * 256 KiB = 5 MiB (requisito de alineación de Google Drive Resumable Upload)
  static const uploadChunkSizeBytes = 20 * 256 * 1024;

  final String clientId;
  final String redirectUri;
  final FlutterSecureStorage _storage;
  final http.Client _http;

  bool get isConfigured => clientId.isNotEmpty && redirectUri.isNotEmpty;

  Future<String?> getAccessToken() => _storage.read(key: _tokenKey);

  /// Renueva el access_token usando el refresh_token guardado en Keychain.
  Future<String?> refreshAccessToken() async {
    final refreshToken = await _storage.read(key: _refreshTokenKey);
    if (refreshToken == null || refreshToken.isEmpty) return null;

    final res = await _http.post(
      Uri.https('oauth2.googleapis.com', '/token'),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {
        'client_id': clientId,
        'grant_type': 'refresh_token',
        'refresh_token': refreshToken,
      },
    );
    if (res.statusCode != 200) return null;

    final payload = jsonDecode(res.body) as Map<String, dynamic>;
    final newToken = payload['access_token'] as String?;
    if (newToken != null && newToken.isNotEmpty) {
      await _storage.write(key: _tokenKey, value: newToken);
    }
    return newToken;
  }

  /// Inicia sesión OAuth 2.0 + PKCE con Google.
  Future<bool> signInWithPkce() async {
    if (!isConfigured) return false;

    final codeVerifier = _generateCodeVerifier();
    final codeChallenge = base64UrlEncode(
      sha256.convert(utf8.encode(codeVerifier)).bytes,
    ).replaceAll('=', '');

    final authUrl = Uri.https(
      'accounts.google.com',
      '/o/oauth2/v2/auth',
      {
        'client_id': clientId,
        'response_type': 'code',
        'redirect_uri': redirectUri,
        'scope': 'https://www.googleapis.com/auth/drive.file',
        'access_type': 'offline',
        'prompt': 'consent',
        'code_challenge': codeChallenge,
        'code_challenge_method': 'S256',
      },
    );

    final callbackScheme = Uri.parse(redirectUri).scheme;
    final result = await FlutterWebAuth2.authenticate(
      url: authUrl.toString(),
      callbackUrlScheme: callbackScheme,
    );

    final code = Uri.parse(result).queryParameters['code'];
    if (code == null || code.isEmpty) return false;

    final tokenResponse = await _http.post(
      Uri.https('oauth2.googleapis.com', '/token'),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {
        'client_id': clientId,
        'grant_type': 'authorization_code',
        'code': code,
        'redirect_uri': redirectUri,
        'code_verifier': codeVerifier,
      },
    );

    if (tokenResponse.statusCode != 200) return false;

    final payload = jsonDecode(tokenResponse.body) as Map<String, dynamic>;
    await _storage.write(
      key: _tokenKey,
      value: payload['access_token'] as String?,
    );
    if (payload['refresh_token'] != null) {
      await _storage.write(
        key: _refreshTokenKey,
        value: payload['refresh_token'] as String?,
      );
    }
    return true;
  }

  /// Sube un archivo a Google Drive usando Resumable Upload por fragmentos de 5 MiB.
  /// Si el access_token expiró (401), lo renueva automáticamente con refresh_token.
  Future<Map<String, dynamic>> uploadFile({
    required File file,
    required String remotePath,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    var token = await getAccessToken();
    if (token == null || token.isEmpty) {
      token = await refreshAccessToken();
    }
    if (token == null || token.isEmpty) {
      throw StateError('No hay sesión activa de Google Drive.');
    }

    final segments = remotePath.split('/').where((s) => s.isNotEmpty).toList();
    final fileName = segments.removeLast();
    var parentId = await _ensureFolderPath(segments, token);

    final totalBytes = await file.length();
    Future<http.Response> startSession(String activeToken, String? folderId) {
      return _http.post(
        Uri.parse(
          'https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable',
        ),
        headers: {
          'Authorization': 'Bearer $activeToken',
          'Content-Type': 'application/json; charset=UTF-8',
          'X-Upload-Content-Length': '$totalBytes',
        },
        body: jsonEncode({
          'name': fileName,
          if (folderId != null) 'parents': [folderId],
        }),
      );
    }

    var initRes = await startSession(token, parentId);
    if (initRes.statusCode == 401) {
      final refreshed = await refreshAccessToken();
      if (refreshed != null && refreshed.isNotEmpty) {
        token = refreshed;
        parentId = await _ensureFolderPath(segments, token);
        initRes = await startSession(token, parentId);
      }
    }

    if (initRes.statusCode != 200) {
      throw HttpException(
        'Error iniciando subida a Google Drive (${initRes.statusCode}): ${initRes.body}',
      );
    }

    final uploadUrl = initRes.headers['location'];
    if (uploadUrl == null || uploadUrl.isEmpty) {
      throw StateError('Google Drive no devolvió cabecera Location.');
    }

    final raf = await file.open();
    try {
      var offset = 0;
      Map<String, dynamic>? finalItem;
      while (offset < totalBytes) {
        final end = min(offset + uploadChunkSizeBytes, totalBytes);
        final chunkLength = end - offset;
        final chunk = await raf.read(chunkLength);

        final res = await _http.put(
          Uri.parse(uploadUrl),
          headers: {
            'Content-Length': '$chunkLength',
            'Content-Range': 'bytes $offset-${end - 1}/$totalBytes',
          },
          body: chunk,
        );

        if (res.statusCode == 200 || res.statusCode == 201) {
          finalItem = jsonDecode(res.body) as Map<String, dynamic>;
        } else if (res.statusCode != 308) {
          throw HttpException(
            'Error subiendo fragmento ($offset-${end - 1}): ${res.statusCode} ${res.body}',
          );
        }

        offset = end;
        onProgress?.call(offset, totalBytes);
      }

      if (finalItem == null) {
        throw StateError('La subida terminó sin devolver metadata de Drive.');
      }
      return finalItem;
    } finally {
      await raf.close();
    }
  }

  /// Sincronización incremental de cambios en Google Drive (/drive/v3/changes).
  Future<Map<String, dynamic>> fetchChanges({String? pageToken}) async {
    final token = await getAccessToken();
    if (token == null || token.isEmpty) {
      throw StateError('No hay sesión activa de Google Drive.');
    }

    var effectiveToken = pageToken;
    if (effectiveToken == null || effectiveToken.isEmpty) {
      final startRes = await _http.get(
        Uri.https('www.googleapis.com', '/drive/v3/changes/startPageToken'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (startRes.statusCode != 200) {
        throw HttpException(
          'Error obteniendo startPageToken (${startRes.statusCode}): ${startRes.body}',
        );
      }
      effectiveToken = (jsonDecode(startRes.body)
          as Map<String, dynamic>)['startPageToken'] as String;
    }

    final res = await _http.get(
      Uri.https('www.googleapis.com', '/drive/v3/changes', {
        'pageToken': effectiveToken,
        'fields': 'newStartPageToken,nextPageToken,changes(fileId,removed,file(id,name,trashed))',
      }),
      headers: {'Authorization': 'Bearer $token'},
    );
    if (res.statusCode != 200) {
      throw HttpException(
        'Error consultando /changes (${res.statusCode}): ${res.body}',
      );
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<String?> _ensureFolderPath(List<String> folders, String token) async {
    String? parentId;
    for (final name in folders) {
      final safeName = name.replaceAll("'", r"\'");
      final query = [
        "mimeType = 'application/vnd.google-apps.folder'",
        "name = '$safeName'",
        'trashed = false',
        if (parentId != null) "'$parentId' in parents",
      ].join(' and ');

      final listRes = await _http.get(
        Uri.https('www.googleapis.com', '/drive/v3/files', {
          'q': query,
          'fields': 'files(id,name)',
          'pageSize': '1',
        }),
        headers: {'Authorization': 'Bearer $token'},
      );

      if (listRes.statusCode == 200) {
        final files = (jsonDecode(listRes.body)
            as Map<String, dynamic>)['files'] as List<dynamic>;
        if (files.isNotEmpty) {
          parentId = (files.first as Map<String, dynamic>)['id'] as String;
          continue;
        }
      }

      final createRes = await _http.post(
        Uri.https('www.googleapis.com', '/drive/v3/files'),
        headers: {
          'Authorization': 'Bearer $token',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'name': name,
          'mimeType': 'application/vnd.google-apps.folder',
          if (parentId != null) 'parents': [parentId],
        }),
      );
      if (createRes.statusCode >= 200 && createRes.statusCode < 300) {
        parentId =
            (jsonDecode(createRes.body) as Map<String, dynamic>)['id'] as String;
      }
    }
    return parentId;
  }

  /// Devuelve un access_token válido, renovándolo si es necesario.
  Future<String?> getValidAccessToken({bool forceRefresh = false}) async {
    if (!forceRefresh) {
      final token = await getAccessToken();
      if (token != null && token.isNotEmpty) return token;
    }
    return refreshAccessToken();
  }

  /// Obtiene la URL de miniatura generada por Google Drive (JPEG liviano ~20 KB).
  Future<String?> getThumbnailUrl(String fileId) async {
    var token = await getValidAccessToken();
    if (token == null) return null;

    Future<http.Response> fetchMeta(String t) => _http.get(
          Uri.https('www.googleapis.com', '/drive/v3/files/$fileId', {
            'fields': 'thumbnailLink',
          }),
          headers: {'Authorization': 'Bearer $t'},
        );

    var res = await fetchMeta(token);
    if (res.statusCode == 401) {
      token = await getValidAccessToken(forceRefresh: true);
      if (token == null) return null;
      res = await fetchMeta(token);
    }
    if (res.statusCode != 200) return null;
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return data['thumbnailLink'] as String?;
  }

  /// Descarga los bytes de una foto en Google Drive para el visor con zoom.
  Future<List<int>> downloadFileBytes(String fileId) async {
    var token = await getValidAccessToken();
    if (token == null) {
      throw StateError('No hay sesión activa de Google Drive.');
    }

    Future<http.Response> fetchBytes(String t) => _http.get(
          Uri.parse(buildMediaStreamUrl(fileId)),
          headers: {'Authorization': 'Bearer $t'},
        );

    var res = await fetchBytes(token);
    if (res.statusCode == 401) {
      token = await getValidAccessToken(forceRefresh: true);
      if (token == null) {
        throw StateError('Sesión de Google Drive expirada.');
      }
      res = await fetchBytes(token);
    }
    if (res.statusCode != 200) {
      throw HttpException('Error descargando archivo (${res.statusCode}).');
    }
    return res.bodyBytes;
  }

  String buildMediaStreamUrl(String fileId) =>
      'https://www.googleapis.com/drive/v3/files/$fileId?alt=media';

  String buildDriveWebViewUrl(String fileId) =>
      'https://drive.google.com/file/d/$fileId/view';

  String _generateCodeVerifier() {
    final random = Random.secure();
    final bytes = List<int>.generate(64, (_) => random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }
}
