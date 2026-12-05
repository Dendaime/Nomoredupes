import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'core/dedup_engine.dart';
import 'models/media_fingerprint.dart';
import 'services/google_drive_service.dart';
import 'services/local_cache_service.dart';
import 'services/media_fingerprinter.dart';
import 'services/photo_library_service.dart';
import 'services/supabase_index_service.dart';
import 'services/sync_orchestrator.dart';

const _supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const _supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');
const _googleClientId = String.fromEnvironment('GOOGLE_CLIENT_ID');
const _googleRedirectUri = String.fromEnvironment(
  'GOOGLE_REDIRECT_URI',
  defaultValue:
      'com.googleusercontent.apps.860329180091-er79cpr7gjg0dhbd8doq0lnnua7sp6b9:/oauth2redirect',
);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (_supabaseUrl.isNotEmpty && _supabaseAnonKey.isNotEmpty) {
    await Supabase.initialize(url: _supabaseUrl, anonKey: _supabaseAnonKey);
  }
  runApp(const NomoredupesApp());
}

class NomoredupesApp extends StatelessWidget {
  const NomoredupesApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Nomoredupes',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF1A73E8),
        useMaterial3: true,
      ),
      home: const PrototypeDashboardPage(),
    );
  }
}

class PrototypeDashboardPage extends StatefulWidget {
  const PrototypeDashboardPage({super.key});

  @override
  State<PrototypeDashboardPage> createState() => _PrototypeDashboardPageState();
}

class _PrototypeDashboardPageState extends State<PrototypeDashboardPage> {
  final _engine = const DedupEngine();
  final _cache = LocalCacheService();
  final _photoLibrary = PhotoLibraryService();

  late final GoogleDriveService _googleDrive;
  late final SyncOrchestrator _orchestrator;

  List<DedupEvaluation> _evaluations = [];
  final Set<String> _selectedForDeletion = {};
  DedupStatus? _activeFilter;

  bool _isBusy = false;
  bool _googleDriveSignedIn = false;
  SyncProgress? _progress;

  bool get _hasCloudCredentials =>
      _supabaseUrl.isNotEmpty &&
      _supabaseAnonKey.isNotEmpty &&
      _googleClientId.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _googleDrive = GoogleDriveService(
      clientId: _googleClientId,
      redirectUri: _googleRedirectUri,
    );
    final supabaseIndex = _supabaseUrl.isNotEmpty && _supabaseAnonKey.isNotEmpty
        ? SupabaseIndexService(Supabase.instance.client)
        : null;

    _orchestrator = SyncOrchestrator(
      engine: _engine,
      photoLibrary: _photoLibrary,
      fingerprinter: MediaFingerprinter(engine: _engine, cache: _cache),
      cache: _cache,
      googleDrive: _googleDrive.isConfigured ? _googleDrive : null,
      supabaseIndex: supabaseIndex,
    );

