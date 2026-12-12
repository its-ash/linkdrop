import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'extracted_media.dart';

const _youtubeHosts = {'youtube.com', 'youtu.be', 'youtube-nocookie.com'};

bool isYouTubeUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return _youtubeHosts.any((h) => host == h || host.endsWith('.$h'));
}

String? parseYouTubeVideoId(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !isYouTubeUrl(url)) return null;
  final host = uri.host.toLowerCase();
  if (host == 'youtu.be' || host.endsWith('.youtu.be')) {
    final seg = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    return seg.isNotEmpty && _validId(seg.first) ? seg.first : null;
  }
  final v = uri.queryParameters['v'];
  if (v != null && _validId(v)) return v;
  final seg = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (seg.length >= 2 && const {'shorts', 'embed', 'live', 'v'}.contains(seg.first)) {
    return _validId(seg[1]) ? seg[1] : null;
  }
  return null;
}

bool _validId(String s) => RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(s);

/// Extracts YouTube, YouTube Shorts, and YouTube Music streams using multiple
/// InnerTube client profiles for resilience, exposing HD/4K adaptive video+audio
/// pairs (muxed losslessly on Android via MediaMuxer), progressive MP4s, HLS
/// streams, and audio-only M4A/Opus tracks.
class YouTubeExtractor extends MediaExtractor {
  YouTubeExtractor({this.allowMuxedAdaptive = true});

  final bool allowMuxedAdaptive;

  @override
  String get platformName => 'YouTube';

  @override
  bool canHandle(Uri uri) => isYouTubeUrl(uri.toString());

  @override
  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    final videoId = parseYouTubeVideoId(url);
    if (videoId == null) {
      throw MediaExtractException('Could not find a YouTube video ID in this link.');
    }

