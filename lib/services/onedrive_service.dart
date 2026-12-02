import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:http/http.dart' as http;

/// Cliente Microsoft Graph API para OneDrive Personal:
/// - OAuth 2.0 Authorization Code + PKCE (sin client secret)
/// - Subida simple (< 4 MB) y Upload Session por fragmentos múltiplos de 320 KiB (>= 4 MB)
/// - Sincronización incremental vía /me/drive/root/delta
class OneDriveService {
  OneDriveService({
    required this.clientId,
    required this.redirectUri,
    FlutterSecureStorage? secureStorage,
    http.Client? httpClient,
  })  : _storage = secureStorage ?? const FlutterSecureStorage(),
        _http = httpClient ?? http.Client();

  static const _tokenKey = 'onedrive_access_token';
  static const _refreshTokenKey = 'onedrive_refresh_token';
  static const _simpleUploadLimitBytes = 4 * 1024 * 1024;
  // 16 * 320 KiB = 5 MiB (requisito de alineación de Microsoft Graph)
  static const uploadChunkSizeBytes = 16 * 320 * 1024;

  final String clientId;
  final String redirectUri;
  final FlutterSecureStorage _storage;
  final http.Client _http;

  bool get isConfigured => clientId.isNotEmpty && redirectUri.isNotEmpty;

  Future<String?> getAccessToken() => _storage.read(key: _tokenKey);

  /// Inicia sesión OAuth 2.0 + PKCE contra Microsoft Personal Accounts.
  Future<bool> signInWithPkce() async {
    if (!isConfigured) return false;

    final codeVerifier = _generateCodeVerifier();
    final codeChallenge = base64UrlEncode(
      sha256.convert(utf8.encode(codeVerifier)).bytes,
    ).replaceAll('=', '');

    final authUrl = Uri.https(
      'login.microsoftonline.com',
      '/consumers/oauth2/v2.0/authorize',
      {
        'client_id': clientId,
        'response_type': 'code',
        'redirect_uri': redirectUri,
        'response_mode': 'query',
        'scope': 'Files.ReadWrite User.Read offline_access',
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
      Uri.https('login.microsoftonline.com', '/consumers/oauth2/v2.0/token'),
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

  /// Sube un archivo a OneDrive usando subida simple (< 4 MB) o Upload Session (>= 4 MB).
  Future<Map<String, dynamic>> uploadFile({
    required File file,
    required String remotePath,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final token = await getAccessToken();
    if (token == null || token.isEmpty) {
      throw StateError('No hay sesión activa de OneDrive.');
    }

    final totalBytes = await file.length();
    if (totalBytes < _simpleUploadLimitBytes) {
      return _uploadSimple(
        file: file,
        remotePath: remotePath,
        token: token,
      );
    }

    return _uploadChunkedSession(
      file: file,
      remotePath: remotePath,
      totalBytes: totalBytes,
      token: token,
      onProgress: onProgress,
    );
  }

  Future<Map<String, dynamic>> _uploadSimple({
    required File file,
    required String remotePath,
    required String token,
  }) async {
    final encodedPath = Uri.encodeFull(remotePath);
    final url = Uri.parse(
      'https://graph.microsoft.com/v1.0/me/drive/root:/$encodedPath:/content',
    );
    final bytes = await file.readAsBytes();
    final response = await _http.put(
      url,
      headers: {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/octet-stream',
      },
      body: bytes,
    );

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException(
        'Error en subida simple (${response.statusCode}): ${response.body}',
      );
    }
    return jsonDecode(response.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _uploadChunkedSession({
    required File file,
    required String remotePath,
    required int totalBytes,
    required String token,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final encodedPath = Uri.encodeFull(remotePath);
    final sessionUrl = Uri.parse(
      'https://graph.microsoft.com/v1.0/me/drive/root:/$encodedPath:/createUploadSession',
    );
    final sessionRes = await _http.post(
      sessionUrl,
      headers: {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'item': {'@microsoft.graph.conflictBehavior': 'rename'},
      }),
    );

    if (sessionRes.statusCode < 200 || sessionRes.statusCode >= 300) {
      throw HttpException(
        'Error al crear upload session (${sessionRes.statusCode}): ${sessionRes.body}',
      );
    }

    final uploadUrl =
        (jsonDecode(sessionRes.body) as Map<String, dynamic>)['uploadUrl']
            as String;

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
        } else if (res.statusCode != 202) {
          throw HttpException(
            'Error subiendo fragmento ($offset-${end - 1}): ${res.statusCode} ${res.body}',
          );
        }

        offset = end;
        onProgress?.call(offset, totalBytes);
      }

      if (finalItem == null) {
        throw StateError('La sesión de subida terminó sin devolver metadata.');
      }
      return finalItem;
    } finally {
      await raf.close();
    }
  }

  /// Sincronización incremental de cambios en OneDrive mediante /delta.
  Future<Map<String, dynamic>> fetchDelta({String? deltaLink}) async {
    final token = await getAccessToken();
    if (token == null || token.isEmpty) {
      throw StateError('No hay sesión activa de OneDrive.');
    }

    final url = Uri.parse(
      deltaLink ?? 'https://graph.microsoft.com/v1.0/me/drive/root/delta',
    );
    final res = await _http.get(
      url,
      headers: {'Authorization': 'Bearer $token'},
    );
    if (res.statusCode != 200) {
      throw HttpException(
        'Error consultando /delta (${res.statusCode}): ${res.body}',
      );
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  String _generateCodeVerifier() {
    final random = Random.secure();
    final bytes = List<int>.generate(64, (_) => random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }
}
