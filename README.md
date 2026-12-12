# LinkDrop

Share any link. Download any video or file fast.

**[Website](https://linkdrop.itsash.in)** · **[Download APK](https://github.com/its-ash/linkdrop/releases/latest/download/linkdrop.apk)** · Get it in **[Ash Store](https://store.itsash.in)**

## Features

- **Multi-platform media extraction**: download videos, audio, photos, and carousels from **YouTube & Shorts** (up to 4K + audio-only M4A), **Instagram** (reels, posts, carousels, `/share/` links), **Facebook & Watch**, **TikTok**, **X (Twitter)**, **Reddit** (with merged audio & galleries), **Pinterest**, **Vimeo**, **Threads**, **Dailymotion**, and **Streamable**.
- **Universal web & file downloads**: extracts HTML5, OpenGraph, JSON-LD, HLS (`.m3u8`), and dynamically loaded web videos via a built-in media sniffer, plus direct files (MP4, PDF, ZIP, APK, Google Drive, Dropbox).
- **Quality & format picker**: preview title, thumbnail, duration, and file size before downloading; choose resolution (4K/1080p/720p/480p), audio-only, or individual carousel slides.
- **Multi-threaded & resumable**: fetches over up to 16 parallel HTTP connections with buffered writes, live speed/ETA, true pause/resume across restarts, multi-threaded HLS streaming, and lossless Android `MediaMuxer` HD video+audio merging.
- **Gallery & background ready**: publishes completed files to `Downloads/LinkDrop` via Android MediaStore so videos and photos show up in Gallery right away, backed by a silent foreground service for active transfers.
- **Modern library**: search, filter by category (Active, Videos, Audio, Images, Files, Failed), smart clipboard link detection, in-app paste bar, and one-tap share/open. No account, everything stays on your phone.

## Install

- **Ash Store**: install [Ash Store](https://store.itsash.in) once, then install and update LinkDrop from it.
- **APK**: download the [latest APK](https://github.com/its-ash/linkdrop/releases/latest/download/linkdrop.apk) on your phone and open it. Allow your browser to install unknown apps if Android asks.

## Develop

Needs Flutter ≥ 3.44 and the shared theme package.

```bash
make run      # flutter run
make build    # release APK
make deploy   # bump version, build, tag, push, GitHub release (see store.mk)
```

Test extraction and multi-threaded downloads from the desktop:

```bash
dart run tool/extract_check.dart --download /tmp/dl 'https://www.youtube.com/watch?v=dQw4w9WgXcQ'
dart run tool/ig_check.dart --download /tmp/ig 'https://www.instagram.com/reel/<code>/'
flutter test
```

## Release

`make deploy` follows the Ash Store kit (`store.mk`, `store.json`): it bumps the
version in `pubspec.yaml`, builds, commits, tags `vX.Y.Z`, pushes, and publishes
a GitHub release with `linkdrop.apk`. Ash Store and the website pick up the new
version from that release.

## Project layout

```
lib/
├── main.dart
├── models/          # DownloadItem + status enum
├── screens/         # LibraryScreen, SettingsScreen
├── services/
│   ├── extractors/  # YouTube, Facebook, TikTok, X, Reddit, Pinterest, Vimeo, Threads, Dailymotion, Streamable, GenericWeb, HLS parser, Registry
│   ├── android_bridge.dart
│   ├── app_settings.dart
│   ├── database_service.dart
│   ├── download_manager.dart
│   ├── hls_downloader.dart
│   ├── instagram_extractor.dart
│   ├── link_resolver.dart
│   ├── parallel_downloader.dart
│   └── share_intent_service.dart
├── utils/           # file kinds, formatters, URL & share parsing
└── widgets/         # DownloadTile, LinkInspectSheet, DownloadDetailSheet
android/app/src/main/kotlin/com/itsash/linkdrop/
├── MainActivity.kt
├── MediaMuxerBridge.kt
├── MediaSniffer.kt
├── StorageBridge.kt
└── DownloadForegroundService.kt
tool/
├── extract_check.dart
└── ig_check.dart
index.html           # landing page (GitHub Pages, linkdrop.itsash.in)
```

Stack: Flutter (Android), [`theme`](https://github.com/its-ash/theme),
`dio`, `youtube_explode_dart`, `receive_sharing_intent`, `sqflite`,
`shared_preferences`, `open_filex`, `permission_handler`, native Android
`MediaMuxer`, `MediaStore`, `WebView` sniffer, and foreground service.

## License

No license file is included yet.

Built by [itsash.in](https://itsash.in).
