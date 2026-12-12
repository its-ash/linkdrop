import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'extractors/hls_parser.dart';
import 'parallel_downloader.dart';

/// Multi-threaded HLS (`.m3u8`) stream downloader with bounded memory reorder
/// buffering so even long HD streams stay low-memory and write cleanly in order.
class HlsDownloader {
  HlsDownloader(
    this._dio, {
    this.maxConnections = 8,
    this.maxRetries = 4,
  });

  final Dio _dio;
  final int maxConnections;
  final int maxRetries;

  /// Downloads an HLS playlist (master or media) to [savePath] and returns total bytes written.
  Future<int> download(
    String playlistUrl,
    String savePath, {
    Map<String, String> headers = const {},
    CancelToken? cancelToken,
    int? connectionsOverride,
    void Function(DownloadProgress progress)? onDetailedProgress,
  }) async {
    final workers = (connectionsOverride ?? maxConnections).clamp(1, 12);

    var targetUrl = playlistUrl;
    var playlistResp = await _dio.get<String>(
      targetUrl,
      cancelToken: cancelToken,
      options: Options(
        followRedirects: true,
        maxRedirects: 8,
        validateStatus: (s) => s != null && s < 400,
        responseType: ResponseType.plain,
        headers: headers,
      ),
    );

    var text = playlistResp.data ?? '';
    var baseUri = playlistResp.realUri;

    // Auto-select best quality if given a master playlist directly.
    if (isHlsMasterPlaylist(text)) {
      final variants = parseHlsMaster(text, baseUri);
      if (variants.isEmpty) {
        throw const HttpException('HLS master playlist contains no playable streams.');
      }
      targetUrl = variants.first.url;
      playlistResp = await _dio.get<String>(
        targetUrl,
        cancelToken: cancelToken,
        options: Options(
          followRedirects: true,
          maxRedirects: 8,
          validateStatus: (s) => s != null && s < 400,
          responseType: ResponseType.plain,
          headers: headers,
        ),
      );
      text = playlistResp.data ?? '';
      baseUri = playlistResp.realUri;
    }

    final media = parseHlsMedia(text, baseUri);
    if (media.segments.isEmpty) {
      throw const HttpException('HLS playlist contains no downloadable segments.');
    }

    for (final seg in media.segments) {
      if (seg.key != null && !seg.key!.isNone) {
        throw HttpException('Encrypted HLS stream (${seg.key!.method}) is not supported.');
      }
    }

    final file = File(savePath);
    await file.parent.create(recursive: true);
    final sink = file.openWrite();

    var totalWritten = 0;
    var completedSegments = 0;
    final totalSegments = media.segments.length;
    var lastBytes = 0;
    var lastAt = DateTime.now();
    var emaSpeed = 0.0;
    var activeWorkers = 0;

    void reportProgress() {
      if (onDetailedProgress == null) return;
      final now = DateTime.now();
      final elapsedMs = now.difference(lastAt).inMilliseconds;
      if (elapsedMs >= 350) {
        final delta = totalWritten - lastBytes;
        if (delta >= 0) {
          final instant = delta / (elapsedMs / 1000.0);
          emaSpeed = emaSpeed == 0 ? instant : (emaSpeed * 0.72 + instant * 0.28);
        }
        lastBytes = totalWritten;
        lastAt = now;
      }
      final estTotal = completedSegments > 0
          ? ((totalWritten / completedSegments) * totalSegments).round()
          : 0;
      onDetailedProgress(
        DownloadProgress(
          receivedBytes: totalWritten,
          totalBytes: max(estTotal, totalWritten),
          speedBytesPerSec: emaSpeed,
          activeConnections: activeWorkers,
          phaseLabel: 'Segment $completedSegments / $totalSegments',
        ),
      );
    }

    final abort = CancelToken();
    var finished = false;
    Completer<void>? windowSpace;

    void wakeWaiters() {
      if (windowSpace != null && !windowSpace!.isCompleted) {
        windowSpace!.complete();
        windowSpace = null;
      }
    }

    if (cancelToken?.isCancelled ?? false) abort.cancel('canceled');
    if (cancelToken != null && !cancelToken.isCancelled) {
      unawaited(
        cancelToken.whenCancel.then((_) {
          if (!finished && !abort.isCancelled) abort.cancel('canceled');
          wakeWaiters();
        }),
      );
    }

    Object? failure;
    StackTrace? failureStack;

    try {
      // Write fMP4 init segment first if present.
      if (media.initSegmentUrl != null) {
        final initBytes = await _fetchBytes(
          media.initSegmentUrl!,
          headers: headers,
          byteRangeLength: media.initByteRangeLength,
          byteRangeOffset: media.initByteRangeOffset,
          cancelToken: abort,
        );
        sink.add(initBytes);
        totalWritten += initBytes.length;
      }

      // Bounded sliding reorder buffer: keeps peak memory low (~2 * workers segments).
      final maxWindow = workers * 2;
      final pendingWrite = <int, Uint8List>{};
      var nextWriteIndex = 0;
      var nextFetchIndex = 0;

      void flushContiguous() {
        while (pendingWrite.containsKey(nextWriteIndex)) {
          final bytes = pendingWrite.remove(nextWriteIndex)!;
          sink.add(bytes);
          totalWritten += bytes.length;
          completedSegments++;
          nextWriteIndex++;
        }
        wakeWaiters();
        reportProgress();
      }

      Future<void> worker() async {
        activeWorkers++;
        try {
          while (!abort.isCancelled) {
            // Backpressure: don't run too far ahead of nextWriteIndex.
            while (!abort.isCancelled && nextFetchIndex - nextWriteIndex >= maxWindow) {
              windowSpace ??= Completer<void>();
              await windowSpace!.future;
            }
            if (abort.isCancelled || nextFetchIndex >= totalSegments) return;
            final idx = nextFetchIndex++;
            final seg = media.segments[idx];
            final bytes = await _fetchBytes(
              seg.url,
              headers: headers,
              byteRangeLength: seg.byteRangeLength,
              byteRangeOffset: seg.byteRangeOffset,
              cancelToken: abort,
            );
            if (abort.isCancelled) return;
            pendingWrite[idx] = bytes;
            flushContiguous();
          }
        } finally {
          activeWorkers--;
        }
      }

      Future<void> guarded() async {
        try {
          await worker();
        } catch (e, st) {
          if (failure == null) {
            failure = e;
            failureStack = st;
          }
          if (!abort.isCancelled) abort.cancel('error');
          wakeWaiters();
        }
      }

      await Future.wait(List.generate(min(workers, totalSegments), (_) => guarded()));
      finished = true;
      flushContiguous();
    } finally {
      await sink.flush();
      await sink.close();
    }

    if (cancelToken?.isCancelled ?? false) {
      throw DioException.requestCancelled(requestOptions: RequestOptions(path: playlistUrl), reason: 'canceled');
    }
    if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
    if (completedSegments < totalSegments) {
      throw HttpException('HLS download incomplete ($completedSegments of $totalSegments segments).');
    }
    return totalWritten;
  }