    _checkGoogleDriveSession();
    if (!_hasCloudCredentials) {
      _evaluations = _buildSimulatedEvaluations();
    }
  }

  Future<void> _checkGoogleDriveSession() async {
    if (!_googleDrive.isConfigured) return;
    final token = await _googleDrive.getAccessToken();
    if (mounted) {
      setState(() => _googleDriveSignedIn = token != null && token.isNotEmpty);
    }
  }

  Future<void> _signInGoogleDrive() async {
    try {
      final ok = await _googleDrive.signInWithPkce();
      if (!mounted) return;
      setState(() => _googleDriveSignedIn = ok);
      _showMessage(
        ok ? 'Sesión iniciada en Google Drive.' : 'Inicio de sesión cancelado.',
      );
    } catch (e) {
      _showMessage('Error autenticando Google Drive: $e');
    }
  }

  Future<void> _runScan() async {
    if (_isBusy) return;
    setState(() {
      _isBusy = true;
      _selectedForDeletion.clear();
      _progress = const SyncProgress(
        processed: 0,
        total: 1,
        currentFileName: 'Preparando escaneo...',
        stage: 'Iniciando',
      );
    });

    try {
      if (!_hasCloudCredentials) {
        await Future<void>.delayed(const Duration(milliseconds: 350));
        if (!mounted) return;
        setState(() {
          _evaluations = _buildSimulatedEvaluations();
        });
        _showMessage('Escaneo simulado completado.');
      } else {
        final results = await _orchestrator.scanLibrary(
          onProgress: (p) {
            if (mounted) setState(() => _progress = p);
          },
        );
        if (!mounted) return;
        setState(() => _evaluations = results);
        _showMessage('Escaneo real completado: ${results.length} archivos.');
      }
    } catch (e) {
      _showMessage('Error al escanear: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isBusy = false;
          _progress = null;
        });
      }
    }
  }

  Future<void> _runUploadQueue() async {
    final queue = SyncOrchestrator.selectUploadQueue(_evaluations);
    if (queue.isEmpty || _isBusy) return;

    setState(() {
      _isBusy = true;
      _progress = SyncProgress(
        processed: 0,
        total: queue.length,
        currentFileName: queue.first.localMedia.fileName,
        stage: 'Subiendo a Google Drive',
      );
    });

    try {
      if (!_hasCloudCredentials) {
        final updated = List<DedupEvaluation>.from(_evaluations);
        for (var i = 0; i < queue.length; i++) {
          final item = queue[i];
          if (mounted) {
            setState(() {
              _progress = SyncProgress(
                processed: i + 1,
                total: queue.length,
                currentFileName: item.localMedia.fileName,
                stage: 'Subiendo (simulación)',
              );
            });
          }
          await Future<void>.delayed(const Duration(milliseconds: 250));
          final idx = updated.indexWhere(
            (e) => e.localMedia.localAssetId == item.localMedia.localAssetId,
          );
          if (idx != -1) {
            final remotePath = SyncOrchestrator.buildRemotePath(item.localMedia);
            updated[idx] = DedupEvaluation(
              localMedia: item.localMedia,
              matchedCloudMedia: item.localMedia.copyWith(
                cloudItemId: 'sim-${item.localMedia.localAssetId}',
                cloudPath: '/$remotePath',
              ),
              status: DedupStatus.backedUpSafeToDelete,
              reason: 'Subido e indexado en Google Drive (/$remotePath).',
              hammingDistance: 0,
              matchLayer: 'uploaded_now',
            );
          }
        }
        if (mounted) setState(() => _evaluations = updated);
        _showMessage('${queue.length} archivo(s) subidos (simulación).');
      } else {
        final updated = await _orchestrator.processUploadQueue(
          evaluations: _evaluations,
          onProgress: (p) {
            if (mounted) setState(() => _progress = p);
          },
        );
        if (mounted) setState(() => _evaluations = updated);
        _showMessage('${queue.length} archivo(s) subidos e indexados.');
      }
    } catch (e) {
      _showMessage('Error subiendo cola: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isBusy = false;
          _progress = null;
        });
      }
    }
  }

  Future<void> _deleteSelected() async {
    if (_selectedForDeletion.isEmpty || _isBusy) return;
    final ids = _selectedForDeletion.toList();

    try {
      if (!_hasCloudCredentials) {
        setState(() {
          _evaluations.removeWhere(
            (e) => _selectedForDeletion.contains(e.localMedia.localAssetId),
          );
          _selectedForDeletion.clear();
        });
        _showMessage(
          '${ids.length} archivo(s) enviados a "Eliminados recientemente" (simulación).',
        );
      } else {
        final deleted = await _orchestrator.deleteVerifiedBatch(ids);
        if (!mounted) return;
        setState(() {
          _evaluations.removeWhere(
            (e) => deleted.contains(e.localMedia.localAssetId),
          );
          _selectedForDeletion.removeAll(deleted);
        });
        _showMessage(
          '${deleted.length} archivo(s) movidos a "Eliminados recientemente".',
        );
      }
    } catch (e) {
      _showMessage('Error al eliminar por lotes: $e');
    }
  }

  Future<void> _syncChanges() async {
    if (!_hasCloudCredentials) {
      _showMessage('Sync Google Drive simulado: índice en nube al día (0 cambios).');
      return;
    }
    try {
      final changes = await _orchestrator.syncGoogleDriveChanges();
      _showMessage('Sync Google Drive completado: $changes cambio(s) procesados.');
    } catch (e) {
      _showMessage('Error en sync /changes: $e');
    }
  }

  void _selectAllSafe() {
    setState(() {
      for (final e in _evaluations) {
        if (e.status == DedupStatus.backedUpSafeToDelete) {
          _selectedForDeletion.add(e.localMedia.localAssetId);
        }
      }
    });
  }

  void _showDetailsSheet(DedupEvaluation eval) {
    final local = eval.localMedia;
    final cloud = eval.matchedCloudMedia;

    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                local.fileName,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 6),
              Text(eval.reason),
              const Divider(height: 24),
              _DetailRow(
                label: 'Archivo local',
                value:
                    '${local.width}×${local.height} · ${_formatMb(local.sizeBytes)} · '
                    'EXIF: ${local.hasExif ? "Sí" : "No"} · ${local.qualityScore} pts',
              ),
              if (cloud != null) ...[
                const SizedBox(height: 8),
                _DetailRow(
                  label: 'En Google Drive',
                  value:
                      '${cloud.fileName} (${cloud.width}×${cloud.height} · '
                      '${_formatMb(cloud.sizeBytes)} · ${cloud.qualityScore} pts)',
                ),
              ],
              if (eval.matchLayer != null) ...[
                const SizedBox(height: 8),
                _DetailRow(
                  label: 'Capa de detección',
                  value:
                      '${eval.matchLayer} (Hamming: ${eval.hammingDistance ?? "-"})',
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  void _showMessage(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  String _formatMb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  List<DedupEvaluation> _buildSimulatedEvaluations() {
    final cloudIndex = [
      MediaFingerprint(
        localAssetId: 'cloud-1',
        fileName: 'IMG_2025_001.HEIC',
        mediaType: MediaType.image,
        sizeBytes: 4200000,
        width: 4032,
        height: 3024,
        sha256: 'aaa111',
        phashPrimary: 0x0F0F0F0F0F0F0F0F,
        hasExif: true,
        cameraModel: 'iPhone 15 Pro',
        capturedAt: DateTime(2025, 8, 10, 14, 30),
        cloudItemId: 'gd-001',
        cloudPath: '/Nomoredupes/2025/08/IMG_2025_001.HEIC',
      ),
      MediaFingerprint(
        localAssetId: 'cloud-2',
        fileName: 'WA_2025_playa.jpg',
        mediaType: MediaType.image,
        sizeBytes: 240000,
        width: 1280,
        height: 960,
        sha256: 'bbb222',
        phashPrimary: 0x1111111111111111,
        hasExif: false,
        cloudItemId: 'gd-002',
        cloudPath: '/Nomoredupes/2025/08/WA_2025_playa.jpg',
      ),
      MediaFingerprint(
        localAssetId: 'cloud-3',
        fileName: 'VID_2025_cumple.mov',
        mediaType: MediaType.video,
        sizeBytes: 85000000,
        width: 3840,
        height: 2160,
        durationSec: 24.5,
        sha256: 'ccc333',
        phashFrame15: 0x2222222222222222,
        phashPrimary: 0x3333333333333333,
        phashFrame85: 0x4444444444444444,
        hasExif: true,
        capturedAt: DateTime(2025, 9, 2, 20, 15),
        cloudItemId: 'gd-003',
        cloudPath: '/Nomoredupes/2025/09/VID_2025_cumple.mov',
      ),
    ];

    final localSamples = [
      MediaFingerprint(
        localAssetId: 'ph-asset-1',
        fileName: 'IMG_2025_001.HEIC',
        mediaType: MediaType.image,
        sizeBytes: 4200000,
        width: 4032,
        height: 3024,
        sha256: 'aaa111',
        phashPrimary: 0x0F0F0F0F0F0F0F0F,
        hasExif: true,
        cameraModel: 'iPhone 15 Pro',
        capturedAt: DateTime(2025, 8, 10, 14, 30),
      ),
      MediaFingerprint(
        localAssetId: 'ph-asset-2',
        fileName: 'IMG_2025_playa_original.HEIC',
        mediaType: MediaType.image,
        sizeBytes: 5100000,
        width: 4032,
        height: 3024,
        sha256: 'ddd444',
        phashPrimary: 0x1111111111111113,
        hasExif: true,
        cameraModel: 'iPhone 15 Pro',
        capturedAt: DateTime(2025, 8, 12, 17, 00),
      ),
      MediaFingerprint(
        localAssetId: 'ph-asset-3',
        fileName: 'IMG_2025_nueva.HEIC',
        mediaType: MediaType.image,
        sizeBytes: 3800000,
        width: 4032,
        height: 3024,
        sha256: 'eee555',
        phashPrimary: 0x7777777777777777,
        hasExif: true,
        capturedAt: DateTime(2025, 10, 1, 11, 20),
      ),
      MediaFingerprint(
        localAssetId: 'ph-asset-4',
        fileName: 'IMG_2025_001_recorte.jpg',
        mediaType: MediaType.image,
        sizeBytes: 1200000,
        width: 2400,
        height: 1800,
        sha256: 'fff666',
        phashPrimary: 0x0F0F0F0F0F0F00F0,
        hasExif: false,
      ),
      MediaFingerprint(
        localAssetId: 'ph-asset-5',
        fileName: 'VID_2025_cumple_WA.mp4',
        mediaType: MediaType.video,
        sizeBytes: 12000000,
        width: 1280,
        height: 720,
        durationSec: 24.3,
        sha256: 'ggg777',
        phashFrame15: 0x2222222222222223,
        phashPrimary: 0x3333333333333331,
        phashFrame85: 0x4444444444444445,
        hasExif: false,
      ),
    ];

    return localSamples
        .map((local) => _engine.evaluate(local: local, cloudIndex: cloudIndex))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final safeItems = _evaluations
        .where((e) => e.status == DedupStatus.backedUpSafeToDelete)
        .toList();
    final uploadQueue = SyncOrchestrator.selectUploadQueue(_evaluations);
    final recoverableBytes = safeItems.fold<int>(
      0,
      (sum, e) => sum + e.localMedia.sizeBytes,
    );

    final visibleItems = _activeFilter == null
        ? _evaluations
        : _evaluations.where((e) => e.status == _activeFilter).toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Nomoredupes'),
        actions: [
          IconButton(
            tooltip: 'Sincronizar cambios Google Drive',
            onPressed: _isBusy ? null : _syncChanges,
            icon: const Icon(Icons.cloud_sync_outlined),
          ),
          IconButton(
            tooltip: 'Escanear fototeca',
            onPressed: _isBusy ? null : _runScan,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            color: _hasCloudCredentials
                ? Colors.blue.shade50
                : Colors.amber.shade100,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _hasCloudCredentials
                        ? 'Google Drive · Espacio liberable: ${_formatMb(recoverableBytes)}'
                        : 'Modo Simulación · Espacio liberable: ${_formatMb(recoverableBytes)}',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (_hasCloudCredentials && !_googleDriveSignedIn)
                  TextButton(
                    onPressed: _signInGoogleDrive,
                    child: const Text('Conectar Google Drive'),
                  ),
              ],
            ),
          ),
          if (_progress != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LinearProgressIndicator(value: _progress!.fraction),
                  const SizedBox(height: 4),
                  Text(
                    '${_progress!.stage}: ${_progress!.currentFileName} (${_progress!.processed}/${_progress!.total})',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                FilterChip(
                  label: Text('Todos (${_evaluations.length})'),
                  selected: _activeFilter == null,
                  onSelected: (_) => setState(() => _activeFilter = null),
                ),
                const SizedBox(width: 8),
                FilterChip(
                  label: Text('🟢 Seguros (${safeItems.length})'),
                  selected: _activeFilter == DedupStatus.backedUpSafeToDelete,
                  onSelected: (_) => setState(
                    () => _activeFilter = DedupStatus.backedUpSafeToDelete,
                  ),
                ),
                const SizedBox(width: 8),
                FilterChip(
                  label: Text(
                    '🟡 Mejor (${_evaluations.where((e) => e.status == DedupStatus.superiorReplacementAvailable).length})',
                  ),
                  selected:
                      _activeFilter == DedupStatus.superiorReplacementAvailable,
                  onSelected: (_) => setState(
                    () => _activeFilter =
                        DedupStatus.superiorReplacementAvailable,
                  ),
                ),
                const SizedBox(width: 8),
                FilterChip(
                  label: Text(
                    '🔵 Nuevos (${_evaluations.where((e) => e.status == DedupStatus.newUnique).length})',
                  ),
                  selected: _activeFilter == DedupStatus.newUnique,
                  onSelected: (_) =>
                      setState(() => _activeFilter = DedupStatus.newUnique),
                ),
                const SizedBox(width: 8),
                FilterChip(
                  label: Text(
                    '🟠 Revisar (${_evaluations.where((e) => e.status == DedupStatus.reviewRequired).length})',
                  ),
                  selected: _activeFilter == DedupStatus.reviewRequired,
                  onSelected: (_) => setState(
                    () => _activeFilter = DedupStatus.reviewRequired,
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                if (uploadQueue.isNotEmpty)
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: _isBusy ? null : _runUploadQueue,
                      icon: const Icon(Icons.cloud_upload_outlined),
                      label: Text('Subir cola (${uploadQueue.length})'),
                    ),
                  ),
                if (uploadQueue.isNotEmpty && safeItems.isNotEmpty)
                  const SizedBox(width: 8),
                if (safeItems.isNotEmpty)
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _isBusy ? null : _selectAllSafe,
                      icon: const Icon(Icons.done_all),
                      label: const Text('Sel. seguros'),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: ListView.separated(
              itemCount: visibleItems.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final eval = visibleItems[index];
                final canDelete =
                    eval.status == DedupStatus.backedUpSafeToDelete;
                final isSelected = _selectedForDeletion
                    .contains(eval.localMedia.localAssetId);

                return ListTile(
                  titleAlignment: ListTileTitleAlignment.center,
                  onTap: () => _showDetailsSheet(eval),
                  leading: GestureDetector(
                    onTap: () => _openMediaPreview(eval),
                    child: _MediaThumbnail(
                      assetId: eval.localMedia.localAssetId,
                      isVideo: eval.localMedia.mediaType == MediaType.video,
                      statusColor: _statusColor(eval.status),
                    ),
                  ),
                  title: Text(
                    eval.localMedia.fileName.isEmpty
                        ? 'Sin nombre'
                        : eval.localMedia.fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    '${eval.reason}\n${_formatMb(eval.localMedia.sizeBytes)} · Calidad: ${eval.localMedia.qualityScore} pts',
                  ),
                  isThreeLine: true,
                  trailing: canDelete
                      ? Checkbox(
                          value: isSelected,
                          onChanged: (checked) {
                            setState(() {
                              if (checked == true) {
                                _selectedForDeletion
                                    .add(eval.localMedia.localAssetId);
                              } else {
                                _selectedForDeletion
                                    .remove(eval.localMedia.localAssetId);
                              }
                            });
                          },
                        )
                      : const Icon(Icons.chevron_right),
                );
              },
            ),
          ),
        ],
      ),
      bottomNavigationBar: _selectedForDeletion.isEmpty
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: FilledButton.icon(
                  onPressed: _isBusy ? null : _deleteSelected,
                  icon: const Icon(Icons.delete_outline),
                  label: Text(
                    'Liberar ${_selectedForDeletion.length} archivo(s) respaldados',
                  ),
                ),
              ),
            ),
    );
  }

  void _openMediaPreview(DedupEvaluation eval) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _MediaPreviewPage(evaluation: eval),
      ),
    );
  }

  Color _statusColor(DedupStatus status) {
    switch (status) {
      case DedupStatus.backedUpSafeToDelete:
        return Colors.green;
      case DedupStatus.superiorReplacementAvailable:
        return Colors.amber.shade800;
      case DedupStatus.newUnique:
        return Colors.blue;
      case DedupStatus.reviewRequired:
        return Colors.deepOrange;
    }
  }
}

