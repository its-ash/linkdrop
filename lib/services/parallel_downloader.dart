import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

/// Real-time telemetry emitted during an active download.
class DownloadProgress {
  const DownloadProgress({
    required this.receivedBytes,
    required this.totalBytes,
    this.speedBytesPerSec = 0,
    this.activeConnections = 1,
    this.phaseLabel,
  });

  final int receivedBytes;
  final int totalBytes;
  final double speedBytesPerSec;
  final int activeConnections;
  final String? phaseLabel;

  double? get fraction => totalBytes > 0 ? (receivedBytes / totalBytes).clamp(0.0, 1.0) : null;

  Duration? get eta {
    if (totalBytes <= 0 || speedBytesPerSec < 1024 || receivedBytes >= totalBytes) return null;
    final secs = ((totalBytes - receivedBytes) / speedBytesPerSec).ceil();
    return Duration(seconds: secs);
  }
}

/// Thrown when a download is intentionally paused (preserving `.part` + `.meta.json`).
class DownloadPausedException implements Exception {
  const DownloadPausedException();

  @override
  String toString() => 'Download paused';
}

/// Signal object for cleanly pausing a running [ParallelDownloader] job while
/// preserving its partial file and chunk manifest for instant resume.
class PauseToken {
  bool _paused = false;
  final _completer = Completer<void>();

  bool get isPaused => _paused;
  Future<void> get whenPaused => _completer.future;

  void pause() {
    if (_paused) return;
    _paused = true;
    if (!_completer.isCompleted) _completer.complete();
  }
}

/// Builds a shared, high-throughput [Dio] configured for multi-connection binary downloads.
Dio createDownloadDio({int maxConnectionsPerHost = 16}) {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 30),
      sendTimeout: const Duration(seconds: 20),
    ),
  );
  dio.httpClientAdapter = IOHttpClientAdapter(
    createHttpClient: () {
      final client = HttpClient();
      client.maxConnectionsPerHost = maxConnectionsPerHost;
      client.idleTimeout = const Duration(seconds: 30);
      client.connectionTimeout = const Duration(seconds: 20);
      return client;
    },
  );
  return dio;
}

/// Downloads one URL over several HTTP connections at once with buffered disk
/// writes, work-stealing chunks, EMA speed calculation, and crash-safe
/// pause/resume via a persisted `.meta.json` chunk manifest.
class ParallelDownloader {
  ParallelDownloader(
    this._dio, {
    this.maxConnections = 8,
    this.minChunkSize = 256 * 1024,
    this.maxChunkSize = 2 * 1024 * 1024,
    this.writeBufferSize = 256 * 1024,
    this.maxRetries = 5,
  });

  final Dio _dio;
  final int maxConnections;
  final int minChunkSize;
  final int maxChunkSize;
  final int writeBufferSize;
  final int maxRetries;

  static String metaPathFor(String partPath) => '$partPath.meta.json';

  /// Downloads [url] to [savePath] and returns the number of bytes written.
  /// [onProgress] gets (received, total); [onDetailedProgress] also includes
  /// EMA speed, ETA, and active thread count.
  Future<int> download(
    String url,
    String savePath, {
    Map<String, String> headers = const {},
    CancelToken? cancelToken,
    PauseToken? pauseToken,
    int? connectionsOverride,
    int? knownTotalBytes,
    bool resumable = true,
    void Function(int received, int total)? onProgress,
    void Function(DownloadProgress progress)? onDetailedProgress,
  }) async {
    final effectiveConnections = (connectionsOverride ?? maxConnections).clamp(1, 16);

    // YouTube CDN (googlevideo.com with non-ANDROID clients like ANDROID_VR)
    // serves full-speed ranged chunks via `&range=start-end` query param rather
    // than the HTTP Range header (which YouTube throttles or responds 200 to).
    final queryTotal = knownTotalBytes ?? _clenFromUrl(url);
    if (_usesQueryRange(url) && queryTotal != null && queryTotal > 0) {
      return _parallel(
        url,
        savePath,
        queryTotal,
        headers,
        effectiveConnections,
        etag: null,
        lastModified: null,
        resumable: resumable,
        useQueryRange: true,
        cancelToken: cancelToken,
        pauseToken: pauseToken,
        onProgress: onProgress,
        onDetailedProgress: onDetailedProgress,
      );
    }

    final probe = await _dio.get<ResponseBody>(
      url,
      cancelToken: cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        followRedirects: true,
        maxRedirects: 10,
        validateStatus: (s) => s != null && s < 400,
        headers: {...headers, 'Range': 'bytes=0-0', 'Accept-Encoding': 'identity'},
      ),
    );

