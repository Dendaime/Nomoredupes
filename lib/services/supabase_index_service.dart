import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/media_fingerprint.dart';

/// Servicio de acceso al índice multimedia y estado de sincronización en Supabase.
class SupabaseIndexService {
  SupabaseIndexService(this._client);

  final SupabaseClient _client;

  Future<List<MediaFingerprint>> findSimilarMedia(
    MediaFingerprint local, {
    int maxHamming = 10,
  }) async {
    final response = await _client.rpc(
      'find_similar_media',
      params: {
        'p_sha256': local.sha256,
        'p_media_type': local.mediaType == MediaType.image ? 'image' : 'video',
        'p_phash_primary': local.phashPrimary,
        'p_phash_frame_15': local.phashFrame15,
        'p_phash_frame_85': local.phashFrame85,
        'p_duration_sec': local.durationSec,
        'p_max_hamming': maxHamming,
      },
    );

    final rows = (response as List<dynamic>).cast<Map<String, dynamic>>();
    return rows.map(MediaFingerprint.fromSupabaseRow).toList();
  }

  Future<List<MediaFingerprint>> fetchAllCloudMedia({int limit = 200}) async {
    final rows = await _client
        .from('cloud_media_index')
        .select()
        .order('captured_at', ascending: false)
        .limit(limit);
    return (rows as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .map(MediaFingerprint.fromSupabaseRow)
        .toList();
  }

  Future<void> upsertCloudMedia(
    MediaFingerprint media, {
    String? uploadedFromDevice,
  }) async {
    await _client.from('cloud_media_index').upsert(
          media.toSupabaseRow(uploadedFromDevice: uploadedFromDevice),
          onConflict: 'cloud_item_id',
        );
  }

  Future<String?> getSyncToken() async {
    final row = await _client
        .from('cloud_sync_state')
        .select('sync_token')
        .eq('id', 'gdrive_default')
        .maybeSingle();
    return row?['sync_token'] as String?;
  }

  Future<void> saveSyncToken(String syncToken) async {
    await _client.from('cloud_sync_state').upsert({
      'id': 'gdrive_default',
      'sync_token': syncToken,
      'last_synced_at': DateTime.now().toUtc().toIso8601String(),
    });
  }
}
