import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../models/download_item.dart';
import '../utils/formatters.dart';
import '../utils/share_parser.dart';
import 'android_bridge.dart';
import 'app_settings.dart';
import 'database_service.dart';
import 'extractors/extracted_media.dart';
import 'extractors/media_extractor_registry.dart';
import 'hls_downloader.dart';
import 'instagram_extractor.dart';
import 'link_resolver.dart';
import 'parallel_downloader.dart';

/// Aggregate telemetry displayed in the app bar / header strip without
/// triggering full list rebuilds.
class TransferSummary {
  const TransferSummary({
    this.activeCount = 0,
    this.queuedCount = 0,
    this.totalSpeedBytesPerSec = 0,
  });

  final int activeCount;
  final int queuedCount;
  final double totalSpeedBytesPerSec;

  bool get hasActivity => activeCount > 0 || queuedCount > 0;
}

class DownloadSelection {
  const DownloadSelection({
    required this.item,
    required this.variant,
    this.customFileName,
  });

  final MediaItem item;
  final MediaVariant variant;
  final String? customFileName;
}

class DownloadManager {
  DownloadManager._() : _dio = createDownloadDio(maxConnectionsPerHost: 16) {
    _resolver = LinkResolver(_dio);
    _instagram = InstagramExtractor(
      dio: _dio,
      cookieProvider: AndroidBridge.getInstagramCookies,
    );
    _registry = MediaExtractorRegistry(
      _dio,
      linkResolver: _resolver,
      instagramExtractor: _instagram,
    );
    _downloader = ParallelDownloader(_dio);
    _hlsDownloader = HlsDownloader(_dio);
  }

  static final DownloadManager instance = DownloadManager._();

  final Dio _dio;
  late final LinkResolver _resolver;
  late final InstagramExtractor _instagram;
  late final MediaExtractorRegistry _registry;
  late final ParallelDownloader _downloader;
  late final HlsDownloader _hlsDownloader;

  final Map<String, CancelToken> _cancelTokens = {};
  final Map<String, PauseToken> _pauseTokens = {};
  final Map<String, _ProgressNotifier> _progressNotifiers = {};
  final Map<String, DateTime> _lastProgressTick = {};
  final Set<String> _runningIds = {};
  final Queue<String> _pendingQueue = Queue<String>();

  final _itemsController = StreamController<List<DownloadItem>>.broadcast();
  Stream<List<DownloadItem>> get itemsStream => _itemsController.stream;

  final ValueNotifier<TransferSummary> summaryNotifier = ValueNotifier(const TransferSummary());

  List<DownloadItem> _items = [];
  List<DownloadItem> get items => List.unmodifiable(_items);

  DateTime _lastForegroundUpdate = DateTime.fromMillisecondsSinceEpoch(0);
  bool _foregroundRunning = false;

  ValueListenable<DownloadProgress?> progressFor(String id) {
    return _progressNotifiers.putIfAbsent(id, () => _ProgressNotifier(null));
  }

  Future<void> init() async {
    await AppSettings.instance.init();
    unawaited(AndroidBridge.getInstagramSessionStatus());
    _items = await DatabaseService.instance.all();

    for (var i = 0; i < _items.length; i++) {
      final item = _items[i];
      if (item.status == DownloadStatus.queued ||
          item.status == DownloadStatus.resolving ||
          item.status == DownloadStatus.downloading ||
          item.status == DownloadStatus.merging) {
        final hasPart = await _hasResumablePart(item);

        final updated = hasPart
            ? item.copyWith(
                status: DownloadStatus.paused,
                errorMessage: 'Interrupted — tap Resume to continue.',
              )
            : item.copyWith(
                status: DownloadStatus.failed,
                errorMessage: 'Interrupted before completion.',
              );
        _items[i] = updated;
        await DatabaseService.instance.upsert(updated);
      }
    }
    _emit();
  }

  void _emit() {
    if (!_itemsController.isClosed) {
      _itemsController.add(List.unmodifiable(_items));
    }
    _refreshSummary();
  }

  void _update(DownloadItem item) {
    final idx = _items.indexWhere((e) => e.id == item.id);
    if (idx >= 0) {
      _items[idx] = item;
    } else {
      _items.insert(0, item);
    }
    _emit();
    unawaited(DatabaseService.instance.upsert(item));
  }

