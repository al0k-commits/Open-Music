<div align="center">
  <img src="desktop/src/main/resources/logo/app.svg" width="96" height="96" alt="OpenMusic Logo" />
  <h1>OpenMusic</h1>
  <p>Cross-platform YouTube Music player with real-time Supabase cloud sync, permanent editable Spotify imports, and offline playlist downloads.</p>
  <p><strong>Windows</strong> • <strong>Android</strong> • <strong>iOS (SideStore)</strong></p>
</div>

---

## Features

- **Cross-Platform Playback:** Native apps for **Windows Desktop** (Compose Desktop + FFmpeg/miniaudio), **Android** (Jetpack Compose + Media3/ExoPlayer), and **iOS** (SwiftUI + AVPlayer, distributed as an unsigned `.ipa` for SideStore/AltStore).
- **Real-Time Supabase Cloud Sync:** Syncs custom playlists, track additions, removals, track ordering, and liked songs across Windows, Android, and iOS using Supabase Postgres, Auth, and Realtime with strict Row-Level Security (`auth.uid() = user_id`).
- **Permanent Editable Spotify Playlist Imports:** Import Spotify or CSV playlists (Exportify, TuneMyMusic, Soundiiz) directly on Android, Windows, or iOS. Imported playlists are saved permanently to your local + Supabase library so you can add, remove, rename, and reorder tracks from any device.
- **Auto-Download Synced Playlists ("Keep Downloaded"):** Toggle **Keep downloaded** per playlist on any platform—newly added or synced tracks from other devices automatically queue for offline playback.
- **Synced Lyrics & Audio Quality:** Word-by-word and line-synced lyrics (LRCLIB, KuGou, NetEase, YouTube captions, and more), bit-perfect/lossless add-on support, and local audio caching.
- **Privacy First:** Standalone builds have upstream telemetry and auto-update redirects disabled by default.

---

## Supabase Cloud Sync Setup

OpenMusic never hardcodes API keys. Credentials can be supplied via environment/CI secrets (`SUPABASE_URL`, `SUPABASE_ANON_KEY`), local config (`~/.openmusic/supabase.properties`), or directly in **Settings → Cloud Sync** inside the Android, Windows, or iOS apps.

1. Create a new project at [supabase.com](https://supabase.com).
2. Open the **SQL Editor** in your Supabase dashboard and run [`supabase/schema.sql`](supabase/schema.sql) to create the `playlists`, `playlist_tracks`, and `liked_songs` tables, enable strict RLS policies, and attach them to `supabase_realtime`.
3. Enable **Email/Password** authentication under **Authentication → Providers** in Supabase.
4. *(Optional for CI builds)* Add `SUPABASE_URL` and `SUPABASE_ANON_KEY` to your repository's **GitHub Actions Secrets**, or enter them in **Settings → Cloud Sync** on each device and sign in with your account.

---

## Building from Source

### Prerequisites
- **JDK 21** (JDK 17+ supported) and **Android SDK** (`compileSdk 37`, `build-tools 36.0.0`, `ndk 27.2.12479018`, `cmake 3.22.1`) for Android and Desktop builds.
- **Xcode + XcodeGen** on macOS (or Swift 5.9+ on Linux for `OpenTuneCore` unit tests) for iOS builds.

### Android (`com.alok.openmusic`)
```bash
./gradlew :app:assembleDebug       # Debug APKs
./gradlew :app:assembleRelease     # Release APKs
./gradlew :shared:jvmTest          # Shared Kotlin sync & model tests
```

### Windows / Desktop (`~/.openmusic`)
```bash
./gradlew :desktop:run             # Run desktop app locally
./gradlew :desktop:packageExe      # Build Windows installer
./gradlew :desktop:test            # Desktop unit tests
```

### iOS (`com.alok.openmusic` / SideStore `.ipa`)
```bash
cd ios/OpenTuneCore && swift test  # Run cross-platform Swift core tests
cd .. && xcodegen generate         # Generate OpenMusic.xcodeproj on macOS
```
GitHub Actions (`.github/workflows/ios.yml`) automatically produces `OpenMusic-iOS-v<version>-unsigned.ipa` ready to sideload with SideStore or AltStore.

---

## Identifiers & Storage

| Platform | Bundle / Package ID | Data Location | URL Scheme |
| :--- | :--- | :--- | :--- |
| **Android** | `com.alok.openmusic` | App-private storage | `openmusic://` |
| **Windows / Desktop** | `com.alok.openmusic.desktop` | `~/.openmusic/` | `openmusic://` |
| **iOS** | `com.alok.openmusic` | App Support (`OpenMusic/`) | `openmusic://` |

---

## Credits & License

OpenMusic is free and open-source software licensed under the **GNU General Public License v3.0 (GPL-3.0)**. See [`LICENSE`](LICENSE) and [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) for full details.

OpenMusic is derived from [**NepTune (`justshivv/Opentune`)**](https://github.com/justshivv/Opentune), originally licensed under GNU GPL-3.0. All original upstream copyright and license notices are preserved.
