-- NepTune Cross-Device Cloud Sync Schema (Supabase Postgres + Realtime + RLS)
-- Run this in the Supabase SQL Editor for your project.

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

-- Indexes for fast delta sync
create index if not exists idx_playlists_user_updated on public.playlists(user_id, updated_at);
create index if not exists idx_playlist_tracks_user_playlist on public.playlist_tracks(user_id, playlist_id, position);
create index if not exists idx_liked_songs_user_updated on public.liked_songs(user_id, updated_at);

-- Strict Row-Level Security
alter table public.playlists enable row level security;
alter table public.playlist_tracks enable row level security;
alter table public.liked_songs enable row level security;

drop policy if exists "playlists_owner_all" on public.playlists;
create policy "playlists_owner_all" on public.playlists
    for all
    using (auth.uid() = user_id)
    with check (auth.uid() = user_id);

drop policy if exists "playlist_tracks_owner_all" on public.playlist_tracks;
create policy "playlist_tracks_owner_all" on public.playlist_tracks
    for all
    using (auth.uid() = user_id)
    with check (auth.uid() = user_id);

drop policy if exists "liked_songs_owner_all" on public.liked_songs;
create policy "liked_songs_owner_all" on public.liked_songs
    for all
    using (auth.uid() = user_id)
    with check (auth.uid() = user_id);

-- Enable Supabase Realtime on all 3 tables
alter publication supabase_realtime add table public.playlists;
alter publication supabase_realtime add table public.playlist_tracks;
alter publication supabase_realtime add table public.liked_songs;
