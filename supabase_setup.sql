-- ============================================================
-- DarkCode Studio — Supabase production schema (выполнить в SQL Editor)
-- Создаёт таблицы избранного, плейлистов и аналитики + RLS-политики.
-- Существующие таблицы channels, videos, video_reactions, subscriptions,
-- comments не изменяются и не затрагиваются.
-- ============================================================

-- Вспомогательная функция: возвращает id канала текущего вошедшего Google-пользователя.
-- Работает даже если channels.id <> auth.uid() (канал привязан по google_sub / email).
create or replace function public.my_channel_id()
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select c.id
  from public.channels c
  where (nullif(auth.jwt()->'user_metadata'->>'sub','') is not null
         and c.google_sub = auth.jwt()->'user_metadata'->>'sub')
     or (nullif(auth.jwt()->>'email','') is not null
         and lower(coalesce(c.email,'')) = lower(auth.jwt()->>'email'))
  order by c.created_at desc
  limit 1;
$$;
revoke all on function public.my_channel_id() from public;
grant execute on function public.my_channel_id() to anon, authenticated;

-- ---------- 1. Избранное ----------
create table if not exists public.favorites (
  channel_id uuid not null references public.channels(id) on delete cascade,
  video_id   uuid not null references public.videos(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (channel_id, video_id)
);
create index if not exists favorites_video_idx on public.favorites(video_id);

alter table public.favorites enable row level security;
drop policy if exists "favorites_select_own" on public.favorites;
drop policy if exists "favorites_insert_own" on public.favorites;
drop policy if exists "favorites_delete_own" on public.favorites;
create policy "favorites_select_own" on public.favorites for select
  using (channel_id = public.my_channel_id());
create policy "favorites_insert_own" on public.favorites for insert
  with check (channel_id = public.my_channel_id());
create policy "favorites_delete_own" on public.favorites for delete
  using (channel_id = public.my_channel_id());

-- ---------- 2. Плейлисты и порядок видео в них ----------
create table if not exists public.playlists (
  id         uuid primary key default gen_random_uuid(),
  channel_id uuid not null references public.channels(id) on delete cascade,
  name       text not null check (char_length(btrim(name)) between 1 and 40),
  created_at timestamptz not null default now()
);
create index if not exists playlists_channel_idx on public.playlists(channel_id, created_at);

create table if not exists public.playlist_items (
  id          uuid primary key default gen_random_uuid(),
  playlist_id uuid not null references public.playlists(id) on delete cascade,
  video_id    uuid not null references public.videos(id) on delete cascade,
  position    integer not null default 0,
  added_at    timestamptz not null default now(),
  unique (playlist_id, video_id)
);
create index if not exists playlist_items_order_idx on public.playlist_items(playlist_id, position, added_at);

alter table public.playlists enable row level security;
alter table public.playlist_items enable row level security;

drop policy if exists "playlists_select_all" on public.playlists;
drop policy if exists "playlists_insert_own" on public.playlists;
drop policy if exists "playlists_update_own" on public.playlists;
drop policy if exists "playlists_delete_own" on public.playlists;
create policy "playlists_select_all" on public.playlists for select using (true);
create policy "playlists_insert_own" on public.playlists for insert
  with check (channel_id = public.my_channel_id());
create policy "playlists_update_own" on public.playlists for update
  using (channel_id = public.my_channel_id()) with check (channel_id = public.my_channel_id());
create policy "playlists_delete_own" on public.playlists for delete
  using (channel_id = public.my_channel_id());

drop policy if exists "playlist_items_select_all" on public.playlist_items;
drop policy if exists "playlist_items_insert_own" on public.playlist_items;
drop policy if exists "playlist_items_update_own" on public.playlist_items;
drop policy if exists "playlist_items_delete_own" on public.playlist_items;
create policy "playlist_items_select_all" on public.playlist_items for select using (true);
create policy "playlist_items_insert_own" on public.playlist_items for insert
  with check (exists (select 1 from public.playlists p
                      where p.id = playlist_id and p.channel_id = public.my_channel_id()));
create policy "playlist_items_update_own" on public.playlist_items for update
  using (exists (select 1 from public.playlists p
                 where p.id = playlist_id and p.channel_id = public.my_channel_id()));
create policy "playlist_items_delete_own" on public.playlist_items for delete
  using (exists (select 1 from public.playlists p
                 where p.id = playlist_id and p.channel_id = public.my_channel_id()));

-- ---------- 3. Аналитика посещений и просмотров ----------
create table if not exists public.analytics_events (
  id         bigint generated always as identity primary key,
  event_type text not null check (event_type in ('visit','view')),
  visitor_id text not null,
  video_id   uuid null references public.videos(id) on delete set null,
  channel_id uuid null references public.channels(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists analytics_created_idx on public.analytics_events(created_at desc);
create index if not exists analytics_type_day_idx on public.analytics_events(event_type, created_at desc);
create index if not exists analytics_visitor_day_idx on public.analytics_events(visitor_id, created_at desc);

alter table public.analytics_events enable row level security;
drop policy if exists "analytics_select_all" on public.analytics_events;
drop policy if exists "analytics_insert_all" on public.analytics_events;
create policy "analytics_select_all" on public.analytics_events for select using (true);
create policy "analytics_insert_all" on public.analytics_events for insert with check (true);

-- ---------- 4. Безопасные функции счётчиков (если ещё не созданы) ----------
create or replace function public.increment_views(v_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.videos set views = coalesce(views,0) + 1 where id = v_id;
end;
$$;
grant execute on function public.increment_views(uuid) to anon, authenticated;

-- ---------- 5. Публичные бакеты Storage (выполнить отдельно в Storage → New bucket) ----------
-- Создайте в Dashboard → Storage два бакета:
--   • videos : Public bucket = ON, file size limit = 100 MB,
--              allowed MIME: video/mp4, video/webm, video/ogg
--   • images : Public bucket = ON, file size limit = 5 MB,
--              allowed MIME: image/jpeg, image/png, image/webp
-- Политики Storage для публичного чтения:
--   bucket_id = 'videos' OR bucket_id = 'images' → SELECT для role anon, authenticated
-- Запись (INSERT/UPDATE/DELETE) — только для role authenticated,
--   при этом (storage.foldername(name))[1] = public.my_channel_id()::text
--
-- Готовый SQL для политик Storage (вставьте после создания бакетов):
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('videos','videos',true,104857600,array['video/mp4','video/webm','video/ogg']),
       ('images','images',true,5242880,array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = excluded.public;

drop policy if exists "public_read_media" on storage.objects;
create policy "public_read_media" on storage.objects for select
  using (bucket_id in ('videos','images'));

drop policy if exists "owner_upload_media" on storage.objects;
create policy "owner_upload_media" on storage.objects for insert
  to authenticated
  with check (bucket_id in ('videos','images')
              and (storage.foldername(name))[1] = public.my_channel_id()::text);

drop policy if exists "owner_delete_media" on storage.objects;
create policy "owner_delete_media" on storage.objects for delete
  to authenticated
  using (bucket_id in ('videos','images')
         and (storage.foldername(name))[1] = public.my_channel_id()::text);
