# Nomoredupes

Gestor y deduplicador multimedia para **iOS (Flutter)** con respaldo en **OneDrive Personal (Microsoft Graph API)** e índice de huellas en **Supabase (PostgreSQL)**, compilado con **Codemagic**.

## Arquitectura del prototipo (Etapa 1)

- **Motor de deduplicación de 3 capas** (`lib/core/dedup_engine.dart`):
  1. **SHA-256 por chunks** (2 MB) para copias exactas sin cargar videos en RAM.
  2. **dHash perceptual de 64 bits** + distancia de Hamming (`0..6` duplicado, `7..10` revisar).
  3. **Huella de video** (3 keyframes `15%`, `50%`, `85%` + duración `±0.5s`).
  4. **Índice de Calidad (0–100 pts)** para priorizar la versión original con EXIF y mayor resolución.
- **Base de datos Supabase** (`supabase/schema.sql`): tablas `cloud_media_index` y `onedrive_sync_state`, función `hamming_distance_64` y RPC `find_similar_media`.
- **Servicios**:
  - `lib/services/onedrive_service.dart` (OAuth 2.0 + PKCE, subida simple `< 4 MB`, Upload Session por fragmentos de `5 MiB` = `16 × 320 KiB`, y `/delta`).
  - `lib/services/supabase_index_service.dart`
  - `lib/services/photo_library_service.dart` (PhotoKit vía `photo_manager`).
- **CI/CD**: `codemagic.yaml` listo para correr `flutter test` y compilar el prototipo iOS.

## Uso rápido

```bash
flutter pub get
flutter test
```