    final yt = YoutubeExplode();
    try {
      if (cancelToken?.isCancelled ?? false) {
        throw DioException.requestCancelled(requestOptions: RequestOptions(path: url), reason: 'canceled');
      }

      final videoFuture = yt.videos.get(videoId);
      final manifest = await _fetchManifestResilient(yt, videoId, cancelToken);
      final video = await videoFuture;

      if (cancelToken?.isCancelled ?? false) {
        throw DioException.requestCancelled(requestOptions: RequestOptions(path: url), reason: 'canceled');
      }

      final variants = _buildVariants(manifest, allowMux: allowMuxedAdaptive && Platform.isAndroid);
      if (variants.isEmpty) {
        throw MediaExtractException('No playable streams were returned for this YouTube video.');
      }

      final baseTitle = sanitizeFileName(video.title, fallback: 'youtube_$videoId');
      return ExtractedMedia(
        title: video.title,
        author: video.author,
        thumbnailUrl: video.thumbnails.highResUrl,
        duration: video.duration,
        platform: 'YouTube',
        sourceUrl: 'https://www.youtube.com/watch?v=$videoId',
        items: [
          MediaItem(
            suggestedFileName: baseTitle,
            thumbnailUrl: video.thumbnails.highResUrl,
            variants: variants,
          ),
        ],
      );
    } on DioException {
      rethrow;
    } on MediaExtractException {
      rethrow;
    } on VideoUnavailableException {
      throw MediaExtractException('This YouTube video is private, deleted, or unavailable.');
    } on VideoUnplayableException catch (e) {
      throw MediaExtractException('This YouTube video cannot be downloaded: ${e.message}');
    } catch (e) {
      throw MediaExtractException('Could not extract YouTube streams: $e');
    } finally {
      yt.close();
    }
  }

  Future<StreamManifest> _fetchManifestResilient(
    YoutubeExplode yt,
    String videoId,
    CancelToken? cancelToken,
  ) async {
    final clientBatches = <List<YoutubeApiClient>>[
      [YoutubeApiClient.androidVr],
      [YoutubeApiClient.androidSdkless],
      [YoutubeApiClient.tv],
      [YoutubeApiClient.safari],
      [YoutubeApiClient.mweb],
    ];

    Object? lastError;
    for (final batch in clientBatches) {
      if (cancelToken?.isCancelled ?? false) {
        throw DioException.requestCancelled(requestOptions: RequestOptions(path: videoId), reason: 'canceled');
      }
      try {
        final manifest = await yt.videos.streamsClient
            .getManifest(videoId, ytClients: batch, requireWatchPage: false)
            .timeout(const Duration(seconds: 15));
        if (manifest.streams.isNotEmpty) return manifest;
      } catch (e) {
        lastError = e;
      }
    }

    // Last try with default watch-page strategy.
    try {
      return await yt.videos.streamsClient.getManifest(videoId).timeout(const Duration(seconds: 20));
    } catch (e) {
      throw lastError ?? e;
    }
  }

  List<MediaVariant> _buildVariants(StreamManifest manifest, {required bool allowMux}) {
    final audioStreams = manifest.audioOnly.toList()
      ..sort((a, b) => b.bitrate.bitsPerSecond.compareTo(a.bitrate.bitsPerSecond));

    final bestMp4Audio = audioStreams.where((a) => a.container == StreamContainer.mp4).firstOrNull;
    final bestWebmAudio = audioStreams.where((a) => a.container == StreamContainer.webM).firstOrNull;
    final bestAudio = bestMp4Audio ?? bestWebmAudio ?? audioStreams.firstOrNull;

    final byHeight = <int, MediaVariant>{};

    // 1. Progressive muxed streams (single-file download, always playable).
    final muxed = manifest.muxed.toList()
      ..sort((a, b) => b.videoResolution.height.compareTo(a.videoResolution.height));
    for (final s in muxed) {
      final h = s.videoResolution.height;
      if (h <= 0) continue;
      final isHls = s is HlsMuxedStreamInfo;
      final ext = isHls ? 'mp4' : s.container.name;
      final mime = isHls ? 'video/mp4' : s.codec.mimeType;
      byHeight.putIfAbsent(
        h,
        () => MediaVariant(
          id: 'yt_mux_${s.tag}',
          label: '${h}p · ${ext.toUpperCase()}',
          url: s.url.toString(),
          extension: ext,
          mimeType: mime,
          width: s.videoResolution.width,
          height: h,
          bitrate: s.bitrate.bitsPerSecond,
          fileSizeBytes: isHls ? null : s.size.totalBytes,
          isHls: isHls,
          headers: const {'User-Agent': kDesktopUserAgent},
          maxConnections: 4,
        ),
      );
    }

    // 2. Adaptive high-res video streams paired with compatible audio for native muxing.
    if (allowMux && bestAudio != null) {
      final videoOnly = manifest.videoOnly.toList()
        ..sort((a, b) {
          final hc = b.videoResolution.height.compareTo(a.videoResolution.height);
          if (hc != 0) return hc;
          // Prefer H.264 (avc1) MP4 first for universal Android Gallery & MediaMuxer compatibility,
          // then other MP4 (av01/hev1) for 2K/4K, then WebM.
          int codecRank(VideoOnlyStreamInfo s) {
            final c = s.videoCodec.toLowerCase();
            if (s.container == StreamContainer.mp4 && c.startsWith('avc1')) return 3;
            if (s.container == StreamContainer.mp4) return 2;
            return 1;
          }
          final cr = codecRank(b).compareTo(codecRank(a));
          if (cr != 0) return cr;
          return b.bitrate.bitsPerSecond.compareTo(a.bitrate.bitsPerSecond);
        });

      for (final v in videoOnly) {
        if (v is HlsVideoStreamInfo) continue;
        final h = v.videoResolution.height;
        if (h <= 0 || byHeight.containsKey(h)) continue;

        final isMp4 = v.container == StreamContainer.mp4;
        final matchedAudio = isMp4 ? (bestMp4Audio ?? bestAudio) : (bestWebmAudio ?? bestAudio);
        // Only pair container-compatible tracks so Android MediaMuxer stays lossless.
        if (isMp4 && matchedAudio.container != StreamContainer.mp4) continue;
        if (!isMp4 && matchedAudio.container != StreamContainer.webM) continue;

        final ext = isMp4 ? 'mp4' : 'webm';
        final mime = isMp4 ? 'video/mp4' : 'video/webm';
        final qualityTag = h >= 2160
            ? '4K ${h}p'
            : h >= 1440
            ? '2K ${h}p'
            : h >= 720
            ? '${h}p HD'
            : '${h}p';
        final totalBytes = v.size.totalBytes + matchedAudio.size.totalBytes;

        byHeight[h] = MediaVariant(
          id: 'yt_adp_${v.tag}_${matchedAudio.tag}',
          label: '$qualityTag · ${ext.toUpperCase()}',
          url: v.url.toString(),
          audioUrl: matchedAudio.url.toString(),
          extension: ext,
          mimeType: mime,
          width: v.videoResolution.width,
          height: h,
          bitrate: v.bitrate.bitsPerSecond + matchedAudio.bitrate.bitsPerSecond,
          fileSizeBytes: totalBytes > 0 ? totalBytes : null,
          headers: const {'User-Agent': kDesktopUserAgent},
          audioHeaders: const {'User-Agent': kDesktopUserAgent},
          maxConnections: 4,
        );
      }
    }

    final result = byHeight.values.toList()..sort((a, b) => (b.height ?? 0).compareTo(a.height ?? 0));

    // 3. Audio-only tracks (best M4A and best Opus/WebM if distinct).
    if (bestMp4Audio != null) {
      final kbps = (bestMp4Audio.bitrate.bitsPerSecond / 1000).round();
      result.add(
        MediaVariant(
          id: 'yt_aud_${bestMp4Audio.tag}',
          label: 'Audio · M4A (${kbps}k)',
          url: bestMp4Audio.url.toString(),
          extension: 'm4a',
          mimeType: 'audio/mp4',
          bitrate: bestMp4Audio.bitrate.bitsPerSecond,
          fileSizeBytes: bestMp4Audio.size.totalBytes,
          isAudioOnly: true,
          headers: const {'User-Agent': kDesktopUserAgent},
          maxConnections: 4,
        ),
      );
    } else if (bestAudio != null) {
      final kbps = (bestAudio.bitrate.bitsPerSecond / 1000).round();
      final ext = bestAudio.container == StreamContainer.mp4 ? 'm4a' : 'webm';
      result.add(
        MediaVariant(
          id: 'yt_aud_${bestAudio.tag}',
          label: 'Audio · ${ext.toUpperCase()} (${kbps}k)',
          url: bestAudio.url.toString(),
          extension: ext,
          mimeType: bestAudio.codec.mimeType,
          bitrate: bestAudio.bitrate.bitsPerSecond,
          fileSizeBytes: bestAudio.size.totalBytes,
          isAudioOnly: true,
          headers: const {'User-Agent': kDesktopUserAgent},
          maxConnections: 4,
        ),
      );
    }

    return result;
  }
}
