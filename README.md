# Nomoredupes

Gestor y deduplicador multimedia para **iOS (Flutter)** con respaldo en **Google Drive (Drive API v3)** e índice de huellas en **Supabase (PostgreSQL)**.

## Arquitectura

- **Motor de deduplicación de 3 capas** (`lib/core/dedup_engine.dart`):
  1. **SHA-256 por chunks** (2 MB) para copias exactas sin cargar videos en RAM.
  2. **dHash perceptual de 64 bits** + distancia de Hamming (`0..6` duplicado, `7..10` revisar).
  3. **Huella de video** (3 keyframes `15%`, `50%`, `85%` + duración `±0.5s`).
  4. **Índice de Calidad (0–100 pts)** para priorizar la versión original con EXIF y mayor resolución.
- **Caché local SQLite** (`lib/services/local_cache_service.dart`): evita recalcular huellas por `PHAsset.localIdentifier`.
- **Google Drive API v3** (`lib/services/google_drive_service.dart`): OAuth 2.0 + PKCE, carpetas `Nomoredupes/YYYY/MM`, subida reanudable por fragmentos de `5 MiB` (`20 × 256 KiB`) y sincronización incremental `/changes`.
- **Supabase** (`supabase/schema.sql`): tablas `cloud_media_index` y `cloud_sync_state`, función `hamming_distance_64` y RPC `find_similar_media`.

## Uso rápido

```bash
flutter pub get
flutter test
```
