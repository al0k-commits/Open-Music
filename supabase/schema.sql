-- OpenMusic Cross-Device Cloud Sync Schema (Supabase Postgres + Realtime + Strict RLS)
-- Safe to re-run in the Supabase SQL Editor.

create extension if not exists pgcrypto;

-- 1. Playlists
create table if not exists public.playlists (
    id text not null,
    user_id uuid not null references auth.users(id) on delete cascade default auth.uid(),
    name text not null,
    cover_url text,
    spotify_id text,
    keep_downloaded boolean not null default false,
    position integer not null default 0,
    updated_at bigint not null default (extract(epoch from now()) * 1000)::bigint,
    deleted boolean not null default false,
    primary key (user_id, id)
);

-- 2. Playlist Tracks
create table if not exists public.playlist_tracks (
    playlist_id text not null,
    user_id uuid not null references auth.users(id) on delete cascade default auth.uid(),
    video_id text not null,
    title text not null,
    artist text not null,
    thumbnail_url text,
    duration_text text,
    album_name text,
    position integer not null default 0,
    added_at bigint not null default 0,
    updated_at bigint not null default (extract(epoch from now()) * 1000)::bigint,
    primary key (user_id, playlist_id, video_id),
    foreign key (user_id, playlist_id) references public.playlists(user_id, id) on delete cascade
);

-- 3. Liked Songs
create table if not exists public.liked_songs (
    user_id uuid not null references auth.users(id) on delete cascade default auth.uid(),
    video_id text not null,
    title text not null,
    artist text not null,
    thumbnail_url text,
    duration_text text,
    album_name text,
    liked_at bigint not null default (extract(epoch from now()) * 1000)::bigint,
    updated_at bigint not null default (extract(epoch from now()) * 1000)::bigint,
    deleted boolean not null default false,
    primary key (user_id, video_id)
);

-- 4. User Profiles
create table if not exists public.user_profiles (
    user_id uuid primary key references auth.users(id) on delete cascade default auth.uid(),
    display_name text,
    avatar_url text,
    updated_at timestamptz not null default now()
);

-- 5. User Settings
create table if not exists public.user_settings (
    user_id uuid primary key references auth.users(id) on delete cascade default auth.uid(),
    settings_json jsonb not null default '{}'::jsonb,
    updated_at timestamptz not null default now()
);

-- 6. Play History
create table if not exists public.play_history (
    id uuid primary key default gen_random_uuid(),
    user_id uuid not null references auth.users(id) on delete cascade default auth.uid(),
    track_id text not null,
    title text not null,
    artist text not null,
    album text,
    thumbnail_url text,
    duration_ms bigint,
    played_at timestamptz not null default now()
);

-- Indexes for fast delta sync & deduplicated history
create index if not exists idx_playlists_user_updated on public.playlists(user_id, updated_at);
create index if not exists idx_playlist_tracks_user_playlist on public.playlist_tracks(user_id, playlist_id, position);
create index if not exists idx_liked_songs_user_updated on public.liked_songs(user_id, updated_at);
create index if not exists idx_play_history_user_played on public.play_history(user_id, played_at desc);
create unique index if not exists idx_play_history_user_track_played on public.play_history(user_id, track_id, played_at);

-- Strict Row-Level Security & Privileges
revoke all on public.playlists, public.playlist_tracks, public.liked_songs,
    public.user_profiles, public.user_settings, public.play_history from anon, public;
grant select, insert, update, delete on public.playlists, public.playlist_tracks, public.liked_songs,
    public.user_profiles, public.user_settings, public.play_history to authenticated;

alter table public.playlists enable row level security;
alter table public.playlist_tracks enable row level security;
alter table public.liked_songs enable row level security;
alter table public.user_profiles enable row level security;
alter table public.user_settings enable row level security;
alter table public.play_history enable row level security;

-- Drop legacy combined policies if present
drop policy if exists "playlists_owner_all" on public.playlists;
drop policy if exists "playlist_tracks_owner_all" on public.playlist_tracks;
drop policy if exists "liked_songs_owner_all" on public.liked_songs;

do $$
declare
    tbl text;
begin
    foreach tbl in array array[
        'playlists',
        'playlist_tracks',
        'liked_songs',
        'user_profiles',
        'user_settings',
        'play_history'
    ] loop
        execute format('drop policy if exists "%1$s_select_own" on public.%1$I', tbl);
        execute format('drop policy if exists "%1$s_insert_own" on public.%1$I', tbl);
        execute format('drop policy if exists "%1$s_update_own" on public.%1$I', tbl);
        execute format('drop policy if exists "%1$s_delete_own" on public.%1$I', tbl);

        execute format('create policy "%1$s_select_own" on public.%1$I for select to authenticated using (auth.uid() = user_id)', tbl);
        execute format('create policy "%1$s_insert_own" on public.%1$I for insert to authenticated with check (auth.uid() = user_id)', tbl);
        execute format('create policy "%1$s_update_own" on public.%1$I for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id)', tbl);
        execute format('create policy "%1$s_delete_own" on public.%1$I for delete to authenticated using (auth.uid() = user_id)', tbl);
    end loop;
end $$;

-- Enable Supabase Realtime idempotently on all 6 tables
do $$
declare
    tbl text;
begin
    foreach tbl in array array[
        'playlists',
        'playlist_tracks',
        'liked_songs',
        'user_profiles',
        'user_settings',
        'play_history'
    ] loop
        begin
            execute format('alter publication supabase_realtime add table public.%I', tbl);
        exception when duplicate_object then
            null;
        end;
    end loop;
end $$;
