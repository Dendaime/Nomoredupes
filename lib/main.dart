import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:share_plus/share_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'core/dedup_engine.dart';
import 'models/media_fingerprint.dart';
import 'services/google_drive_service.dart';
import 'services/local_cache_service.dart';
import 'services/media_fingerprinter.dart';
import 'services/photo_library_service.dart';
import 'services/smart_classifier.dart';
import 'services/supabase_index_service.dart';
import 'services/sync_orchestrator.dart';

const _supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const _supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');
const _googleClientId = String.fromEnvironment('GOOGLE_CLIENT_ID');
const _geminiApiKey = String.fromEnvironment('GEMINI_API_KEY');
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
  runApp(const UniAlbumApp());
}

class UniAlbumApp extends StatelessWidget {
  const UniAlbumApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'UniAlbum',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF1E8E3E),
        useMaterial3: true,
      ),
      home: const UniAlbumHomePage(),
    );
  }
}

class UniAlbumHomePage extends StatefulWidget {
  const UniAlbumHomePage({super.key});

  @override
  State<UniAlbumHomePage> createState() => _UniAlbumHomePageState();
}

class _UniAlbumHomePageState extends State<UniAlbumHomePage> {
  final _engine = const DedupEngine();
  final _cache = LocalCacheService();
  final _photoLibrary = PhotoLibraryService();
  final _classifier = SmartClassifier(geminiApiKey: _geminiApiKey);

  late final GoogleDriveService _googleDrive;
  late final SyncOrchestrator _orchestrator;
  SupabaseIndexService? _supabaseIndex;

  // 0 = Dispositivo, 1 = En Drive
  int _tabIndex = 0;

  List<DedupEvaluation> _evaluations = [];
  List<MediaFingerprint> _driveItems = [];
  final Map<String, String> _tagsByAssetId = {};
  final Set<String> _aiClassifiedIds = {};
  final Set<String> _selectedIds = {};

  DedupStatus? _statusFilter;
  String? _tagFilter;
  String? _driveDateFilter; // formato 'YYYY/MM'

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
    _supabaseIndex = _supabaseUrl.isNotEmpty && _supabaseAnonKey.isNotEmpty
        ? SupabaseIndexService(Supabase.instance.client)
        : null;

    _orchestrator = SyncOrchestrator(
      engine: _engine,
      photoLibrary: _photoLibrary,
      fingerprinter: MediaFingerprinter(engine: _engine, cache: _cache),
      cache: _cache,
      googleDrive: _googleDrive.isConfigured ? _googleDrive : null,
      supabaseIndex: _supabaseIndex,
    );

