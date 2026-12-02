-- Nomoredupes · Esquema SQL para Supabase (PostgreSQL)
-- Incluye índice multimedia, estado delta de OneDrive, distancia de Hamming 64-bit y RPC de búsqueda multi-capa.

create table if not exists public.cloud_media_index (
  id uuid primary key default gen_random_uuid(),
  onedrive_item_id text unique not null,
  onedrive_path text not null,
  file_name text not null,
  media_type text not null check (media_type in ('image', 'video')),
  mime_type text,
  size_bytes bigint not null,
  width int,
  height int,
  duration_sec numeric(10,2),
  sha256 text not null,
  phash_primary bigint,        -- pHash/dHash 64-bit (imagen o frame 50% video)
  phash_frame_15 bigint,       -- pHash frame 15% (solo video)
  phash_frame_85 bigint,       -- pHash frame 85% (solo video)
  has_exif boolean default false,
  camera_model text,
  captured_at timestamptz,
  quality_score int not null default 0,
  uploaded_from_device text,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

create index if not exists idx_cloud_media_sha256 on public.cloud_media_index (sha256);
create index if not exists idx_cloud_media_phash on public.cloud_media_index (phash_primary);
create index if not exists idx_cloud_media_captured on public.cloud_media_index (captured_at desc);
create index if not exists idx_cloud_media_type_duration on public.cloud_media_index (media_type, duration_sec);

create table if not exists public.onedrive_sync_state (
  id text primary key default 'default',
  delta_link text,
  last_synced_at timestamptz
);

-- Trigger para mantener updated_at al día
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists trg_cloud_media_updated_at on public.cloud_media_index;
create trigger trg_cloud_media_updated_at
before update on public.cloud_media_index
for each row execute function public.set_updated_at();

-- Distancia de Hamming entre dos huellas de 64 bits (bigint)
create or replace function public.hamming_distance_64(a bigint, b bigint)
returns int
language sql
immutable
strict
as $$
  select length(replace((a # b)::bit(64)::text, '0', ''));
$$;

-- Búsqueda multi-capa:
-- 1) Exacta por SHA-256
-- 2) Perceptual en imágenes (phash_primary <= p_max_hamming)
-- 3) Perceptual en videos (duración ±0.5s y al menos 2 de 3 keyframes <= p_max_hamming)
create or replace function public.find_similar_media(
  p_sha256 text,
  p_media_type text,
  p_phash_primary bigint default null,
  p_phash_frame_15 bigint default null,
  p_phash_frame_85 bigint default null,
  p_duration_sec numeric default null,
  p_max_hamming int default 10
)
returns table (
  id uuid,
  onedrive_item_id text,
  onedrive_path text,
  file_name text,
  media_type text,
  size_bytes bigint,
  width int,
  height int,
  duration_sec numeric,
  sha256 text,
  phash_primary bigint,
  phash_frame_15 bigint,
  phash_frame_85 bigint,
  has_exif boolean,
  camera_model text,
  captured_at timestamptz,
  quality_score int,
  match_layer text,
  hamming_distance int
)
language sql
stable
as $$
  with candidates as (
    select
      c.*,
      case
        when c.sha256 = p_sha256 then 'exact_sha256'
        when p_media_type = 'image'
          and p_phash_primary is not null
          and c.phash_primary is not null
          and public.hamming_distance_64(c.phash_primary, p_phash_primary) <= p_max_hamming
          then 'perceptual_image'
        when p_media_type = 'video'
          and p_duration_sec is not null
          and c.duration_sec is not null
          and abs(c.duration_sec - p_duration_sec) <= 0.5
          and (
            (case when p_phash_primary is not null and c.phash_primary is not null and public.hamming_distance_64(c.phash_primary, p_phash_primary) <= p_max_hamming then 1 else 0 end) +
            (case when p_phash_frame_15 is not null and c.phash_frame_15 is not null and public.hamming_distance_64(c.phash_frame_15, p_phash_frame_15) <= p_max_hamming then 1 else 0 end) +
            (case when p_phash_frame_85 is not null and c.phash_frame_85 is not null and public.hamming_distance_64(c.phash_frame_85, p_phash_frame_85) <= p_max_hamming then 1 else 0 end)
          ) >= 2
          then 'perceptual_video'
        else null
      end as match_layer,
      case
        when c.sha256 = p_sha256 then 0
        when p_phash_primary is not null and c.phash_primary is not null
          then public.hamming_distance_64(c.phash_primary, p_phash_primary)
        else 64
      end as hamming_distance
    from public.cloud_media_index c
    where c.media_type = p_media_type
  )
  select
    id,
    onedrive_item_id,
    onedrive_path,
    file_name,
    media_type,
    size_bytes,
    width,
    height,
    duration_sec,
    sha256,
    phash_primary,
    phash_frame_15,
    phash_frame_85,
    has_exif,
    camera_model,
    captured_at,
    quality_score,
    match_layer,
    hamming_distance
  from candidates
  where match_layer is not null
  order by hamming_distance asc, quality_score desc;
$$;