  Future<Uint8List> _fetchBytes(
    String url, {
    required Map<String, String> headers,
    required CancelToken cancelToken,
    int? byteRangeLength,
    int? byteRangeOffset,
  }) async {
    final reqHeaders = <String, String>{...headers};
    if (byteRangeLength != null && byteRangeOffset != null) {
      reqHeaders['Range'] = 'bytes=$byteRangeOffset-${byteRangeOffset + byteRangeLength - 1}';
    }

    var attempt = 0;
    while (true) {
      try {
        final resp = await _dio.get<List<int>>(
          url,
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.bytes,
            followRedirects: true,
            maxRedirects: 6,
            validateStatus: (s) => s != null && s < 400,
            headers: reqHeaders,
          ),
        );
        final data = resp.data;
        if (data == null || data.isEmpty) throw const HttpException('Empty HLS segment.');
        return data is Uint8List ? data : Uint8List.fromList(data);
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) rethrow;
        final code = e.response?.statusCode;
        if (code == 401 || code == 403 || code == 404 || code == 410) rethrow;
        if (++attempt > maxRetries) rethrow;
      } on SocketException {
        if (++attempt > maxRetries) rethrow;
      } on HttpException {
        if (++attempt > maxRetries) rethrow;
      }
      await Future<void>.delayed(Duration(milliseconds: 300 * attempt * attempt));
    }
  }
}