  void _emitProgress(String id, DownloadProgress progress) {
    final now = DateTime.now();
    final last = _lastProgressTick[id];
    final isDone = progress.totalBytes > 0 && progress.receivedBytes >= progress.totalBytes;
    if (!isDone && last != null && now.difference(last) < const Duration(milliseconds: 160)) {
      return;
    }
    _lastProgressTick[id] = now;

    // Update only the per-item notifier (no full list rebuild!).
    final notifier = _progressNotifiers[id];
    if (notifier != null) {
      notifier.value = progress;
    }

    // Keep backing model counts current without emitting the full list stream.
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx >= 0) {
      final cur = _items[idx];
      _items[idx] = cur.copyWith(
        receivedBytes: progress.receivedBytes,
        totalBytes: progress.totalBytes > 0 ? progress.totalBytes : cur.totalBytes,
      );
    }

    _refreshSummary();
    _syncForegroundNotification();
  }

  void _refreshSummary() {
    var active = 0;
    var queued = 0;
    var totalSpeed = 0.0;
    for (final item in _items) {
      if (item.status == DownloadStatus.queued) {
        queued++;
      } else if (item.status == DownloadStatus.resolving ||
          item.status == DownloadStatus.downloading ||
          item.status == DownloadStatus.merging) {
        active++;
        final p = _progressNotifiers[item.id]?.value;
        if (p != null) totalSpeed += p.speedBytesPerSec;
      }
    }
    summaryNotifier.value = TransferSummary(
      activeCount: active,
      queuedCount: queued,
      totalSpeedBytesPerSec: totalSpeed,
    );
  }

  void _syncForegroundNotification({bool force = false}) {
    final summary = summaryNotifier.value;
    if (!summary.hasActivity) {
      if (_foregroundRunning) {
        _foregroundRunning = false;
        unawaited(AndroidBridge.stopForegroundNotification());
      }
      return;
    }

    final now = DateTime.now();
    if (!force && _foregroundRunning && now.difference(_lastForegroundUpdate) < const Duration(milliseconds: 900)) {
      return;
    }
    _lastForegroundUpdate = now;
    _foregroundRunning = true;

    final activeItems = _items
        .where(
          (i) =>
              i.status == DownloadStatus.downloading ||
              i.status == DownloadStatus.resolving ||
              i.status == DownloadStatus.merging,
        )
        .toList();
    if (activeItems.isEmpty) return;

    final title = activeItems.length == 1
        ? activeItems.first.displayTitle
        : 'Downloading ${activeItems.length} files';

    var totalBytes = 0;
    var receivedBytes = 0;
    for (final it in activeItems) {
      totalBytes += it.totalBytes;
      receivedBytes += it.receivedBytes;
    }
    final pct = totalBytes > 0 ? ((receivedBytes / totalBytes) * 100).round().clamp(0, 100) : -1;
    final speedStr = formatSpeed(summary.totalSpeedBytesPerSec);
    final parts = <String>[
      if (pct >= 0) '$pct%',
      if (speedStr.isNotEmpty) speedStr,
      if (summary.queuedCount > 0) '${summary.queuedCount} queued',
    ];
    unawaited(
      AndroidBridge.updateForegroundNotification(
        title: title,
        subtitle: parts.isEmpty ? 'Preparing…' : parts.join(' · '),
        progressPercent: pct < 0 ? 0 : pct,
        indeterminate: pct < 0,
      ),
    );
  }

  /// True while a download for the same (normalized) link is still running.
  bool isInProgress(String url) {
    final key = normalizeUrl(url);
    return _items.any(
      (e) => e.isActive && normalizeUrl(e.url) == key,
    );
  }

  /// Inspects any URL (YouTube, Instagram, Facebook, TikTok, X, Reddit,
  /// Pinterest, Vimeo, Threads, Dailymotion, Streamable, HLS, direct file, or
  /// any website) and returns selectable media items + quality variants.
  Future<ExtractedMedia> inspectUrl(String url, {CancelToken? cancelToken}) {
    return _registry.extract(
      url,
      cancelToken: cancelToken,
      sniff: _nativeSniff,
    );
  }

  Future<SniffResult?> _nativeSniff(
    Uri uri,
    String userAgent, {
    CancelToken? cancelToken,
  }) async {
    if (!AndroidBridge.isSupported) return null;
    final reqId = const Uuid().v4();
    if (cancelToken?.isCancelled ?? false) return const SniffResult(cancelled: true);
    if (cancelToken != null) {
      unawaited(
        cancelToken.whenCancel.then((_) => AndroidBridge.cancelSniff(reqId)),
      );
    }
    return AndroidBridge.sniffMedia(
      requestId: reqId,
      url: uri.toString(),
      userAgent: userAgent,
      timeoutMs: 16000,
    );
  }

  /// Picks the best variant matching the user's [QualityPreference].
  MediaVariant pickPreferredVariant(MediaItem item, QualityPreference pref) {
    if (item.variants.length == 1) return item.variants.first;
    if (pref == QualityPreference.audioOnly) {
      final audio = item.audioVariants;
      if (audio.isNotEmpty) return audio.first;
    }
    final videos = item.videoVariants;
    if (videos.isEmpty) return item.variants.first;
    final cap = pref.maxHeight;
    if (cap == null) return videos.first;
    final underCap = videos.where((v) => v.height != null && v.height! <= cap).toList();
    if (underCap.isNotEmpty) return underCap.first;
    return videos.last;
  }

  /// Enqueues one or more pre-inspected media selections (used by the Quality
  /// Picker sheet so zero duplicate extraction happens).
  Future<void> enqueueSelections(
    ExtractedMedia media,
    List<DownloadSelection> selections,
  ) async {
    if (selections.isEmpty) return;

    if (AppSettings.instance.wifiOnly && !await AndroidBridge.isOnWifi()) {
      throw MediaExtractException('Wi-Fi only mode is enabled. Connect to Wi-Fi or turn it off in Settings.');
    }

    final workDir = await _workingDirectory();
    for (var i = 0; i < selections.length; i++) {
      final sel = selections[i];
      final v = sel.variant;
      final id = const Uuid().v4();

      final baseName = sel.customFileName?.trim().isNotEmpty == true
          ? sel.customFileName!.trim()
          : (sel.item.suggestedFileName ?? media.title);
      final fileName = buildDownloadFileName(
        baseName: baseName,
        extension: v.extension,
        slideIndex: selections.length > 1 && sel.customFileName == null ? i + 1 : null,
      );
      final tempTarget = await _uniquePath(workDir, fileName);

      final itemUrl = media.platform == 'Instagram' && selections.length > 1
          ? '${media.sourceUrl}${media.sourceUrl.contains('?') ? '&' : '?'}img_index=${i + 1}'
          : media.sourceUrl;

      final entry = DownloadItem(
        id: id,
        url: itemUrl,
        fileName: p.basename(tempTarget),
        filePath: tempTarget,
        status: DownloadStatus.queued,
        createdAt: DateTime.now(),
        mimeType: v.mimeType,
        totalBytes: v.fileSizeBytes ?? 0,
        platform: media.platform,
        title: selections.length > 1 ? '${media.title} (${i + 1}/${selections.length})' : media.title,
        thumbnailUrl: sel.item.thumbnailUrl ?? media.thumbnailUrl,
        qualityLabel: v.label,
        resolvedUrl: v.url,
        audioUrl: v.audioUrl,
        headersJson: v.headers.isEmpty ? null : jsonEncode(v.headers),
        isHls: v.isHls,
        maxConnections: v.maxConnections,
      );
      _update(entry);
      _pendingQueue.addLast(id);
    }

    _pumpQueue();
  }

  /// Auto-extracts and immediately downloads using the user's preferred quality
  /// (used when Auto-start on share is enabled or retrying an unresolved URL).
  Future<void> startFromSharedUrl(String url) async {
    if (AppSettings.instance.wifiOnly && !await AndroidBridge.isOnWifi()) {
      final id = const Uuid().v4();
      _update(
        DownloadItem(
          id: id,
          url: url,
          fileName: _fileNameGuess(url),
          filePath: '',
          status: DownloadStatus.failed,
          createdAt: DateTime.now(),
          platform: detectPlatformName(url),
          errorMessage: 'Wi-Fi only mode is enabled. Connect to Wi-Fi or turn it off in Settings.',
        ),
      );
      return;
    }

    final id = const Uuid().v4();
    final cancelToken = CancelToken();
    _cancelTokens[id] = cancelToken;

    final placeholder = DownloadItem(
      id: id,
      url: url,
      fileName: _fileNameGuess(url),
      filePath: '',
      status: DownloadStatus.resolving,
      createdAt: DateTime.now(),
      platform: detectPlatformName(url),
    );
    _update(placeholder);
    _syncForegroundNotification(force: true);

    try {
      final media = await inspectUrl(url, cancelToken: cancelToken);
      if (cancelToken.isCancelled) {
        _cancelTokens.remove(id);
        return;
      }

      final pref = AppSettings.instance.defaultQuality;
      final workDir = await _workingDirectory();

      for (var i = 0; i < media.items.length; i++) {
        final mi = media.items[i];
        final v = pickPreferredVariant(mi, pref);
        final fileName = buildDownloadFileName(
          baseName: mi.suggestedFileName ?? media.title,
          extension: v.extension,
          slideIndex: media.items.length > 1 ? i + 1 : null,
        );
        final tempTarget = await _uniquePath(workDir, fileName);
        if (cancelToken.isCancelled) {
          _cancelTokens.remove(id);
          return;
        }

        final entryId = i == 0 ? id : const Uuid().v4();
        final itemUrl = media.platform == 'Instagram' && media.items.length > 1
            ? '${media.sourceUrl}${media.sourceUrl.contains('?') ? '&' : '?'}img_index=${i + 1}'
            : media.sourceUrl;

        final entry = (i == 0
                ? placeholder
                : DownloadItem(
                    id: entryId,
                    url: itemUrl,
                    fileName: p.basename(tempTarget),
                    filePath: tempTarget,
                    status: DownloadStatus.queued,
                    createdAt: DateTime.now(),
                  ))
            .copyWith(
              url: itemUrl,
              fileName: p.basename(tempTarget),
              filePath: tempTarget,
              status: DownloadStatus.queued,
              mimeType: v.mimeType,
              totalBytes: v.fileSizeBytes ?? 0,
              platform: media.platform,
              title: media.items.length > 1 ? '${media.title} (${i + 1}/${media.items.length})' : media.title,
              thumbnailUrl: mi.thumbnailUrl ?? media.thumbnailUrl,
              qualityLabel: v.label,
              resolvedUrl: v.url,
              audioUrl: v.audioUrl,
              headersJson: v.headers.isEmpty ? null : jsonEncode(v.headers),
              isHls: v.isHls,
              maxConnections: v.maxConnections,
              clearError: true,
            );
        _update(entry);
        _pendingQueue.addLast(entryId);
      }

      _cancelTokens.remove(id);
      _pumpQueue();
    } on DioException catch (e) {
      _cancelTokens.remove(id);
      if (e.type == DioExceptionType.cancel || cancelToken.isCancelled) {
        _update(placeholder.copyWith(status: DownloadStatus.canceled, clearError: true));
      } else {
        _update(placeholder.copyWith(status: DownloadStatus.failed, errorMessage: _describeDio(e)));
      }
      _syncForegroundNotification(force: true);
    } on MediaExtractException catch (e) {
      _cancelTokens.remove(id);
      if (!cancelToken.isCancelled) {
        _update(placeholder.copyWith(status: DownloadStatus.failed, errorMessage: e.message));
      }
      _syncForegroundNotification(force: true);
    } on LinkResolveException catch (e) {
      _cancelTokens.remove(id);
      if (!cancelToken.isCancelled) {
        _update(placeholder.copyWith(status: DownloadStatus.failed, errorMessage: e.message));
      }
      _syncForegroundNotification(force: true);
    } catch (e) {
      _cancelTokens.remove(id);
      if (!cancelToken.isCancelled) {
        _update(placeholder.copyWith(status: DownloadStatus.failed, errorMessage: e.toString()));
      }
      _syncForegroundNotification(force: true);
    }
  }

  void _pumpQueue() {
    final limit = AppSettings.instance.maxConcurrentDownloads;
    while (_runningIds.length < limit && _pendingQueue.isNotEmpty) {
      final nextId = _pendingQueue.removeFirst();
      final idx = _items.indexWhere((e) => e.id == nextId);
      if (idx < 0) continue;
      final item = _items[idx];
      if (item.status != DownloadStatus.queued) continue;
      _runningIds.add(nextId);
      unawaited(_executeItem(item));
    }
    _syncForegroundNotification(force: true);
  }

  Future<void> _executeItem(DownloadItem initial) async {
    final id = initial.id;
    final cancelToken = CancelToken();
    final pauseToken = PauseToken();
    _cancelTokens[id] = cancelToken;
    _pauseTokens[id] = pauseToken;

    var item = initial.copyWith(status: DownloadStatus.downloading, clearError: true);
    _update(item);

    final workPath = item.filePath;
    final partPath = '$workPath.part';
    final videoTempPath = '$workPath.video.part';
    final audioTempPath = '$workPath.audio.part';
    final headers = item.headers;
    final targetUrl = item.resolvedUrl ?? item.url;
    final connections = item.maxConnections != null
        ? item.maxConnections!.clamp(1, AppSettings.instance.connectionsPerDownload)
        : AppSettings.instance.connectionsPerDownload;

    try {
      int finalBytes;

      if (item.isHls && (item.audioUrl == null || item.audioUrl!.isEmpty)) {
        finalBytes = await _hlsDownloader.download(
          targetUrl,
          partPath,
          headers: headers,
          cancelToken: cancelToken,
          connectionsOverride: connections,
          onDetailedProgress: (p) => _emitProgress(id, p),
        );
      } else if (item.audioUrl != null && item.audioUrl!.isNotEmpty) {
        // Dual-track download (video + audio) followed by lossless native Android MediaMuxer!
        finalBytes = await _downloadAndMux(
          item: item,
          videoUrl: targetUrl,
          audioUrl: item.audioUrl!,
          videoPath: videoTempPath,
          audioPath: audioTempPath,
          outputPartPath: partPath,
          headers: headers,
          connections: connections,
          cancelToken: cancelToken,
          pauseToken: pauseToken,
        );
      } else {
        finalBytes = await _downloader.download(
          targetUrl,
          partPath,
          headers: headers,
          cancelToken: cancelToken,
          pauseToken: pauseToken,
          connectionsOverride: connections,
          knownTotalBytes: item.totalBytes > 0 ? item.totalBytes : null,
          resumable: true,
          onDetailedProgress: (p) => _emitProgress(id, p),
        );
      }

      if (finalBytes <= 0) {
        await _cleanupPart(partPath);
        _update(
          item.copyWith(
            status: DownloadStatus.failed,
            errorMessage: 'Server returned an empty file.',
          ),
        );
        return;
      }

      // Publish to public Android Downloads/LinkDrop via MediaStore (visible in Gallery & Files!).
      String finalPath = workPath;
      String finalName = item.fileName;
      String? contentUri;

      if (AndroidBridge.isSupported) {
        final published = await AndroidBridge.publishToDownloads(
          sourcePath: partPath,
          fileName: item.fileName,
          mimeType: item.mimeType,
        );
        if (published != null) {
          finalPath = published.displayPath;
          finalName = published.fileName;
          contentUri = published.contentUri.isNotEmpty ? published.contentUri : null;
        } else {
          await File(partPath).rename(workPath);
        }
      } else {
        await File(partPath).rename(workPath);
      }

      _update(
        item.copyWith(
          fileName: finalName,
          filePath: finalPath,
          contentUri: contentUri,
          status: DownloadStatus.completed,
          receivedBytes: finalBytes,
          totalBytes: finalBytes,
          completedAt: DateTime.now(),
          clearError: true,
        ),
      );
    } on DownloadPausedException {
      final latest = _items.where((e) => e.id == id).firstOrNull ?? item;
      _update(latest.copyWith(status: DownloadStatus.paused, clearError: true));
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel || cancelToken.isCancelled) {
        await _cleanupPart(partPath);
        await _cleanupPart(videoTempPath);
        await _cleanupPart(audioTempPath);
        _update(item.copyWith(status: DownloadStatus.canceled, clearError: true));
      } else {
        final latest = _items.where((e) => e.id == id).firstOrNull ?? item;
        _update(
          latest.copyWith(
            status: DownloadStatus.failed,
            errorMessage: 'Download failed: ${_describeDio(e)}',
          ),
        );
      }
    } catch (e) {
      final latest = _items.where((e) => e.id == id).firstOrNull ?? item;
      _update(
        latest.copyWith(
          status: DownloadStatus.failed,
          errorMessage: 'Download failed: $e',
        ),
      );
    } finally {
      _runningIds.remove(id);
      _cancelTokens.remove(id);
      _pauseTokens.remove(id);
      _lastProgressTick.remove(id);
      _disposeProgressNotifier(id);
      _pumpQueue();
    }
  }

  Future<int> _downloadAndMux({
    required DownloadItem item,
    required String videoUrl,
    required String audioUrl,
    required String videoPath,
    required String audioPath,
    required String outputPartPath,
    required Map<String, String> headers,
    required int connections,
    required CancelToken cancelToken,
    required PauseToken pauseToken,
  }) async {
    var vidReceived = 0;
    var vidTotal = 0;
    var vidSpeed = 0.0;
    var vidConns = 0;

    var audReceived = 0;
    var audTotal = 0;
    var audSpeed = 0.0;
    var audConns = 0;

    void emitCombined() {
      final combinedTotal = (vidTotal > 0 && audTotal > 0)
          ? vidTotal + audTotal
          : (item.totalBytes > 0 ? item.totalBytes : vidTotal + audTotal);
      _emitProgress(
        item.id,
        DownloadProgress(
          receivedBytes: vidReceived + audReceived,
          totalBytes: combinedTotal,
          speedBytesPerSec: vidSpeed + audSpeed,
          activeConnections: vidConns + audConns,
        ),
      );
    }

    final vidConnsCap = (connections * 3 ~/ 4).clamp(1, 8);
    final audConnsCap = (connections - vidConnsCap).clamp(1, 4);

    // Pass per-track known total bytes for YouTube query-range streams via `clen` query param.
    int? clenFromUrl(String u) => int.tryParse(Uri.tryParse(u)?.queryParameters['clen'] ?? '');

    if (item.isHls) {
      await Future.wait([
        _hlsDownloader.download(
          videoUrl,
          videoPath,
          headers: headers,
          cancelToken: cancelToken,
          connectionsOverride: vidConnsCap,
          onDetailedProgress: (p) {
            vidReceived = p.receivedBytes;
            vidTotal = p.totalBytes;
            vidSpeed = p.speedBytesPerSec;
            vidConns = p.activeConnections;
            emitCombined();
          },
        ),
        _hlsDownloader.download(
          audioUrl,
          audioPath,
          headers: headers,
          cancelToken: cancelToken,
          connectionsOverride: audConnsCap,
          onDetailedProgress: (p) {
            audReceived = p.receivedBytes;
            audTotal = p.totalBytes;
            audSpeed = p.speedBytesPerSec;
            audConns = p.activeConnections;
            emitCombined();
          },
        ),
      ]);
    } else {
      await Future.wait([
        _downloader.download(
          videoUrl,
          videoPath,
          headers: headers,
          cancelToken: cancelToken,
          pauseToken: pauseToken,
          connectionsOverride: vidConnsCap,
          knownTotalBytes: clenFromUrl(videoUrl),
          resumable: true,
          onDetailedProgress: (p) {
            vidReceived = p.receivedBytes;
            vidTotal = p.totalBytes;
            vidSpeed = p.speedBytesPerSec;
            vidConns = p.activeConnections;
            emitCombined();
          },
        ),
        _downloader.download(
          audioUrl,
          audioPath,
          headers: headers,
          cancelToken: cancelToken,
          pauseToken: pauseToken,
          connectionsOverride: audConnsCap,
          knownTotalBytes: clenFromUrl(audioUrl),
          resumable: true,
          onDetailedProgress: (p) {
            audReceived = p.receivedBytes;
            audTotal = p.totalBytes;
            audSpeed = p.speedBytesPerSec;
            audConns = p.activeConnections;
            emitCombined();
          },
        ),
      ]);
    }

    if (cancelToken.isCancelled) {
      throw DioException.requestCancelled(requestOptions: RequestOptions(path: videoUrl), reason: 'canceled');
    }
    if (pauseToken.isPaused) {
      throw const DownloadPausedException();
    }

    // Lossless Android native MediaMuxer merge.
    final merging = (_items.where((e) => e.id == item.id).firstOrNull ?? item).copyWith(
      status: DownloadStatus.merging,
      clearError: true,
    );
    _update(merging);
    _emitProgress(
      item.id,
      DownloadProgress(
        receivedBytes: vidReceived + audReceived,
        totalBytes: vidReceived + audReceived,
        activeConnections: 0,
        phaseLabel: 'Merging video & audio…',
      ),
    );

    await AndroidBridge.muxVideoAudio(
      videoPath: videoPath,
      audioPath: audioPath,
      outputPath: outputPartPath,
    );

    await _cleanupPart(videoPath);
    await _cleanupPart(audioPath);
    return await File(outputPartPath).length();
  }

  /// Pauses an active download, preserving partial bytes and chunk offsets for resume.
  void pause(String id) {
    final pauseToken = _pauseTokens[id];
    if (pauseToken != null) {
      pauseToken.pause();
      return;
    }
    // If still in queue, remove from queue and mark paused.
    _pendingQueue.remove(id);
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx >= 0 && _items[idx].status == DownloadStatus.queued) {
      _update(_items[idx].copyWith(status: DownloadStatus.paused, clearError: true));
    }
  }

  /// Resumes a paused download from its saved chunk manifest.
  Future<void> resume(String id) async {
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    final item = _items[idx];
    if (item.status != DownloadStatus.paused) return;

    if (AppSettings.instance.wifiOnly && !await AndroidBridge.isOnWifi()) {
      _update(
        item.copyWith(
          status: DownloadStatus.paused,
          errorMessage: 'Waiting for Wi-Fi (Wi-Fi only mode is on).',
        ),
      );
      return;
    }

    if (item.resolvedUrl == null || item.filePath.isEmpty) {
      await retry(id);
      return;
    }

    _update(item.copyWith(status: DownloadStatus.queued, clearError: true));
    _pendingQueue.addLast(id);
    _pumpQueue();
  }

  void cancel(String id) {
    _pendingQueue.remove(id);
    _cancelTokens[id]?.cancel('canceled');
    if (_runningIds.contains(id)) return;
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    final item = _items[idx];
    if (item.isActive || item.status == DownloadStatus.paused) {
      if (item.filePath.isNotEmpty) {
        unawaited(_cleanupPart('${item.filePath}.part'));
        unawaited(_cleanupPart('${item.filePath}.video.part'));
        unawaited(_cleanupPart('${item.filePath}.audio.part'));
      }
      _update(item.copyWith(status: DownloadStatus.canceled, clearError: true));
    }
  }

  /// Retries a failed or canceled download cleanly IN-PLACE (no duplicate ghost row!).
  Future<void> retry(String id) async {
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    final item = _items[idx];
    if (item.isActive) return;

    // If we still have a partial file with a manifest AND the error wasn't an expired link, try resuming first.
    final isExpired = (item.errorMessage ?? '').contains('expired') ||
        (item.errorMessage ?? '').contains('HTTP 403') ||
        (item.errorMessage ?? '').contains('HTTP 410');

    final canResume = !isExpired &&
        item.resolvedUrl != null &&
        !item.isHls &&
        await _hasResumablePart(item);

    if (canResume) {
      _update(item.copyWith(status: DownloadStatus.queued, clearError: true));
      _pendingQueue.addLast(id);
      _pumpQueue();
      return;
    }

    // Fresh re-extraction in place so expired CDN URLs (YouTube/Instagram/TikTok) get fresh tokens!
    if (item.filePath.isNotEmpty) {
      await _cleanupPart('${item.filePath}.part');
      await _cleanupPart('${item.filePath}.video.part');
      await _cleanupPart('${item.filePath}.audio.part');
    }

    final url = item.url;
    await remove(id);
    await startFromSharedUrl(url);
  }

  Future<void> remove(String id) async {
    cancel(id);
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx >= 0) {
      final item = _items[idx];
      if (item.filePath.isNotEmpty) {
        if (item.status != DownloadStatus.completed) {
          await _deleteIfExists(item.filePath);
        }
        await _cleanupPart('${item.filePath}.part');
        await _cleanupPart('${item.filePath}.video.part');
        await _cleanupPart('${item.filePath}.audio.part');
      }
    }
    _disposeProgressNotifier(id);
    _items.removeWhere((e) => e.id == id);
    _emit();
    await DatabaseService.instance.delete(id);
  }

  Future<void> deleteCompletedFile(String id, {bool deleteFromDisk = true}) async {
    cancel(id);
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    final item = _items[idx];
    if (deleteFromDisk) {
      if (item.contentUri != null && item.contentUri!.isNotEmpty) {
        await AndroidBridge.deleteFile(item.contentUri!);
      }
      if (item.filePath.isNotEmpty) {
        await _deleteIfExists(item.filePath);
        await _cleanupPart('${item.filePath}.part');
        await _cleanupPart('${item.filePath}.video.part');
        await _cleanupPart('${item.filePath}.audio.part');
      }
    }
    _disposeProgressNotifier(id);
    _items.removeWhere((e) => e.id == id);
    _emit();
    await DatabaseService.instance.delete(id);
  }

  Future<bool> openItem(DownloadItem item) async {
    if (AndroidBridge.isSupported && item.openTarget.isNotEmpty) {
      final opened = await AndroidBridge.openFile(item.openTarget, mimeType: item.mimeType);
      if (opened) return true;
    }
    if (item.filePath.isNotEmpty) {
      final result = await OpenFilex.open(item.filePath);
      return result.type == ResultType.done;
    }
    return false;
  }

  Future<bool> shareItem(DownloadItem item) {
    return AndroidBridge.shareFile(
      item.openTarget,
      mimeType: item.mimeType,
      fileName: item.fileName,
    );
  }

  /// Removes completed entries from the library list (files remain in Downloads/LinkDrop).
  Future<int> clearCompletedHistory() async {
    final count = _items.where((e) => e.status == DownloadStatus.completed).length;
    if (count == 0) return 0;
    _items.removeWhere((e) => e.status == DownloadStatus.completed);
    _emit();
    await DatabaseService.instance.deleteWhereStatus([DownloadStatus.completed]);
    return count;
  }

  /// Removes all failed and canceled entries and their leftover temp files.
  Future<int> clearFailedAndCanceled() async {
    final targets = _items
        .where((e) => e.status == DownloadStatus.failed || e.status == DownloadStatus.canceled)
        .toList();
    for (final t in targets) {
      if (t.filePath.isNotEmpty) {
        await _cleanupPart('${t.filePath}.part');
        await _cleanupPart('${t.filePath}.video.part');
        await _cleanupPart('${t.filePath}.audio.part');
      }
      _disposeProgressNotifier(t.id);
    }
    _items.removeWhere((e) => e.status == DownloadStatus.failed || e.status == DownloadStatus.canceled);
    _emit();
    await DatabaseService.instance.deleteWhereStatus([DownloadStatus.failed, DownloadStatus.canceled]);
    return targets.length;
  }

  /// Deletes orphaned `.part` / `.meta.json` files from the app's working cache.
  Future<int> cleanTempCache() async {
    final activePaths = _items
        .where((i) => i.isActive || i.status == DownloadStatus.paused)
        .map((i) => i.filePath)
        .toSet();
    final dir = await _workingDirectory();
    if (!await dir.exists()) return 0;
    var freed = 0;
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      final path = entity.path;
      final isActive = activePaths.any((p) => p.isNotEmpty && path.startsWith(p));
      if (!isActive) {
        try {
          freed += await entity.length();
          await entity.delete();
        } catch (_) {}
      }
    }
    return freed;
  }

  void _disposeProgressNotifier(String id) {
    final n = _progressNotifiers[id];
    if (n == null) return;
    n.value = null;
    // Defer disposal until mounted ValueListenableBuilders unsubscribe so we
    // never trigger "ValueNotifier used after being disposed" on fast state flips.
    Future<void>.delayed(const Duration(milliseconds: 500), () {
      if (_runningIds.contains(id)) return;
      final current = _progressNotifiers[id];
      if (identical(current, n) && !current!.isObserved) {
        _progressNotifiers.remove(id);
        current.dispose();
      }
    });
  }

  String _describeDio(DioException e) {
    final code = e.response?.statusCode;
    if (code == 403 || code == 410) return 'link expired (HTTP $code). Tap Retry to refresh.';
    if (code == 429) return 'rate limited (HTTP 429). Wait a moment and retry.';
    if (code != null) return 'HTTP $code';
    return switch (e.type) {
      DioExceptionType.connectionTimeout || DioExceptionType.receiveTimeout || DioExceptionType.sendTimeout =>
        'connection timed out.',
      DioExceptionType.connectionError => 'no internet connection.',
      _ => e.message ?? e.type.name,
    };
  }

  Future<bool> _hasResumablePart(DownloadItem item) async {
    if (item.filePath.isEmpty) return false;
    final single = '${item.filePath}.part';
    if (await File(single).exists() && await File(ParallelDownloader.metaPathFor(single)).exists()) {
      return true;
    }
    if (item.audioUrl != null && item.audioUrl!.isNotEmpty) {
      final vid = '${item.filePath}.video.part';
      if (await File(vid).exists() && await File(ParallelDownloader.metaPathFor(vid)).exists()) {
        return true;
      }
    }
    return false;
  }

  Future<void> _cleanupPart(String partPath) async {
    await _deleteIfExists(partPath);
    await _deleteIfExists(ParallelDownloader.metaPathFor(partPath));
    await _deleteIfExists('${ParallelDownloader.metaPathFor(partPath)}.tmp');
  }

  Future<void> _deleteIfExists(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  Future<Directory> _workingDirectory() async {
    if (AndroidBridge.isSupported) {
      final temp = await getTemporaryDirectory();
      final dir = Directory(p.join(temp.path, 'linkdrop_work'));
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    }
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(base.path, 'LinkDrop'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<String> _uniquePath(Directory dir, String fileName) async {
    var candidate = p.join(dir.path, fileName);
    if (!await File(candidate).exists() && !await File('$candidate.part').exists()) {
      return candidate;
    }
    final ext = p.extension(fileName);
    final base = p.basenameWithoutExtension(fileName);
    var counter = 1;
    while (await File(candidate).exists() || await File('$candidate.part').exists()) {
      candidate = p.join(dir.path, '$base ($counter)$ext');
      counter++;
    }
    return candidate;
  }

  String _fileNameGuess(String url) {
    final uri = Uri.tryParse(url);
    final segments = uri?.pathSegments.where((s) => s.isNotEmpty).toList() ?? [];
    return segments.isNotEmpty ? segments.last : 'download';
  }
}

class _ProgressNotifier extends ValueNotifier<DownloadProgress?> {
  _ProgressNotifier(super.value);

  bool get isObserved => hasListeners;
}