    _checkGoogleDriveSession();
    _loadSavedAiTags();
    if (!_hasCloudCredentials) {
      _evaluations = _buildSimulatedEvaluations();
      _classifyAllLocal(_evaluations);
    }
  }

  Future<void> _loadSavedAiTags() async {
    try {
      final saved = await _cache.loadAllAiTags();
      if (saved.isNotEmpty && mounted) {
        setState(() {
          _tagsByAssetId.addAll(saved);
          _aiClassifiedIds.addAll(saved.keys);
        });
      }
    } catch (_) {}
  }

  void _classifyAllLocal(List<DedupEvaluation> evals) {
    for (final e in evals) {
      _tagsByAssetId.putIfAbsent(
        e.localMedia.localAssetId,
        () => _classifier.classifyHeuristic(e.localMedia),
      );
    }
  }

  String _tagOf(MediaFingerprint media) {
    return _tagsByAssetId[media.localAssetId] ??
        _classifier.classifyHeuristic(media);
  }

  Map<String, int> _computeRawTagCounts(Iterable<MediaFingerprint> items) {
    final counts = <String, int>{};
    for (final m in items) {
      final tag = _tagOf(m);
      counts[tag] = (counts[tag] ?? 0) + 1;
    }
    return counts;
  }

  /// Agrupa en "Otros" cualquier categoría dinámica que no supere las 5 coincidencias.
  String _displayTagOf(
    MediaFingerprint media,
    Map<String, int> rawCounts,
  ) {
    final raw = _tagOf(media);
    if (raw == 'Videos' || raw == 'Sin clasificar' || raw == 'Otros') {
      return raw;
    }
    return (rawCounts[raw] ?? 0) > 5 ? raw : 'Otros';
  }

  Future<void> _setKeepAwake(bool enabled) async {
    try {
      if (enabled) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (_) {}
  }

  Future<void> _classifyWithGeminiAi() async {
    if (_isBusy || !_classifier.hasVisionAi) return;
    final pending = _evaluations
        .where(
          (e) =>
              e.localMedia.mediaType == MediaType.image &&
              !_aiClassifiedIds.contains(e.localMedia.localAssetId),
        )
        .toList();

    if (pending.isEmpty) {
      _showMessage('Todas las fotos ya fueron clasificadas con IA.');
      return;
    }

    await _setKeepAwake(true);
    setState(() {
      _isBusy = true;
      _progress = SyncProgress(
        processed: 0,
        total: pending.length,
        currentFileName: 'Preparando lotes para Gemini...',
        stage: 'Clasificando con IA',
      );
    });

    const batchSize = 15;
    var classifiedCount = 0;

    try {
      for (var start = 0; start < pending.length; start += batchSize) {
        final end = (start + batchSize).clamp(0, pending.length);
        final chunk = pending.sublist(start, end);

        final batchIds = <String>[];
        final batchThumbs = <Uint8List>[];

        for (final eval in chunk) {
          final asset = await AssetEntity.fromId(eval.localMedia.localAssetId);
          final thumb = await asset?.thumbnailDataWithSize(
            const ThumbnailSize(192, 192),
            format: ThumbnailFormat.jpeg,
            quality: 65,
          );
          if (thumb != null) {
            batchIds.add(eval.localMedia.localAssetId);
            batchThumbs.add(thumb);
          }
        }

        if (batchThumbs.isNotEmpty) {
          List<String>? tags;
          for (var attempt = 0; attempt < 3; attempt++) {
            try {
              tags = await _classifier.classifyBatchWithVision(batchThumbs);
              break;
            } catch (err) {
              if (err.toString().contains('(429)') && attempt < 2) {
                if (mounted) {
                  setState(() {
                    _progress = SyncProgress(
                      processed: start,
                      total: pending.length,
                      currentFileName: 'Límite de cuota, reintentando en 6s...',
                      stage: 'Clasificando con IA',
                    );
                  });
                }
                await Future<void>.delayed(const Duration(seconds: 6));
              } else {
                rethrow;
              }
            }
          }

          if (tags != null) {
            final batchSaved = <String, String>{};
            for (var i = 0; i < batchIds.length; i++) {
              _tagsByAssetId[batchIds[i]] = tags[i];
              _aiClassifiedIds.add(batchIds[i]);
              batchSaved[batchIds[i]] = tags[i];
              classifiedCount++;
            }
            await _cache.saveAiTags(batchSaved);
          }
        }

        if (mounted) {
          setState(() {
            _progress = SyncProgress(
              processed: end,
              total: pending.length,
              currentFileName: 'Lote $end/${pending.length}',
              stage: 'Clasificando con IA',
            );
          });
        }

        // Pausa breve para respetar el límite de peticiones por minuto de Gemini
        if (end < pending.length) {
          await Future<void>.delayed(const Duration(milliseconds: 1500));
        }
      }
      _showMessage('IA clasificó $classifiedCount foto(s) dinámicamente.');
    } catch (e) {
      _showMessage(
        'Clasificadas $classifiedCount fotos. Pausado por: $e',
      );
    } finally {
      await _setKeepAwake(false);
      if (mounted) {
        setState(() {
          _isBusy = false;
          _progress = null;
        });
      }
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
    await _setKeepAwake(true);
    setState(() {
      _isBusy = true;
      _selectedIds.clear();
      _progress = const SyncProgress(
        processed: 0,
        total: 1,
        currentFileName: 'Preparando escaneo...',
        stage: 'Iniciando',
      );
    });

    try {
      if (!_hasCloudCredentials) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (!mounted) return;
        final sim = _buildSimulatedEvaluations();
        _classifyAllLocal(sim);
        setState(() => _evaluations = sim);
        _showMessage('Escaneo simulado completado.');
      } else {
        final results = await _orchestrator.scanLibrary(
          onProgress: (p) {
            if (mounted) setState(() => _progress = p);
          },
        );
        _classifyAllLocal(results);
        if (!mounted) return;
        setState(() => _evaluations = results);
        _showMessage('Escaneo real completado: ${results.length} archivos.');
      }
    } catch (e) {
      _showMessage('Error al escanear: $e');
    } finally {
      await _setKeepAwake(false);
      if (mounted) {
        setState(() {
          _isBusy = false;
          _progress = null;
        });
      }
    }
  }

  Future<void> _loadDriveItems() async {
    if (_isBusy) return;
    setState(() => _isBusy = true);
    try {
      if (_supabaseIndex == null) {
        setState(() {
          _driveItems = _evaluations
              .where((e) => e.matchedCloudMedia != null)
              .map((e) => e.matchedCloudMedia!)
              .toList();
        });
      } else {
        final items = await _supabaseIndex!.fetchAllCloudMedia();
        if (mounted) setState(() => _driveItems = items);
      }
    } catch (e) {
      _showMessage('Error cargando archivos de Drive: $e');
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _uploadSelected() async {
    if (_selectedIds.isEmpty || _isBusy) return;
    final idsToUpload = Set<String>.from(_selectedIds);

    await _setKeepAwake(true);
    setState(() {
      _isBusy = true;
      _progress = SyncProgress(
        processed: 0,
        total: idsToUpload.length,
        currentFileName: 'Preparando subida...',
        stage: 'Subiendo a Google Drive',
      );
    });

    try {
      if (!_hasCloudCredentials) {
        final updated = List<DedupEvaluation>.from(_evaluations);
        for (var i = 0; i < updated.length; i++) {
          final item = updated[i];
          if (!idsToUpload.contains(item.localMedia.localAssetId)) continue;
          final remotePath = SyncOrchestrator.buildRemotePath(item.localMedia);
          updated[i] = DedupEvaluation(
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
        if (mounted) {
          setState(() {
            _evaluations = updated;
            _selectedIds.clear();
          });
        }
        _showMessage('${idsToUpload.length} archivo(s) subidos (simulación).');
      } else {
        final updated = await _orchestrator.processUploadQueue(
          evaluations: _evaluations,
          selectedAssetIds: idsToUpload,
          onProgress: (p) {
            if (mounted) setState(() => _progress = p);
          },
        );
        if (mounted) {
          setState(() {
            _evaluations = updated;
            _selectedIds.clear();
          });
        }
        _showMessage('${idsToUpload.length} archivo(s) subidos e indexados.');
      }
    } catch (e) {
      _showMessage('Error subiendo seleccionados: $e');
    } finally {
      await _setKeepAwake(false);
      if (mounted) {
        setState(() {
          _isBusy = false;
          _progress = null;
        });
      }
    }
  }

  Future<void> _deleteSelected() async {
    if (_selectedIds.isEmpty || _isBusy) return;
    final ids = _selectedIds.toList();

    try {
      if (!_hasCloudCredentials) {
        setState(() {
          _evaluations.removeWhere(
            (e) => _selectedIds.contains(e.localMedia.localAssetId),
          );
          _selectedIds.clear();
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
          _selectedIds.removeAll(deleted);
        });
        _showMessage(
          '${deleted.length} archivo(s) movidos a "Eliminados recientemente".',
        );
      }
    } catch (e) {
      _showMessage('Error al eliminar por lotes: $e');
    }
  }

  Future<void> _shareAssetIds(Iterable<String> assetIds) async {
    if (assetIds.isEmpty || _isBusy) return;
    setState(() => _isBusy = true);
    try {
      final files = <XFile>[];
      for (final id in assetIds) {
        final asset = await AssetEntity.fromId(id);
        final file = await (asset?.originFile ?? asset?.file);
        if (file != null && await file.exists()) {
          files.add(XFile(file.path));
        }
      }
      if (files.isEmpty) {
        _showMessage('No se pudieron preparar archivos para compartir.');
        return;
      }
      final screenSize = MediaQuery.sizeOf(context);
      await Share.shareXFiles(
        files,
        sharePositionOrigin: Rect.fromLTWH(
          0,
          0,
          screenSize.width,
          screenSize.height / 2,
        ),
      );
    } catch (e) {
      _showMessage('Error al compartir: $e');
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _syncChanges() async {
    if (!_hasCloudCredentials) {
      _showMessage('Sync Google Drive simulado: índice al día (0 cambios).');
      return;
    }
    try {
      final changes = await _orchestrator.syncGoogleDriveChanges();
      _showMessage('Sync Google Drive completado: $changes cambio(s).');
      if (_tabIndex == 1) await _loadDriveItems();
    } catch (e) {
      _showMessage('Error en sync /changes: $e');
    }
  }

  Future<bool> _uploadSingleItem(DedupEvaluation item) async {
    final id = item.localMedia.localAssetId;
    try {
      if (!_hasCloudCredentials) {
        final idx = _evaluations.indexWhere(
          (e) => e.localMedia.localAssetId == id,
        );
        if (idx != -1) {
          final remotePath = SyncOrchestrator.buildRemotePath(item.localMedia);
          setState(() {
            _evaluations[idx] = DedupEvaluation(
              localMedia: item.localMedia,
              matchedCloudMedia: item.localMedia.copyWith(
                cloudItemId: 'sim-$id',
                cloudPath: '/$remotePath',
              ),
              status: DedupStatus.backedUpSafeToDelete,
              reason: 'Subido e indexado en Google Drive (/$remotePath).',
              hammingDistance: 0,
              matchLayer: 'uploaded_now',
            );
            _selectedIds.remove(id);
          });
        }
        return true;
      } else {
        final updated = await _orchestrator.processUploadQueue(
          evaluations: _evaluations,
          selectedAssetIds: {id},
        );
        if (mounted) {
          setState(() {
            _evaluations = updated;
            _selectedIds.remove(id);
          });
        }
        return true;
      }
    } catch (e) {
      _showMessage('Error subiendo archivo: $e');
      return false;
    }
  }

  Future<bool> _deleteSingleItem(DedupEvaluation item) async {
    final id = item.localMedia.localAssetId;
    try {
      if (!_hasCloudCredentials) {
        setState(() {
          _evaluations.removeWhere((e) => e.localMedia.localAssetId == id);
          _selectedIds.remove(id);
        });
        return true;
      } else {
        final deleted = await _orchestrator.deleteVerifiedBatch([id]);
        if (deleted.isEmpty) return false;
        if (mounted) {
          setState(() {
            _evaluations.removeWhere(
              (e) => deleted.contains(e.localMedia.localAssetId),
            );
            _selectedIds.removeAll(deleted);
          });
        }
        return true;
      }
    } catch (e) {
      _showMessage('Error eliminando archivo: $e');
      return false;
    }
  }

  void _openMediaPreview(List<DedupEvaluation> items, int initialIndex) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _MediaPreviewPage(
          items: List<DedupEvaluation>.from(items),
          initialIndex: initialIndex,
          onUpload: _uploadSingleItem,
          onDelete: _deleteSingleItem,
        ),
      ),
    );
  }

  void _showDetailsSheet(DedupEvaluation eval) {
    final local = eval.localMedia;
    final cloud = eval.matchedCloudMedia;
    final currentTag = _tagOf(local);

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
                local.fileName.isEmpty ? 'Sin nombre' : local.fileName,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 6),
              Text(eval.reason),
              const SizedBox(height: 12),
              Row(
                children: [
                  const Text(
                    'Categoría IA: ',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  Chip(
                    avatar: Icon(SmartClassifier.iconForTag(currentTag), size: 18),
                    label: Text(currentTag),
                  ),
                ],
              ),
              const Divider(height: 20),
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
                      '${cloud.cloudPath ?? cloud.fileName} (${cloud.qualityScore} pts)',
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

  String _formatMb(int bytes) =>
      '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  String _yearMonthOf(DateTime? dt) {
    if (dt == null) return 'Sin fecha';
    return '${dt.year.toString().padLeft(4, '0')}/${dt.month.toString().padLeft(2, '0')}';
  }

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
        capturedAt: DateTime(2025, 8, 10, 14, 30),
        cloudItemId: 'gd-001',
        cloudPath: '/2025/08/20250810_143000.HEIC',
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
        capturedAt: DateTime(2025, 8, 10, 14, 30),
      ),
      MediaFingerprint(
        localAssetId: 'ph-asset-2',
        fileName: 'Screenshot_2025_factura.png',
        mediaType: MediaType.image,
        sizeBytes: 620000,
        width: 1179,
        height: 2556,
        sha256: 'eee555',
        phashPrimary: 0x7777777777777777,
        hasExif: false,
        capturedAt: DateTime(2025, 10, 1, 11, 20),
      ),
    ];

    return localSamples
        .map((local) => _engine.evaluate(local: local, cloudIndex: cloudIndex))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      drawer: _buildSmartFilterDrawer(),
      appBar: AppBar(
        title: Text(
          _tabIndex == 0
              ? (_tagFilter == null ? 'UniAlbum' : 'UniAlbum · $_tagFilter')
              : 'En Google Drive',
        ),
        actions: [
          IconButton(
            tooltip: 'Sincronizar cambios Google Drive',
            onPressed: _isBusy ? null : _syncChanges,
            icon: const Icon(Icons.cloud_sync_outlined),
          ),
          IconButton(
            tooltip: _tabIndex == 0 ? 'Escanear fototeca' : 'Actualizar Drive',
            onPressed: _isBusy
                ? null
                : (_tabIndex == 0 ? _runScan : _loadDriveItems),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _tabIndex == 0 ? _buildDeviceTab() : _buildDriveTab(),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_tabIndex == 0 && _selectedIds.isNotEmpty)
            Container(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _isBusy ? null : _uploadSelected,
                      icon: const Icon(Icons.cloud_upload_outlined, size: 18),
                      label: Text('Subir (${_selectedIds.length})'),
                    ),
                  ),
                  const SizedBox(width: 6),
                  IconButton.filledTonal(
                    tooltip: 'Compartir (${_selectedIds.length})',
                    onPressed: _isBusy
                        ? null
                        : () => _shareAssetIds(_selectedIds),
                    icon: const Icon(Icons.ios_share),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: _isBusy ? null : _deleteSelected,
                      icon: const Icon(Icons.delete_outline, size: 18),
                      label: Text('Eliminar (${_selectedIds.length})'),
                    ),
                  ),
                ],
              ),
            ),
          NavigationBar(
            selectedIndex: _tabIndex,
            onDestinationSelected: (idx) {
              setState(() => _tabIndex = idx);
              if (idx == 1) _loadDriveItems();
            },
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.phone_iphone_outlined),
                selectedIcon: Icon(Icons.phone_iphone),
                label: 'Dispositivo',
              ),
              NavigationDestination(
                icon: Icon(Icons.cloud_outlined),
                selectedIcon: Icon(Icons.cloud),
                label: 'En Drive',
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSmartFilterDrawer() {
    final sourceItems = _tabIndex == 0
        ? _evaluations.map((e) => e.localMedia).toList()
        : _driveItems;

    final rawCounts = _computeRawTagCounts(sourceItems);
    final tagCounts = <String, int>{};
    for (final m in sourceItems) {
      final displayTag = _displayTagOf(m, rawCounts);
      tagCounts[displayTag] = (tagCounts[displayTag] ?? 0) + 1;
    }
    final sortedTags = tagCounts.entries.toList()
      ..sort((a, b) {
        if (a.key == 'Otros') return 1;
        if (b.key == 'Otros') return -1;
        return b.value.compareTo(a.value);
      });

    return Drawer(
      child: SafeArea(
        child: ListView(
          padding: EdgeInsets.zero,
          children: [
            DrawerHeader(
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primaryContainer,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Image.asset(
                          'assets/unialbum_logo.png',
                          width: 48,
                          height: 48,
                          fit: BoxFit.cover,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'UniAlbum',
                            style: Theme.of(context)
                                .textTheme
                                .titleLarge
                                ?.copyWith(fontWeight: FontWeight.bold),
                          ),
                          Text(
                            _classifier.hasVisionAi
                                ? 'Filtros IA dinámicos'
                                : 'Filtros inteligentes',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (_classifier.hasVisionAi && _tabIndex == 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: FilledButton.tonalIcon(
                  onPressed: _isBusy
                      ? null
                      : () {
                          Navigator.pop(context);
                          _classifyWithGeminiAi();
                        },
                  icon: const Icon(Icons.auto_awesome),
                  label: const Text('Clasificar fotos con IA'),
                ),
              ),
            ListTile(
              leading: const Icon(Icons.apps),
              title: const Text('Todas las categorías'),
              trailing: Text('${sourceItems.length}'),
              selected: _tagFilter == null,
              onTap: () {
                setState(() => _tagFilter = null);
                Navigator.pop(context);
              },
            ),
            const Divider(),
            for (final entry in sortedTags)
              ListTile(
                leading: Icon(SmartClassifier.iconForTag(entry.key)),
                title: Text(entry.key),
                trailing: Text('${entry.value}'),
                selected: _tagFilter == entry.key,
                onTap: () {
                  setState(() => _tagFilter = entry.key);
                  Navigator.pop(context);
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildDeviceTab() {
    final rawCounts = _computeRawTagCounts(
      _evaluations.map((e) => e.localMedia),
    );
    final visibleItems = _evaluations.where((e) {
      if (_statusFilter != null && e.status != _statusFilter) return false;
      if (_tagFilter != null &&
          _displayTagOf(e.localMedia, rawCounts) != _tagFilter) {
        return false;
      }
      return true;
    }).toList();

    final safeCount = _evaluations
        .where((e) => e.status == DedupStatus.backedUpSafeToDelete)
        .length;
    final recoverableBytes = _evaluations
        .where((e) => e.status == DedupStatus.backedUpSafeToDelete)
        .fold<int>(0, (sum, e) => sum + e.localMedia.sizeBytes);

    return Column(
      children: [
        Container(
          width: double.infinity,
          color: _hasCloudCredentials
              ? Colors.green.shade50
              : Colors.amber.shade100,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  _hasCloudCredentials
                      ? 'Google Drive · Liberable: ${_formatMb(recoverableBytes)}'
                      : 'Modo Simulación · Liberable: ${_formatMb(recoverableBytes)}',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (_hasCloudCredentials && !_googleDriveSignedIn)
                TextButton(
                  onPressed: _signInGoogleDrive,
                  child: const Text('Conectar Drive'),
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
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              FilterChip(
                label: Text('Todos (${_evaluations.length})'),
                selected: _statusFilter == null,
                onSelected: (_) => setState(() => _statusFilter = null),
              ),
              const SizedBox(width: 8),
              FilterChip(
                label: Text('🟢 Seguros ($safeCount)'),
                selected: _statusFilter == DedupStatus.backedUpSafeToDelete,
                onSelected: (_) => setState(
                  () => _statusFilter = DedupStatus.backedUpSafeToDelete,
                ),
              ),
              const SizedBox(width: 8),
              FilterChip(
                label: Text(
                  '🔵 Nuevos (${_evaluations.where((e) => e.status == DedupStatus.newUnique).length})',
                ),
                selected: _statusFilter == DedupStatus.newUnique,
                onSelected: (_) =>
                    setState(() => _statusFilter = DedupStatus.newUnique),
              ),
              const SizedBox(width: 8),
              FilterChip(
                label: Text(
                  '🟡 Mejor (${_evaluations.where((e) => e.status == DedupStatus.superiorReplacementAvailable).length})',
                ),
                selected:
                    _statusFilter == DedupStatus.superiorReplacementAvailable,
                onSelected: (_) => setState(
                  () =>
                      _statusFilter = DedupStatus.superiorReplacementAvailable,
                ),
              ),
              const SizedBox(width: 8),
              FilterChip(
                label: Text(
                  '🟠 Revisar (${_evaluations.where((e) => e.status == DedupStatus.reviewRequired).length})',
                ),
                selected: _statusFilter == DedupStatus.reviewRequired,
                onSelected: (_) =>
                    setState(() => _statusFilter = DedupStatus.reviewRequired),
              ),
            ],
          ),
        ),
        if (visibleItems.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _isBusy
                        ? null
                        : () {
                            setState(() {
                              for (final e in visibleItems) {
                                _selectedIds.add(e.localMedia.localAssetId);
                              }
                            });
                          },
                    icon: const Icon(Icons.select_all),
                    label: Text('Sel. visibles (${visibleItems.length})'),
                  ),
                ),
                if (_selectedIds.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    onPressed: _isBusy
                        ? null
                        : () => setState(() => _selectedIds.clear()),
                    icon: const Icon(Icons.clear),
                    label: const Text('Limpiar'),
                  ),
                ],
              ],
            ),
          ),
        const SizedBox(height: 4),
        Expanded(
          child: visibleItems.isEmpty
              ? const Center(
                  child: Text('Toca ↻ arriba a la derecha para escanear.'),
                )
              : ListView.separated(
                  itemCount: visibleItems.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final eval = visibleItems[index];
                    final isSelected =
                        _selectedIds.contains(eval.localMedia.localAssetId);
                    final tag = _tagOf(eval.localMedia);

                    return ListTile(
                      titleAlignment: ListTileTitleAlignment.center,
                      onTap: () => _showDetailsSheet(eval),
                      leading: GestureDetector(
                        onTap: () => _openMediaPreview(visibleItems, index),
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
                        '$tag · ${_formatMb(eval.localMedia.sizeBytes)} · ${eval.localMedia.qualityScore} pts\n${eval.reason}',
                      ),
                      isThreeLine: true,
                      trailing: Checkbox(
                        value: isSelected,
                        onChanged: (checked) {
                          setState(() {
                            if (checked == true) {
                              _selectedIds.add(eval.localMedia.localAssetId);
                            } else {
                              _selectedIds.remove(eval.localMedia.localAssetId);
                            }
                          });
                        },
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildDriveTab() {
    final rawCounts = _computeRawTagCounts(_driveItems);
    final dateBuckets = _driveItems
        .map((m) => _yearMonthOf(m.capturedAt))
        .toSet()
        .toList()
      ..sort((a, b) => b.compareTo(a));

    final visibleDrive = _driveItems.where((m) {
      if (_driveDateFilter != null &&
          _yearMonthOf(m.capturedAt) != _driveDateFilter) {
        return false;
      }
      if (_tagFilter != null && _displayTagOf(m, rawCounts) != _tagFilter) {
        return false;
      }
      return true;
    }).toList();

    return Column(
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              FilterChip(
                label: Text('Todas las fechas (${_driveItems.length})'),
                selected: _driveDateFilter == null,
                onSelected: (_) => setState(() => _driveDateFilter = null),
              ),
              for (final ym in dateBuckets) ...[
                const SizedBox(width: 8),
                FilterChip(
                  label: Text(ym),
                  selected: _driveDateFilter == ym,
                  onSelected: (_) => setState(() => _driveDateFilter = ym),
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: visibleDrive.isEmpty
              ? const Center(
                  child: Text('No hay archivos en Google Drive con este filtro.'),
                )
              : ListView.separated(
                  itemCount: visibleDrive.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final item = visibleDrive[index];
                    final tag = _tagOf(item);
                    return ListTile(
                      titleAlignment: ListTileTitleAlignment.center,
                      onTap: item.cloudItemId == null
                          ? null
                          : () {
                              Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => _DriveMediaViewerPage(
                                    media: item,
                                    googleDrive: _googleDrive,
                                  ),
                                ),
                              );
                            },
                      leading: _DriveThumbnail(
                        fileId: item.cloudItemId,
                        isVideo: item.mediaType == MediaType.video,
                        googleDrive: _googleDrive,
                      ),
                      title: Text(
                        item.cloudPath ?? item.fileName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      subtitle: Text(
                        '$tag · ${_yearMonthOf(item.capturedAt)} · ${_formatMb(item.sizeBytes)} · ${item.qualityScore} pts',
                      ),
                      trailing: const Icon(Icons.chevron_right),
                    );
                  },
                ),
        ),
      ],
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
  const _MediaPreviewPage({
    required this.items,
    required this.initialIndex,
    required this.onUpload,
    required this.onDelete,
  });

  final List<DedupEvaluation> items;
  final int initialIndex;
  final Future<bool> Function(DedupEvaluation item) onUpload;
  final Future<bool> Function(DedupEvaluation item) onDelete;

  @override
  State<_MediaPreviewPage> createState() => _MediaPreviewPageState();
}

class _MediaPreviewPageState extends State<_MediaPreviewPage> {
  late List<DedupEvaluation> _items;
  late int _currentIndex;
  Uint8List? _imageBytes;
  bool _loading = true;
  bool _actionBusy = false;

  @override
  void initState() {
    super.initState();
    _items = List<DedupEvaluation>.from(widget.items);
    _currentIndex = widget.initialIndex.clamp(0, _items.length - 1);
    _loadCurrentImage();
  }

  Future<void> _loadCurrentImage() async {
    if (_items.isEmpty) return;
    setState(() {
      _loading = true;
      _imageBytes = null;
    });
    try {
      final asset = await AssetEntity.fromId(
        _items[_currentIndex].localMedia.localAssetId,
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

  void _goTo(int nextIndex) {
    if (_actionBusy || nextIndex < 0 || nextIndex >= _items.length) return;
    setState(() => _currentIndex = nextIndex);
    _loadCurrentImage();
  }

  Future<void> _handleUpload() async {
    if (_actionBusy || _items.isEmpty) return;
    setState(() => _actionBusy = true);
    final ok = await widget.onUpload(_items[_currentIndex]);
    if (!mounted) return;
    setState(() => _actionBusy = false);
    if (ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Subido a Google Drive.'),
          duration: Duration(seconds: 1),
        ),
      );
      if (_currentIndex + 1 < _items.length) {
        _goTo(_currentIndex + 1);
      } else {
        Navigator.of(context).pop();
      }
    }
  }

  Future<void> _handleDelete() async {
    if (_actionBusy || _items.isEmpty) return;
    setState(() => _actionBusy = true);
    final ok = await widget.onDelete(_items[_currentIndex]);
    if (!mounted) return;
    setState(() => _actionBusy = false);
    if (ok) {
      _items.removeAt(_currentIndex);
      if (_items.isEmpty) {
        Navigator.of(context).pop();
        return;
      }
      if (_currentIndex >= _items.length) {
        _currentIndex = _items.length - 1;
      }
      setState(() {});
      _loadCurrentImage();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_items.isEmpty) {
      return const Scaffold(backgroundColor: Colors.black);
    }
    final media = _items[_currentIndex].localMedia;
    final hasPrev = _currentIndex > 0;
    final hasNext = _currentIndex < _items.length - 1;

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          '${_currentIndex + 1}/${_items.length} · ${media.fileName.isEmpty ? "Vista previa" : media.fileName}',
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            tooltip: 'Compartir',
            onPressed: _actionBusy
                ? null
                : () async {
                    final asset = await AssetEntity.fromId(media.localAssetId);
                    final file = await (asset?.originFile ?? asset?.file);
                    if (file != null && await file.exists()) {
                      final screenSize = MediaQuery.sizeOf(context);
                      await Share.shareXFiles(
                        [XFile(file.path)],
                        sharePositionOrigin: Rect.fromLTWH(
                          0,
                          0,
                          screenSize.width,
                          screenSize.height / 2,
                        ),
                      );
                    }
                  },
            icon: const Icon(Icons.ios_share),
          ),
        ],
      ),
      body: Stack(
        children: [
          Center(
            child: _loading
                ? const CircularProgressIndicator(color: Colors.white)
                : _imageBytes == null
                    ? const Text(
                        'Vista previa no disponible en modo simulación.',
                        style: TextStyle(color: Colors.white70),
                      )
                    : InteractiveViewer(
                        key: ValueKey(media.localAssetId),
                        minScale: 1.0,
                        maxScale: 5.0,
                        child: Image.memory(_imageBytes!, fit: BoxFit.contain),
                      ),
          ),
          if (_actionBusy)
            const ColoredBox(
              color: Colors.black45,
              child: Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),
            ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Container(
          color: Colors.black87,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              IconButton(
                tooltip: 'Anterior',
                onPressed: hasPrev && !_actionBusy
                    ? () => _goTo(_currentIndex - 1)
                    : null,
                color: Colors.white,
                disabledColor: Colors.white24,
                icon: const Icon(Icons.chevron_left, size: 32),
              ),
              FilledButton.icon(
                onPressed: _actionBusy ? null : _handleUpload,
                icon: const Icon(Icons.cloud_upload_outlined),
                label: const Text('Cargar'),
              ),
              FilledButton.tonalIcon(
                onPressed: _actionBusy ? null : _handleDelete,
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.red.shade900,
                  foregroundColor: Colors.white,
                ),
                icon: const Icon(Icons.delete_outline),
                label: const Text('Eliminar'),
              ),
              IconButton(
                tooltip: 'Siguiente',
                onPressed: hasNext && !_actionBusy
                    ? () => _goTo(_currentIndex + 1)
                    : null,
                color: Colors.white,
                disabledColor: Colors.white24,
                icon: const Icon(Icons.chevron_right, size: 32),
              ),
            ],
          ),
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

class _DriveThumbnail extends StatefulWidget {
  const _DriveThumbnail({
    required this.fileId,
    required this.isVideo,
    required this.googleDrive,
  });

  final String? fileId;
  final bool isVideo;
  final GoogleDriveService googleDrive;

  static final Map<String, String?> _urlCache = {};

  @override
  State<_DriveThumbnail> createState() => _DriveThumbnailState();
}

class _DriveThumbnailState extends State<_DriveThumbnail> {
  String? _thumbUrl;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final id = widget.fileId;
    if (id == null || id.isEmpty) return;
    if (_DriveThumbnail._urlCache.containsKey(id)) {
      if (mounted) setState(() => _thumbUrl = _DriveThumbnail._urlCache[id]);
      return;
    }
    try {
      final url = await widget.googleDrive.getThumbnailUrl(id);
      _DriveThumbnail._urlCache[id] = url;
      if (mounted) setState(() => _thumbUrl = url);
    } catch (_) {
      _DriveThumbnail._urlCache[id] = null;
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
            child: _thumbUrl != null
                ? Image.network(
                    _thumbUrl!,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => _placeholder(),
                  )
                : _placeholder(),
          ),
          if (widget.isVideo)
            const Center(
              child: Icon(
                Icons.play_circle_fill,
                color: Colors.white70,
                size: 22,
              ),
            ),
        ],
      ),
    );
  }

  Widget _placeholder() {
    return Container(
      color: Colors.green.withValues(alpha: 0.15),
      child: Icon(
        widget.isVideo ? Icons.videocam : Icons.cloud_done,
        color: Colors.green.shade700,
      ),
    );
  }
}

class _DriveMediaViewerPage extends StatefulWidget {
  const _DriveMediaViewerPage({
    required this.media,
    required this.googleDrive,
  });

  final MediaFingerprint media;
  final GoogleDriveService googleDrive;

  @override
  State<_DriveMediaViewerPage> createState() => _DriveMediaViewerPageState();
}

class _DriveMediaViewerPageState extends State<_DriveMediaViewerPage> {
  Uint8List? _imageBytes;
  VideoPlayerController? _videoController;
  bool _loading = true;
  String? _error;

  bool get _isVideo => widget.media.mediaType == MediaType.video;

  @override
  void initState() {
    super.initState();
    _loadMedia();
  }

  @override
  void dispose() {
    _videoController?.dispose();
    super.dispose();
  }

  Future<void> _loadMedia() async {
    final fileId = widget.media.cloudItemId;
    if (fileId == null || fileId.isEmpty) {
      setState(() {
        _error = 'ID de Google Drive no disponible.';
        _loading = false;
      });
      return;
    }

    try {
      if (_isVideo) {
        final token = await widget.googleDrive.getValidAccessToken();
        if (token == null) {
          throw StateError('Conecta Google Drive primero para reproducir videos.');
        }
        final controller = VideoPlayerController.networkUrl(
          Uri.parse(widget.googleDrive.buildMediaStreamUrl(fileId)),
          httpHeaders: {'Authorization': 'Bearer $token'},
        );
        await controller.initialize();
        await controller.play();
        if (mounted) {
          setState(() {
            _videoController = controller;
            _loading = false;
          });
        }
      } else {
        final bytes = await widget.googleDrive.downloadFileBytes(fileId);
        if (mounted) {
          setState(() {
            _imageBytes = Uint8List.fromList(bytes);
            _loading = false;
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _openInDrive() async {
    final fileId = widget.media.cloudItemId;
    if (fileId == null) return;
    final uri = Uri.parse(widget.googleDrive.buildDriveWebViewUrl(fileId));
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          widget.media.cloudPath ?? widget.media.fileName,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            tooltip: 'Abrir en Google Drive',
            onPressed: _openInDrive,
            icon: const Icon(Icons.open_in_new),
          ),
        ],
      ),
      body: Center(
        child: _loading
            ? const CircularProgressIndicator(color: Colors.white)
            : _error != null
                ? Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _error!,
                          style: const TextStyle(color: Colors.white70),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 16),
                        FilledButton.icon(
                          onPressed: _openInDrive,
                          icon: const Icon(Icons.open_in_new),
                          label: const Text('Abrir en Google Drive'),
                        ),
                      ],
                    ),
                  )
                : _isVideo && _videoController != null
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          AspectRatio(
                            aspectRatio: _videoController!.value.aspectRatio,
                            child: VideoPlayer(_videoController!),
                          ),
                          VideoProgressIndicator(
                            _videoController!,
                            allowScrubbing: true,
                          ),
                          const SizedBox(height: 8),
                          IconButton(
                            iconSize: 44,
                            color: Colors.white,
                            onPressed: () {
                              setState(() {
                                if (_videoController!.value.isPlaying) {
                                  _videoController!.pause();
                                } else {
                                  _videoController!.play();
                                }
                              });
                            },
                            icon: Icon(
                              _videoController!.value.isPlaying
                                  ? Icons.pause_circle_filled
                                  : Icons.play_circle_filled,
                            ),
                          ),
                        ],
                      )
                    : _imageBytes != null
                        ? InteractiveViewer(
                            minScale: 1.0,
                            maxScale: 5.0,
                            child: Image.memory(
                              _imageBytes!,
                              fit: BoxFit.contain,
                            ),
                          )
                        : const SizedBox.shrink(),
      ),
    );
  }
}
