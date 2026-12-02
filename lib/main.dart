import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'core/dedup_engine.dart';
import 'models/media_fingerprint.dart';

const _supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const _supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');
const _onedriveClientId = String.fromEnvironment('ONEDRIVE_CLIENT_ID');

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
        colorSchemeSeed: const Color(0xFF0A66C2),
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
  late List<DedupEvaluation> _evaluations;
  final Set<String> _selectedForDeletion = {};

  bool get _isSimulationMode =>
      _supabaseUrl.isEmpty ||
      _supabaseAnonKey.isEmpty ||
      _onedriveClientId.isEmpty;

  @override
  void initState() {
    super.initState();
    _evaluations = _runSimulatedScan();
  }

  List<DedupEvaluation> _runSimulatedScan() {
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
        onedriveItemId: 'od-001',
        onedrivePath: '/Pictures/2025/IMG_2025_001.HEIC',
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
        onedriveItemId: 'od-002',
        onedrivePath: '/Pictures/WhatsApp/WA_2025_playa.jpg',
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
        onedriveItemId: 'od-003',
        onedrivePath: '/Videos/2025/VID_2025_cumple.mov',
      ),
    ];

    final localSamples = [
      // 🟢 Exacto (SHA-256)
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
      // 🟡 Original local superior vs copia WhatsApp en OneDrive
      MediaFingerprint(
        localAssetId: 'ph-asset-2',
        fileName: 'IMG_2025_playa_original.HEIC',
        mediaType: MediaType.image,
        sizeBytes: 5100000,
        width: 4032,
        height: 3024,
        sha256: 'ddd444',
        phashPrimary: 0x1111111111111113, // Hamming = 1
        hasExif: true,
        cameraModel: 'iPhone 15 Pro',
        capturedAt: DateTime(2025, 8, 12, 17, 00),
      ),
      // 🔵 Nuevo único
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
      // 🟠 Similitud alta (Hamming 8) -> Revisar
      MediaFingerprint(
        localAssetId: 'ph-asset-4',
        fileName: 'IMG_2025_001_recorte.jpg',
        mediaType: MediaType.image,
        sizeBytes: 1200000,
        width: 2400,
        height: 1800,
        sha256: 'fff666',
        phashPrimary: 0x0F0F0F0F0F0F00F0, // Hamming = 8
        hasExif: false,
      ),
      // 🟢 Video re-comprimido (misma duración ±0.5s y 3 keyframes cercanos)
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

  void _deleteSelectedSimulated() {
    final count = _selectedForDeletion.length;
    setState(() {
      _evaluations.removeWhere(
        (e) => _selectedForDeletion.contains(e.localMedia.localAssetId),
      );
      _selectedForDeletion.clear();
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '$count archivo(s) enviados a "Eliminados recientemente" (simulación).',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final safeCount = _evaluations
        .where((e) => e.status == DedupStatus.backedUpSafeToDelete)
        .length;
    final replaceCount = _evaluations
        .where((e) => e.status == DedupStatus.superiorReplacementAvailable)
        .length;
    final newCount =
        _evaluations.where((e) => e.status == DedupStatus.newUnique).length;
    final reviewCount = _evaluations
        .where((e) => e.status == DedupStatus.reviewRequired)
        .length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Nomoredupes · Prototipo'),
        actions: [
          IconButton(
            tooltip: 'Re-escanear',
            onPressed: () {
              setState(() {
                _selectedForDeletion.clear();
                _evaluations = _runSimulatedScan();
              });
            },
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_isSimulationMode)
            Container(
              width: double.infinity,
              color: Colors.amber.shade100,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: const Text(
                'Modo Simulación activo (sin credenciales --dart-define de Supabase/OneDrive).',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
            ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _StatusChip(
                  label: '🟢 Seguros ($safeCount)',
                  color: Colors.green.shade100,
                ),
                _StatusChip(
                  label: '🟡 Mejor ($replaceCount)',
                  color: Colors.amber.shade100,
                ),
                _StatusChip(
                  label: '🔵 Nuevos ($newCount)',
                  color: Colors.blue.shade100,
                ),
                _StatusChip(
                  label: '🟠 Revisar ($reviewCount)',
                  color: Colors.orange.shade100,
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView.separated(
              itemCount: _evaluations.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final eval = _evaluations[index];
                final canDelete =
                    eval.status == DedupStatus.backedUpSafeToDelete;
                final isSelected = _selectedForDeletion
                    .contains(eval.localMedia.localAssetId);

                return ListTile(
                  leading: CircleAvatar(
                    backgroundColor: _statusColor(eval.status).withValues(alpha: 0.2),
                    child: Icon(
                      eval.localMedia.mediaType == MediaType.video
                          ? Icons.videocam
                          : Icons.photo,
                      color: _statusColor(eval.status),
                    ),
                  ),
                  title: Text(eval.localMedia.fileName),
                  subtitle: Text(
                    '${eval.reason}\nCalidad local: ${eval.localMedia.qualityScore} pts',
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
                      : null,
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
                  onPressed: _deleteSelectedSimulated,
                  icon: const Icon(Icons.delete_outline),
                  label: Text(
                    'Liberar ${_selectedForDeletion.length} archivo(s) respaldados',
                  ),
                ),
              ),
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

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Chip(
      label: Text(label),
      backgroundColor: color,
      side: BorderSide.none,
    );
  }
}