class _MediaPreviewPage extends StatefulWidget {
  const _MediaPreviewPage({required this.evaluation});

  final DedupEvaluation evaluation;

  @override
  State<_MediaPreviewPage> createState() => _MediaPreviewPageState();
}

class _MediaPreviewPageState extends State<_MediaPreviewPage> {
  Uint8List? _imageBytes;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadFullRes();
  }

  Future<void> _loadFullRes() async {
    try {
      final asset = await AssetEntity.fromId(
        widget.evaluation.localMedia.localAssetId,
      );
      final bytes = await asset?.thumbnailDataWithSize(
        const ThumbnailSize(1600, 1600),
        quality: 92,
      );
      if (mounted) {
        setState(() {
          _imageBytes = bytes;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final media = widget.evaluation.localMedia;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          media.fileName.isEmpty ? 'Vista previa' : media.fileName,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: Center(
        child: _loading
            ? const CircularProgressIndicator(color: Colors.white)
            : _imageBytes == null
                ? const Text(
                    'Vista previa no disponible en modo simulación.',
                    style: TextStyle(color: Colors.white70),
                  )
                : InteractiveViewer(
                    minScale: 1.0,
                    maxScale: 5.0,
                    child: Image.memory(_imageBytes!, fit: BoxFit.contain),
                  ),
      ),
    );
  }
}

class _MediaThumbnail extends StatefulWidget {
  const _MediaThumbnail({
    required this.assetId,
    required this.isVideo,
    required this.statusColor,
  });

  final String assetId;
  final bool isVideo;
  final Color statusColor;

  static final Map<String, Uint8List?> _memoryCache = {};

  @override
  State<_MediaThumbnail> createState() => _MediaThumbnailState();
}

class _MediaThumbnailState extends State<_MediaThumbnail> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _loadThumbnail();
  }

  @override
  void didUpdateWidget(covariant _MediaThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.assetId != widget.assetId) {
      _loadThumbnail();
    }
  }

  Future<void> _loadThumbnail() async {
    if (_MediaThumbnail._memoryCache.containsKey(widget.assetId)) {
      if (mounted) {
        setState(() => _bytes = _MediaThumbnail._memoryCache[widget.assetId]);
      }
      return;
    }

    try {
      final asset = await AssetEntity.fromId(widget.assetId);
      final data = await asset?.thumbnailDataWithSize(
        const ThumbnailSize.square(128),
        quality: 80,
      );
      _MediaThumbnail._memoryCache[widget.assetId] = data;
      if (mounted) setState(() => _bytes = data);
    } catch (_) {
      _MediaThumbnail._memoryCache[widget.assetId] = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 52,
      height: 52,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: _bytes != null
                ? Image.memory(_bytes!, fit: BoxFit.cover)
                : Container(
                    color: widget.statusColor.withValues(alpha: 0.16),
                    child: Icon(
                      widget.isVideo ? Icons.videocam : Icons.photo,
                      color: widget.statusColor,
                    ),
                  ),
          ),
          if (widget.isVideo)
            const Center(
              child: Icon(
                Icons.play_circle_fill,
                color: Colors.white70,
                size: 22,
              ),
            ),
          Positioned(
            right: 2,
            bottom: 2,
            child: Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(
                color: widget.statusColor,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 1.5),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: Theme.of(context)
              .textTheme
              .labelMedium
              ?.copyWith(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 2),
        Text(value),
      ],
    );
  }
}
