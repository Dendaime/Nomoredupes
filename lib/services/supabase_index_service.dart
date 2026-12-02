import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/media_fingerprint.dart';

/// Servicio de acceso al índice multimedia y estado delta en Supabase.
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

  Future<void> upsertCloudMedia(
    MediaFingerprint media, {
    String? uploadedFromDevice,
  }) async {
    await _client.from('cloud_media_index').upsert(
          media.toSupabaseRow(uploadedFromDevice: uploadedFromDevice),
          onConflict: 'onedrive_item_id',
        );
  }

  Future<String?> getDeltaLink() async {
    final row = await _client
        .from('onedrive_sync_state')
        .select('delta_link')
        .eq('id', 'default')
        .maybeSingle();
    return row?['delta_link'] as String?;
  }

  Future<void> saveDeltaLink(String deltaLink) async {
    await _client.from('onedrive_sync_state').upsert({
      'id': 'default',
      'delta_link': deltaLink,
      'last_synced_at': DateTime.now().toUtc().toIso8601String(),
    });
  }
}
