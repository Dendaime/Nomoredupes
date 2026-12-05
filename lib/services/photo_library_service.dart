import 'package:photo_manager/photo_manager.dart';

/// Acceso a la fototeca iOS (PhotoKit vía photo_manager) y borrado nativo por lotes.
class PhotoLibraryService {
  Future<bool> requestPermission() async {
    final state = await PhotoManager.requestPermissionExtend();
    return state.isAuth || state.hasAccess;
  }

  /// Obtiene la totalidad de fotos y videos del dispositivo paginando en lotes.
  Future<List<AssetEntity>> fetchAllAssets({int batchSize = 200}) async {
    final paths = await PhotoManager.getAssetPathList(
      type: RequestType.common,
      onlyAll: true,
    );
    if (paths.isEmpty) return const [];

    final album = paths.first;
    final total = await album.assetCountAsync;
    final all = <AssetEntity>[];
    var page = 0;

    while (all.length < total) {
      final chunk = await album.getAssetListPaged(page: page, size: batchSize);
      if (chunk.isEmpty) break;
      all.addAll(chunk);
      page++;
    }
    return all;
  }

  Future<List<AssetEntity>> fetchRecentAssets({
    int page = 0,
    int pageSize = 100,
  }) async {
    final paths = await PhotoManager.getAssetPathList(
      type: RequestType.common,
      onlyAll: true,
    );
    if (paths.isEmpty) return const [];
    return paths.first.getAssetListPaged(page: page, size: pageSize);
  }

  /// Invoca PHAssetChangeRequest.deleteAssets() para mover los archivos
  /// seleccionados a "Eliminados recientemente" con una única confirmación nativa.
  Future<List<String>> deleteBatchByIds(List<String> assetIds) async {
    if (assetIds.isEmpty) return const [];
    return PhotoManager.editor.deleteWithIds(assetIds);
  }
}
