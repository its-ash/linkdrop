# LinkDrop

Flutter Android app: multi-platform, multi-threaded link and media download manager. Receives URLs via Android Share Sheet, clipboard detection, or manual paste, inspects selectable formats/qualities, downloads over parallel connections (with pause/resume, HLS streaming, and lossless native audio+video muxing), and publishes completed files into `Downloads/LinkDrop` via Android MediaStore.

## Stack
- Flutter (Dart), Android only (`compileSdk = 37`).
- UI/theming: `theme` package at `/Users/ashvinijangid/Desktop/android/theme` (`UiApp`, `UiScaffold.slivers`, `Ui*` widgets, `context.colors`, `context.text`). See `theme/COMPONENTS.md`.
- `dio` (tuned shared pool), `youtube_explode_dart` (multi-client YouTube extraction), `receive_sharing_intent`, `sqflite` (schema v2 with serialized write queue), `shared_preferences`, `open_filex`, `permission_handler`.
- Native Kotlin bridges (`android/app/src/main/kotlin/com/itsash/linkdrop/`):
  - `MediaMuxerBridge.kt` — zero-bloat lossless MP4/WebM video+audio remuxing (`android.media.MediaMuxer`).
  - `MediaSniffer.kt` — serialized, leak-free offscreen `WebView` intercepting sub-resource `.m3u8`/`.mp4`/`.webm`/audio URLs with live cookies & `Referer` headers.
  - `StorageBridge.kt` — Android 10+ `MediaStore.Downloads` publishing (`Downloads/LinkDrop`), native `ACTION_VIEW` open, `ACTION_SEND` share, storage stats, Wi-Fi check.
  - `DownloadForegroundService.kt` — silent ongoing progress notification for active downloads.

## Structure
- `lib/models/download_item.dart` — `DownloadItem` + `DownloadStatus` (`queued`, `resolving`, `downloading`, `merging`, `paused`, `completed`, `failed`, `canceled`).
- `lib/services/extractors/` — `MediaExtractorRegistry`, `YouTubeExtractor`, `FacebookExtractor`, `TikTokExtractor`, `TwitterExtractor`, `RedditExtractor`, `PinterestExtractor`, `VimeoExtractor`, `ThreadsExtractor`, `DailymotionExtractor`, `StreamableExtractor`, `GenericWebExtractor`, `hls_parser.dart`.
- `lib/services/` — `DownloadManager` (concurrency queue, per-item `ValueNotifier` telemetry, MediaStore publish, foreground service), `ParallelDownloader` (buffered writes, `.meta.json` crash-safe pause/resume, YouTube `&range=` full-speed support), `HlsDownloader` (multi-threaded bounded-memory `.m3u8` downloader), `InstagramExtractor` (Isolate-offloaded multi-source extractor), `LinkResolver`, `DatabaseService`, `AppSettings`, `AndroidBridge`, `ShareIntentService`.
- `lib/screens/` — `LibraryScreen` (sliver list, search, category filters, clipboard banner, FAB), `SettingsScreen` (engine controls + `UiAppearanceSection` + `UiUpdateSection` + `UiDeveloperSection`).
- `lib/widgets/` — `DownloadTile`, `LinkInspectSheet` (preview + quality/carousel picker), `DownloadDetailSheet`.
- `tool/` — `extract_check.dart` (universal CLI check), `ig_check.dart` (Instagram CLI check).

## Commands
- `flutter test` — runs extractor, HLS, pause/resume, model, Instagram, parallel downloader, and share tests.
- `flutter analyze` — static analysis (must report zero issues).
- `dart run tool/extract_check.dart [--download <dir>] '<url>'` — live desktop extraction & download check.
- `make run` / `make build` — run or build release APK.

## Release (Ash Store)
- Published through the Ash Store kit: `store.json` (id `linkdrop`), `store.mk`, `index.html` + `CNAME` (`linkdrop.itsash.in`). See `../ash-store/store-kit/STORE.md`.
- `make deploy` = bump version → build → commit, tag `vX.Y.Z`, push → GitHub release with `linkdrop.apk` → repo topics, homepage, Pages. Never create releases, tags or asset names by hand.
- Do not edit `store.mk` here. Edit `../ash-store/store-kit/store.mk`, then run `make store-sync` at the workspace root.