    final total = _totalFromContentRange(probe.headers.value('content-range'));
    final etag = probe.headers.value('etag');
    final lastModified = probe.headers.value('last-modified');

    if (probe.statusCode == 206 && total != null && total > 0) {
      await _drain(probe.data);
      final finalUrl = probe.realUri.toString();
      try {
        return await _parallel(
          finalUrl,
          savePath,
          total,
          headers,
          effectiveConnections,
          etag: etag,
          lastModified: lastModified,
          resumable: resumable,
          useQueryRange: false,
          cancelToken: cancelToken,
          pauseToken: pauseToken,
          onProgress: onProgress,
          onDetailedProgress: onDetailedProgress,
        );
      } on _RangeIgnored {
        // Server claimed 206 on probe but ignored subsequent ranges.
      }
      return _single(
        url,
        savePath,
        headers,
        cancelToken: cancelToken,
        pauseToken: pauseToken,
        onProgress: onProgress,
        onDetailedProgress: onDetailedProgress,
      );
    }

    // 200: server does not support Range requests. Stream directly from this response.
    final length = int.tryParse(probe.headers.value(Headers.contentLengthHeader) ?? '') ?? 0;
    try {
      return await _writeStream(
        probe.data!.stream,
        savePath,
        length,
        cancelToken: cancelToken,
        pauseToken: pauseToken,
        onProgress: onProgress,
        onDetailedProgress: onDetailedProgress,
      );
    } on HttpException {
      // Dropped mid-way: retry from start.
    } on SocketException {
      // Dropped mid-way: retry from start.
    }
    return _single(
      url,
      savePath,
      headers,
      cancelToken: cancelToken,
      pauseToken: pauseToken,
      onProgress: onProgress,
      onDetailedProgress: onDetailedProgress,
    );
  }

  Future<int> _parallel(
    String url,
    String savePath,
    int total,
    Map<String, String> headers,
    int maxConns, {
    required String? etag,
    required String? lastModified,
    required bool resumable,
    required bool useQueryRange,
    required CancelToken? cancelToken,
    required PauseToken? pauseToken,
    required void Function(int, int)? onProgress,
    required void Function(DownloadProgress)? onDetailedProgress,
  }) async {
    final file = File(savePath);
    final metaPath = metaPathFor(savePath);
    await file.parent.create(recursive: true);

    List<_Chunk>? resumedChunks;
    if (resumable && await file.exists()) {
      resumedChunks = await _loadManifest(metaPath, total, etag, lastModified);
    }

    final List<_Chunk> chunks;
    final bool isResuming;
    if (resumedChunks != null && resumedChunks.isNotEmpty) {
      chunks = resumedChunks;
      isResuming = true;
    } else {
      final chunkSize = (total / (maxConns * 4)).ceil().clamp(minChunkSize, maxChunkSize);
      chunks = <_Chunk>[];
      for (var start = 0; start < total; start += chunkSize) {
        chunks.add(_Chunk(start, min(start + chunkSize, total) - 1));
      }
      isResuming = false;
    }

    final pendingIndices = <int>[
      for (var i = 0; i < chunks.length; i++)
        if (!chunks[i].isComplete) i,
    ];

    var received = chunks.fold<int>(0, (sum, c) => sum + c.done);
    if (pendingIndices.isEmpty && await file.exists() && await file.length() == total) {
      await _deleteQuiet(metaPath);
      onProgress?.call(total, total);
      onDetailedProgress?.call(DownloadProgress(receivedBytes: total, totalBytes: total, activeConnections: 0));
      return total;
    }

    final workers = min(maxConns, max(1, pendingIndices.length));
    final raf = await file.open(mode: isResuming ? FileMode.writeOnlyAppend : FileMode.write);
    final speed = _SpeedTracker(initialBytes: received);
    var activeWorkers = 0;

    Object? failure;
    StackTrace? failureStack;
    var lastMetaPersist = DateTime.now();

    Future<void> persistManifest() async {
      if (!resumable) return;
      try {
        final payload = jsonEncode({
          'total': total,
          'etag': etag,
          'lastModified': lastModified,
          'chunks': [
            for (final c in chunks) [c.start, c.end, c.done],
          ],
        });
        final tmp = File('$metaPath.tmp');
        await tmp.writeAsString(payload, flush: true);
        await tmp.rename(metaPath);
      } catch (_) {}
    }

    try {
      // Pre-allocate or keep existing size when resuming.
      if (!isResuming) {
        await raf.truncate(total);
      }

      var writeLock = Future<void>.value();
      Future<void> write(int position, Uint8List bytes) {
        final next = writeLock.then((_) async {
          await raf.setPosition(position);
          await raf.writeFrom(bytes);
        });
        writeLock = next.catchError((_) {});
        return next;
      }

      var nextPending = 0;
      final abort = CancelToken();

      if (cancelToken?.isCancelled ?? false) abort.cancel('canceled');
      if (pauseToken?.isPaused ?? false) abort.cancel('paused');

      // Attach cancellation/pause hooks that become inert once done.
      var finished = false;
      if (cancelToken != null && !cancelToken.isCancelled) {
        unawaited(
          cancelToken.whenCancel.then((_) {
            if (!finished && !abort.isCancelled) abort.cancel('canceled');
          }),
        );
      }
      if (pauseToken != null && !pauseToken.isPaused) {
        unawaited(
          pauseToken.whenPaused.then((_) {
            if (!finished && !abort.isCancelled) abort.cancel('paused');
          }),
        );
      }

      void emitProgress() {
        onProgress?.call(received, total);
        if (onDetailedProgress != null) {
          onDetailedProgress(
            DownloadProgress(
              receivedBytes: received,
              totalBytes: total,
              speedBytesPerSec: speed.update(received),
              activeConnections: activeWorkers,
            ),
          );
        }
        final now = DateTime.now();
        if (resumable && now.difference(lastMetaPersist) >= const Duration(seconds: 2)) {
          lastMetaPersist = now;
          unawaited(persistManifest());
        }
      }

      emitProgress();

      Future<void> worker() async {
        activeWorkers++;
        try {
          while (!abort.isCancelled && nextPending < pendingIndices.length) {
            final chunk = chunks[pendingIndices[nextPending++]];
            var attempt = 0;
            while (!chunk.isComplete) {
              if (abort.isCancelled) return;
              final buffer = BytesBuilder(copy: false);
              var bufferedBytes = 0;

              Future<void> flushBuffer() async {
                if (bufferedBytes == 0) return;
                final data = buffer.takeBytes();
                final pos = chunk.start + chunk.done;
                bufferedBytes = 0;
                await write(pos, data);
                chunk.done += data.length;
                received += data.length;
                emitProgress();
              }

              try {
                await _fetchChunk(url, chunk, headers, abort, useQueryRange, (bytes) async {
                  buffer.add(bytes);
                  bufferedBytes += bytes.length;
                  if (bufferedBytes >= writeBufferSize) {
                    await flushBuffer();
                  }
                });
                await flushBuffer();
                break;
              } on DioException catch (e) {
                await flushBuffer();
                if (e.type == DioExceptionType.cancel || abort.isCancelled) return;
                if (_isPermanentHttpError(e.response?.statusCode)) rethrow;
                if (++attempt > maxRetries) rethrow;
              } on HttpException {
                await flushBuffer();
                if (abort.isCancelled) return;
                if (++attempt > maxRetries) rethrow;
              } on SocketException {
                await flushBuffer();
                if (abort.isCancelled) return;
                if (++attempt > maxRetries) rethrow;
              } catch (_) {
                await flushBuffer();
                rethrow;
              }
              await _backoffDelay(attempt, abort);
            }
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
        }
      }

      await Future.wait(List.generate(workers, (_) => guarded()));
      finished = true;
      await writeLock;
      await raf.flush();

      if (pauseToken?.isPaused ?? false) {
        await persistManifest();
      }
    } finally {
      await raf.close();
    }

    if (pauseToken?.isPaused ?? false) {
      throw const DownloadPausedException();
    }
    if (cancelToken?.isCancelled ?? false) {
      await _deleteQuiet(metaPath);
      throw DioException.requestCancelled(requestOptions: RequestOptions(path: url), reason: 'canceled');
    }
    if (failure != null) {
      await persistManifest();
      Error.throwWithStackTrace(failure!, failureStack!);
    }

    final written = await file.length();
    if (written != total) {
      await persistManifest();
      throw HttpException('Download incomplete: got $written of $total bytes.');
    }
    await _deleteQuiet(metaPath);
    onProgress?.call(total, total);
    onDetailedProgress?.call(
      DownloadProgress(
        receivedBytes: total,
        totalBytes: total,
        speedBytesPerSec: speed.currentSpeed,
        activeConnections: 0,
      ),
    );
    return written;
  }

  Future<void> _fetchChunk(
    String url,
    _Chunk chunk,
    Map<String, String> headers,
    CancelToken cancelToken,
    bool useQueryRange,
    Future<void> Function(Uint8List bytes) onData,
  ) async {
    final from = chunk.start + chunk.done;
    if (from > chunk.end) return;

    final String requestUrl;
    final Map<String, String> reqHeaders;
    if (useQueryRange) {
      final parsed = Uri.parse(url);
      final qp = Map<String, String>.from(parsed.queryParameters);
      qp['range'] = '$from-${chunk.end}';
      requestUrl = parsed.replace(queryParameters: qp).toString();
      reqHeaders = {...headers, 'Accept-Encoding': 'identity'};
    } else {
      requestUrl = url;
      reqHeaders = {...headers, 'Range': 'bytes=$from-${chunk.end}', 'Accept-Encoding': 'identity'};
    }

    final response = await _dio.get<ResponseBody>(
      requestUrl,
      cancelToken: cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        followRedirects: true,
        maxRedirects: 8,
        validateStatus: (s) => s != null && s < 400,
        headers: reqHeaders,
      ),
    );
    if (!useQueryRange && response.statusCode != 206) {
      await _drain(response.data);
      throw _RangeIgnored();
    }
    final want = chunk.end - from + 1;
    var got = 0;
    await for (final bytes in response.data!.stream) {
      if (cancelToken.isCancelled) break;
      final take = min(bytes.length, want - got);
      if (take <= 0) break;
      await onData(take == bytes.length ? bytes : Uint8List.sublistView(bytes, 0, take));
      got += take;
      if (got >= want) break;
    }
    if (cancelToken.isCancelled) return;
    if (got < want) throw HttpException('Connection closed early ($got of $want bytes).');
  }

  static bool _usesQueryRange(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    return host.endsWith('googlevideo.com') && uri.queryParameters['c'] != 'ANDROID';
  }

  static int? _clenFromUrl(String url) {
    final raw = Uri.tryParse(url)?.queryParameters['clen'];
    return raw == null ? null : int.tryParse(raw);
  }

  Future<int> _single(
    String url,
    String savePath,
    Map<String, String> headers, {
    required CancelToken? cancelToken,
    required PauseToken? pauseToken,
    required void Function(int, int)? onProgress,
    required void Function(DownloadProgress)? onDetailedProgress,
  }) async {
    var attempt = 0;
    while (true) {
      if (pauseToken?.isPaused ?? false) throw const DownloadPausedException();
      try {
        final response = await _dio.get<ResponseBody>(
          url,
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.stream,
            followRedirects: true,
            maxRedirects: 10,
            validateStatus: (s) => s != null && s < 400,
            headers: headers,
          ),
        );
        final length = int.tryParse(response.headers.value(Headers.contentLengthHeader) ?? '') ?? 0;
        return await _writeStream(
          response.data!.stream,
          savePath,
          length,
          cancelToken: cancelToken,
          pauseToken: pauseToken,
          onProgress: onProgress,
          onDetailedProgress: onDetailedProgress,
        );
      } on DownloadPausedException {
        rethrow;
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) rethrow;
        if (_isPermanentHttpError(e.response?.statusCode) || ++attempt > maxRetries) rethrow;
      } on SocketException {
        if (++attempt > maxRetries) rethrow;
      } on HttpException {
        if (++attempt > maxRetries) rethrow;
      }
      await _backoffDelay(attempt, cancelToken);
    }
  }

  Future<int> _writeStream(
    Stream<Uint8List> stream,
    String savePath,
    int total, {
    required CancelToken? cancelToken,
    required PauseToken? pauseToken,
    required void Function(int, int)? onProgress,
    required void Function(DownloadProgress)? onDetailedProgress,
  }) async {
    final file = File(savePath);
    await file.parent.create(recursive: true);
    final sink = file.openWrite();
    final speed = _SpeedTracker();
    var received = 0;
    try {
      await for (final bytes in stream) {
        if (pauseToken?.isPaused ?? false) {
          throw const DownloadPausedException();
        }
        if (cancelToken?.isCancelled ?? false) {
          throw DioException.requestCancelled(requestOptions: RequestOptions(path: savePath), reason: 'canceled');
        }
        sink.add(bytes);
        received += bytes.length;
        onProgress?.call(received, total);
        onDetailedProgress?.call(
          DownloadProgress(
            receivedBytes: received,
            totalBytes: total,
            speedBytesPerSec: speed.update(received),
            activeConnections: 1,
          ),
        );
      }
    } finally {
      await sink.flush();
      await sink.close();
    }
    if (total > 0 && received < total) {
      throw HttpException('Download incomplete: got $received of $total bytes.');
    }
    return received;
  }

  Future<List<_Chunk>?> _loadManifest(
    String metaPath,
    int expectedTotal,
    String? etag,
    String? lastModified,
  ) async {
    try {
      final f = File(metaPath);
      if (!await f.exists()) return null;
      final map = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      if (map['total'] != expectedTotal) return null;
      final savedEtag = map['etag'] as String?;
      final savedMod = map['lastModified'] as String?;
      if (savedEtag != null && etag != null && savedEtag != etag) return null;
      if (savedMod != null && lastModified != null && savedMod != lastModified) return null;

      final rawChunks = map['chunks'] as List<dynamic>?;
      if (rawChunks == null || rawChunks.isEmpty) return null;
      final chunks = <_Chunk>[];
      for (final entry in rawChunks) {
        if (entry is! List || entry.length != 3) return null;
        final start = (entry[0] as num).toInt();
        final end = (entry[1] as num).toInt();
        final done = (entry[2] as num).toInt();
        final len = end - start + 1;
        if (start < 0 || end < start || done < 0 || done > len) return null;
        chunks.add(_Chunk(start, end)..done = done);
      }
      return chunks;
    } catch (_) {
      return null;
    }
  }

  bool _isPermanentHttpError(int? status) =>
      status == 400 || status == 401 || status == 403 || status == 404 || status == 410 || status == 416;

  Future<void> _backoffDelay(int attempt, CancelToken? cancelToken) async {
    final jitter = Random().nextInt(250);
    final ms = min(8000, 350 * attempt * attempt + jitter);
    final end = DateTime.now().add(Duration(milliseconds: ms));
    while (DateTime.now().isBefore(end)) {
      if (cancelToken?.isCancelled ?? false) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<void> _drain(ResponseBody? body) async {
    if (body == null) return;
    try {
      await body.stream.listen(null).cancel();
    } catch (_) {}
  }

  Future<void> _deleteQuiet(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  static int? _totalFromContentRange(String? value) {
    final m = RegExp(r'/(\d+)\s*$').firstMatch(value ?? '');
    return m == null ? null : int.tryParse(m.group(1)!);
  }
}

class _SpeedTracker {
  _SpeedTracker({int initialBytes = 0})
    : _lastBytes = initialBytes,
      _lastAt = DateTime.now();

  int _lastBytes;
  DateTime _lastAt;
  double _emaSpeed = 0;

  double get currentSpeed => _emaSpeed;

  double update(int totalReceived) {
    final now = DateTime.now();
    final elapsedMs = now.difference(_lastAt).inMilliseconds;
    if (elapsedMs < 350) return _emaSpeed;
    final delta = totalReceived - _lastBytes;
    if (delta >= 0) {
      final instant = delta / (elapsedMs / 1000.0);
      _emaSpeed = _emaSpeed == 0 ? instant : (_emaSpeed * 0.72 + instant * 0.28);
    }
    _lastBytes = totalReceived;
    _lastAt = now;
    return _emaSpeed;
  }
}

class _Chunk {
  _Chunk(this.start, this.end);
  final int start;
  final int end;
  int done = 0;

  bool get isComplete => done >= (end - start + 1);
}

class _RangeIgnored implements Exception {}
