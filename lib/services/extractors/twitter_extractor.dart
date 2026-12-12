import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart';

import 'extracted_media.dart';

const _twitterHosts = {'x.com', 'twitter.com', 'fxtwitter.com', 'vxtwitter.com', 'fixupx.com', 't.co'};

bool isTwitterUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return _twitterHosts.any((h) => host == h || host.endsWith('.$h'));
}

String? parseTweetId(String url) =>
    RegExp(r'/(?:status|statuses)/(\d+)').firstMatch(url)?.group(1);

/// Extracts videos, GIFs, and images from X / Twitter posts (including
/// multi-media tweets and resolution variants) using FxTwitter, VxTwitter,
/// X's Syndication API, and a native WebView sniffer fallback.
class TwitterExtractor extends MediaExtractor {
  TwitterExtractor(this._dio);

  final Dio _dio;

  @override
  String get platformName => 'X';

  @override
  bool canHandle(Uri uri) => isTwitterUrl(uri.toString());

  @override
  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    var resolvedUrl = url;
    var tweetId = parseTweetId(url);

    // Resolve t.co short links.
    if (tweetId == null) {
      try {
        final r = await _dio.get<String>(
          url,
          cancelToken: cancelToken,
          options: Options(
            followRedirects: true,
            maxRedirects: 8,
            validateStatus: (_) => true,
            responseType: ResponseType.plain,
            headers: const {'User-Agent': kDesktopUserAgent},
          ),
        );
        resolvedUrl = r.realUri.toString();
        tweetId = parseTweetId(resolvedUrl);
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) rethrow;
      }
    }

    if (tweetId == null) {
      throw MediaExtractException('Could not find a tweet/post ID in this X link.');
    }

    // 1. FxTwitter public JSON API.
    final fx = await _fromFxTwitter(tweetId, resolvedUrl, cancelToken);
    if (fx != null) return fx;

    // 2. VxTwitter public JSON API.
    final vx = await _fromVxTwitter(tweetId, resolvedUrl, cancelToken);
    if (vx != null) return vx;

    // 3. Official public Syndication endpoint.
    final synd = await _fromSyndication(tweetId, resolvedUrl, cancelToken);
    if (synd != null) return synd;

    // 4. Native WebView MediaSniffer fallback.
    if (sniff != null && !(cancelToken?.isCancelled ?? false)) {
      final sniffed = await sniff(Uri.parse(resolvedUrl), kDesktopUserAgent, cancelToken: cancelToken);
      if (sniffed != null && !sniffed.cancelled && sniffed.media.isNotEmpty) {
        final variants = <MediaVariant>[];
        var i = 0;
        for (final m in sniffed.media) {
          if (m.kind == 'video' || m.kind == 'hls') {
            i++;
            variants.add(
              MediaVariant(
                id: 'x_sniff_$i',
                label: m.kind == 'hls' ? 'Video · HLS' : 'Video · MP4',
                url: m.url,
                extension: 'mp4',
                mimeType: 'video/mp4',
                isHls: m.kind == 'hls',
                headers: m.headers,
              ),
            );
          }
        }
        if (variants.isNotEmpty) {
          return ExtractedMedia(
            title: sniffed.title.isNotEmpty ? sniffed.title : 'X Post $tweetId',
            platform: 'X',
            sourceUrl: resolvedUrl,
            items: [MediaItem(suggestedFileName: 'x_$tweetId', variants: variants)],
          );
        }
      }
    }

    throw MediaExtractException(
      'Could not find downloadable media in this X post. It may be private, deleted, or text-only.',
    );
  }

  Future<ExtractedMedia?> _fromFxTwitter(String tweetId, String sourceUrl, CancelToken? cancelToken) async {
    try {
      final resp = await _dio.get<String>(
        'https://api.fxtwitter.com/status/$tweetId',
        cancelToken: cancelToken,
        options: Options(
          validateStatus: (_) => true,
          responseType: ResponseType.plain,
          headers: const {'User-Agent': kDesktopUserAgent, 'Accept': 'application/json'},
        ),
      );
      if (resp.statusCode != 200 || resp.data == null) return null;
      final json = jsonDecode(resp.data!) as Map<String, dynamic>;
      return parseFxTwitterJson(json, tweetId, sourceUrl);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<ExtractedMedia?> _fromVxTwitter(String tweetId, String sourceUrl, CancelToken? cancelToken) async {
    try {
      final resp = await _dio.get<String>(
        'https://api.vxtwitter.com/Twitter/status/$tweetId',
        cancelToken: cancelToken,
        options: Options(
          validateStatus: (_) => true,
          responseType: ResponseType.plain,
          headers: const {'User-Agent': kDesktopUserAgent, 'Accept': 'application/json'},
        ),
      );
      if (resp.statusCode != 200 || resp.data == null) return null;
      final json = jsonDecode(resp.data!) as Map<String, dynamic>;
      final extended = json['media_extended'] as List<dynamic>? ?? const [];
      if (extended.isEmpty) return null;

      final text = (json['text'] as String? ?? '').trim();
      final author = json['user_screen_name']?.toString();
      final title = text.isNotEmpty ? _firstLine(text) : 'X Post $tweetId';
      final items = <MediaItem>[];

      for (var i = 0; i < extended.length; i++) {
        final m = extended[i];
        if (m is! Map) continue;
        final url = m['url']?.toString() ?? '';
        if (!url.startsWith('http')) continue;
        final type = m['type']?.toString() ?? 'image';
        final isVideo = type == 'video' || type == 'gif';
        final thumb = m['thumbnail_url']?.toString();
        final size = m['size'] as Map?;
        final w = (size?['width'] as num?)?.toInt();
        final h = (size?['height'] as num?)?.toInt();
        items.add(
          MediaItem(
            label: extended.length > 1 ? 'Media ${i + 1}' : null,
            suggestedFileName: sanitizeFileName(
              extended.length > 1 ? 'x_${tweetId}_${i + 1}' : 'x_$tweetId',
            ),
            thumbnailUrl: thumb ?? (isVideo ? null : url),
            variants: [
              MediaVariant(
                id: 'vx_$i',
                label: isVideo ? (h != null && h > 0 ? '${h}p · MP4' : 'Video · MP4') : 'Photo · JPG',
                url: url,
                extension: isVideo ? 'mp4' : 'jpg',
                mimeType: isVideo ? 'video/mp4' : 'image/jpeg',
                width: w,
                height: h,
                headers: const {'User-Agent': kDesktopUserAgent},
              ),
            ],
          ),
        );
      }

      if (items.isEmpty) return null;
      return ExtractedMedia(
        title: title,
        author: author != null ? '@$author' : null,
        thumbnailUrl: items.first.thumbnailUrl,
        platform: 'X',
        sourceUrl: sourceUrl,
        items: items,
      );
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<ExtractedMedia?> _fromSyndication(String tweetId, String sourceUrl, CancelToken? cancelToken) async {
    try {
      final token = twitterSyndicationToken(tweetId);
      final resp = await _dio.get<String>(
        'https://cdn.syndication.twimg.com/tweet-result?id=$tweetId&lang=en&token=$token',
        cancelToken: cancelToken,
        options: Options(
          validateStatus: (_) => true,
          responseType: ResponseType.plain,
          headers: const {'User-Agent': kDesktopUserAgent, 'Accept': 'application/json'},
        ),
      );
      if (resp.statusCode != 200 || resp.data == null) return null;
      final json = jsonDecode(resp.data!) as Map<String, dynamic>;
      return parseSyndicationTweetJson(json, tweetId, sourceUrl);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
      return null;
    } catch (_) {
      return null;
    }
  }
}

/// Official syndication widget token formula.
String twitterSyndicationToken(String tweetId) {
  final idNum = double.tryParse(tweetId) ?? 0;
  final val = (idNum / 1e15) * pi;
  return _toBase36(val).replaceAll(RegExp(r'(0+|\.)'), '');
}

String _toBase36(double value) {
  const digits = '0123456789abcdefghijklmnopqrstuvwxyz';
  final intPart = value.truncate();
  var frac = value - intPart;
  final buf = StringBuffer(intPart.toRadixString(36));
  if (frac > 0) {
    buf.write('.');
    for (var i = 0; i < 10 && frac > 0; i++) {
      frac *= 36;
      final d = frac.truncate().clamp(0, 35);
      buf.write(digits[d]);
      frac -= d;
    }
  }
  return buf.toString();
}

/// Pure parser for FxTwitter API payloads (unit-tested).
ExtractedMedia? parseFxTwitterJson(Map<String, dynamic> json, String tweetId, String sourceUrl) {
  final tweet = json['tweet'] as Map<String, dynamic>?;
  if (tweet == null) return null;
  final media = tweet['media'] as Map<String, dynamic>?;
  if (media == null) return null;

  final author = (tweet['author'] as Map?)?['screen_name']?.toString();
  final text = (tweet['text'] as String? ?? '').trim();
  final title = text.isNotEmpty ? _firstLine(text) : 'X Post $tweetId';
  final items = <MediaItem>[];

  final videos = media['videos'] as List<dynamic>? ?? const [];
  for (var i = 0; i < videos.length; i++) {
    final v = videos[i];
    if (v is! Map) continue;
    final variants = <MediaVariant>[];
    final seen = <String>{};
    final rawVariants = v['variants'] as List<dynamic>? ?? const [];
    final mp4s = rawVariants
        .whereType<Map>()
        .where((e) => (e['content_type']?.toString() ?? '').contains('mp4') && (e['url']?.toString().startsWith('http') ?? false))
        .toList()
      ..sort((a, b) => ((b['bitrate'] as num?) ?? 0).compareTo((a['bitrate'] as num?) ?? 0));

    for (final rv in mp4s) {
      final vUrl = rv['url'].toString();
      if (!seen.add(vUrl)) continue;
      final br = (rv['bitrate'] as num?)?.toInt();
      final resMatch = RegExp(r'/(\d+)x(\d+)/').firstMatch(vUrl);
      final w = resMatch != null ? int.tryParse(resMatch.group(1)!) : (v['width'] as num?)?.toInt();
      final h = resMatch != null ? int.tryParse(resMatch.group(2)!) : (v['height'] as num?)?.toInt();
      final label = h != null && h > 0
          ? '${h}p · MP4'
          : br != null && br > 0
          ? '${(br / 1000).round()}kbps · MP4'
          : 'Video · MP4';
      variants.add(
        MediaVariant(
          id: 'fx_v_${i}_${variants.length}',
          label: label,
          url: vUrl,
          extension: 'mp4',
          mimeType: 'video/mp4',
          width: w,
          height: h,
          bitrate: br,
          headers: const {'User-Agent': kDesktopUserAgent},
        ),
      );
    }

    final mainUrl = v['url']?.toString();
    if (mainUrl != null && mainUrl.startsWith('http') && seen.add(mainUrl)) {
      final h = (v['height'] as num?)?.toInt();
      final w = (v['width'] as num?)?.toInt();
      variants.insert(
        0,
        MediaVariant(
          id: 'fx_v_main_$i',
          label: h != null && h > 0 ? '${h}p · MP4' : 'Best · MP4',
          url: mainUrl,
          extension: 'mp4',
          mimeType: 'video/mp4',
          width: w,
          height: h,
          headers: const {'User-Agent': kDesktopUserAgent},
        ),
      );
    }

    if (variants.isNotEmpty) {
      items.add(
        MediaItem(
          thumbnailUrl: v['thumbnail_url']?.toString(),
          variants: variants,
        ),
      );
    }
  }

  final photos = media['photos'] as List<dynamic>? ?? const [];
  for (var i = 0; i < photos.length; i++) {
    final p = photos[i];
    if (p is! Map) continue;
    final pUrl = p['url']?.toString() ?? '';
    if (!pUrl.startsWith('http')) continue;
    final w = (p['width'] as num?)?.toInt();
    final h = (p['height'] as num?)?.toInt();
    items.add(
      MediaItem(
        thumbnailUrl: pUrl,
        variants: [
          MediaVariant(
            id: 'fx_p_$i',
            label: w != null && h != null ? '$w×$h · JPG' : 'Photo · JPG',
            url: pUrl,
            extension: 'jpg',
            mimeType: 'image/jpeg',
            width: w,
            height: h,
            headers: const {'User-Agent': kDesktopUserAgent},
          ),
        ],
      ),
    );
  }

  if (items.isEmpty) return null;
  final labeled = [
    for (var i = 0; i < items.length; i++)
      MediaItem(
        label: items.length > 1 ? 'Item ${i + 1}' : null,
        suggestedFileName: sanitizeFileName(
          items.length > 1 ? 'x_${tweetId}_${i + 1}' : 'x_$tweetId',
        ),
        thumbnailUrl: items[i].thumbnailUrl,
        variants: items[i].variants,
      ),
  ];

  return ExtractedMedia(
    title: title,
    author: author != null ? '@$author' : null,
    thumbnailUrl: labeled.first.thumbnailUrl,
    platform: 'X',
    sourceUrl: sourceUrl,
    items: labeled,
  );
}

/// Pure parser for X Syndication API payloads (unit-tested).
ExtractedMedia? parseSyndicationTweetJson(Map<String, dynamic> json, String tweetId, String sourceUrl) {
  final details = json['mediaDetails'] as List<dynamic>? ?? const [];
  if (details.isEmpty) return null;

  final text = (json['text'] as String? ?? '').trim();
  final author = (json['user'] as Map?)?['screen_name']?.toString();
  final title = text.isNotEmpty ? _firstLine(text) : 'X Post $tweetId';
  final items = <MediaItem>[];

  for (var i = 0; i < details.length; i++) {
    final m = details[i];
    if (m is! Map) continue;
    final type = m['type']?.toString();
    final thumb = m['media_url_https']?.toString();
    if (type == 'video' || type == 'animated_gif') {
      final rawVariants = (m['video_info'] as Map?)?['variants'] as List<dynamic>? ?? const [];
      final mp4s = rawVariants
          .whereType<Map>()
          .where((v) => v['content_type'] == 'video/mp4' && (v['url']?.toString().startsWith('http') ?? false))
          .toList()
        ..sort((a, b) => ((b['bitrate'] as num?) ?? 0).compareTo((a['bitrate'] as num?) ?? 0));
      if (mp4s.isEmpty) continue;
      final variants = <MediaVariant>[];
      for (final rv in mp4s) {
        final vUrl = rv['url'].toString();
        final br = (rv['bitrate'] as num?)?.toInt();
        final resMatch = RegExp(r'/(\d+)x(\d+)/').firstMatch(vUrl);
        final w = resMatch != null ? int.tryParse(resMatch.group(1)!) : null;
        final h = resMatch != null ? int.tryParse(resMatch.group(2)!) : null;
        variants.add(
          MediaVariant(
            id: 'synd_v_${i}_${variants.length}',
            label: h != null && h > 0 ? '${h}p · MP4' : 'Video · MP4',
            url: vUrl,
            extension: 'mp4',
            mimeType: 'video/mp4',
            width: w,
            height: h,
            bitrate: br,
            headers: const {'User-Agent': kDesktopUserAgent},
          ),
        );
      }
      items.add(MediaItem(thumbnailUrl: thumb, variants: variants));
    } else if (thumb != null && thumb.startsWith('http')) {
      items.add(
        MediaItem(
          thumbnailUrl: thumb,
          variants: [
            MediaVariant(
              id: 'synd_p_$i',
              label: 'Photo · JPG',
              url: '$thumb?name=orig',
              extension: 'jpg',
              mimeType: 'image/jpeg',
              headers: const {'User-Agent': kDesktopUserAgent},
            ),
          ],
        ),
      );
    }
  }

  if (items.isEmpty) return null;
  return ExtractedMedia(
    title: title,
    author: author != null ? '@$author' : null,
    thumbnailUrl: items.first.thumbnailUrl,
    platform: 'X',
    sourceUrl: sourceUrl,
    items: [
      for (var i = 0; i < items.length; i++)
        MediaItem(
          label: items.length > 1 ? 'Item ${i + 1}' : null,
          suggestedFileName: sanitizeFileName(items.length > 1 ? 'x_${tweetId}_${i + 1}' : 'x_$tweetId'),
          thumbnailUrl: items[i].thumbnailUrl,
          variants: items[i].variants,
        ),
    ],
  );
}

String _firstLine(String text) {
  final cleaned = text.replaceAll(RegExp(r'https?://\S+'), '').trim();
  if (cleaned.isEmpty) return 'X Post';
  final line = cleaned.split('\n').first.trim();
  return line.length > 72 ? '${line.substring(0, 72)}…' : line;
}
