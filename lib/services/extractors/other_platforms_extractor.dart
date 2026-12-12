import 'dart:convert';
import 'dart:isolate';

import 'package:dio/dio.dart';

import '../instagram_extractor.dart';
import 'extracted_media.dart';

// --- Pinterest ---------------------------------------------------------------

bool isPinterestUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return host == 'pin.it' || host.endsWith('.pin.it') || host.contains('pinterest.');
}

class PinterestExtractor extends MediaExtractor {
  PinterestExtractor(this._dio);

  final Dio _dio;

  @override
  String get platformName => 'Pinterest';

  @override
  bool canHandle(Uri uri) => isPinterestUrl(uri.toString());

  @override
  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    final resp = await _dio.get<String>(
      url,
      cancelToken: cancelToken,
      options: Options(
        followRedirects: true,
        maxRedirects: 10,
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: const {'User-Agent': kDesktopUserAgent, 'Accept': 'text/html,*/*'},
      ),
    );
    final resolvedUrl = resp.realUri.toString();
    final html = resp.data ?? '';
    final parsed = await Isolate.run(() => parsePinterestHtml(html));
    if (parsed.variants.isEmpty) {
      throw MediaExtractException('Could not find a video or image in this Pinterest link.');
    }

    final title = parsed.title.isNotEmpty ? parsed.title : 'Pinterest Pin';
    return ExtractedMedia(
      title: title,
      thumbnailUrl: parsed.thumbnailUrl,
      platform: 'Pinterest',
      sourceUrl: resolvedUrl,
      items: [
        MediaItem(
          suggestedFileName: sanitizeFileName(title, fallback: 'pinterest_pin'),
          thumbnailUrl: parsed.thumbnailUrl,
          variants: parsed.variants,
        ),
      ],
    );
  }
}

class PinterestParsedMedia {
  const PinterestParsedMedia({this.title = '', this.thumbnailUrl, this.variants = const []});
  final String title;
  final String? thumbnailUrl;
  final List<MediaVariant> variants;
}

PinterestParsedMedia parsePinterestHtml(String html) {
  final title = RegExp(r'<meta[^>]+property="og:title"[^>]+content="([^"]+)"').firstMatch(html)?.group(1) ?? '';
  final thumb = RegExp(r'<meta[^>]+property="og:image"[^>]+content="([^"]+)"').firstMatch(html)?.group(1);

  final variants = <MediaVariant>[];
  final seen = <String>{};

  // Look for MP4 video_list entries in embedded JSON.
  for (final m in RegExp(r'"url"\s*:\s*"(https?:[^"]+\.(?:mp4|m3u8)[^"]*)"').allMatches(html)) {
    final u = unescapeJsonUrl(m.group(1)!);
    if (!seen.add(u)) continue;
    final isHls = u.contains('.m3u8');
    variants.add(
      MediaVariant(
        id: 'pin_v_${variants.length}',
        label: isHls ? 'Video · HLS' : 'Video · MP4',
        url: u,
        extension: 'mp4',
        mimeType: 'video/mp4',
        isHls: isHls,
        headers: const {'User-Agent': kDesktopUserAgent, 'Referer': 'https://www.pinterest.com/'},
      ),
    );
  }
  // Prefer direct MP4 over HLS.
  variants.sort((a, b) => (a.isHls ? 1 : 0).compareTo(b.isHls ? 1 : 0));

  // Fallback to original full-res image from i.pinimg.com/originals/.
  if (variants.isEmpty) {
    final orig = RegExp(r'https://i\.pinimg\.com/originals/[A-Za-z0-9/._-]+\.(?:jpg|jpeg|png|webp|gif)').firstMatch(html)?.group(0);
    final imgUrl = orig ?? (thumb != null ? unescapeHtmlEntities(thumb) : null);
    if (imgUrl != null && imgUrl.startsWith('http')) {
      final ext = RegExp(r'\.(jpg|jpeg|png|webp|gif)', caseSensitive: false).firstMatch(imgUrl)?.group(1)?.toLowerCase() ?? 'jpg';
      variants.add(
        MediaVariant(
          id: 'pin_img',
          label: 'Original · ${ext.toUpperCase()}',
          url: imgUrl,
          extension: ext,
          mimeType: 'image/${ext == 'jpg' ? 'jpeg' : ext}',
          headers: const {'User-Agent': kDesktopUserAgent},
        ),
      );
    }
  }

  return PinterestParsedMedia(
    title: unescapeHtmlEntities(title).trim(),
    thumbnailUrl: thumb != null ? unescapeHtmlEntities(thumb) : null,
    variants: variants,
  );
}

// --- Vimeo -------------------------------------------------------------------

bool isVimeoUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return host == 'vimeo.com' || host.endsWith('.vimeo.com');
}

class VimeoExtractor extends MediaExtractor {
  VimeoExtractor(this._dio);

  final Dio _dio;

  @override
  String get platformName => 'Vimeo';

  @override
  bool canHandle(Uri uri) => isVimeoUrl(uri.toString());

  @override
  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    final id = RegExp(r'vimeo\.com/(?:video/|channels/[^/]+/|groups/[^/]+/videos/|ondemand/[^/]+/)?(\d+)').firstMatch(url)?.group(1);
    if (id == null) throw MediaExtractException('Could not find a Vimeo video ID in this link.');

    final resp = await _dio.get<String>(
      'https://player.vimeo.com/video/$id/config',
      cancelToken: cancelToken,
      options: Options(
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: const {'User-Agent': kDesktopUserAgent, 'Referer': 'https://vimeo.com/'},
      ),
    );
    if (resp.statusCode != 200 || resp.data == null) {
      throw MediaExtractException('Could not load Vimeo video config (HTTP ${resp.statusCode ?? 'error'}).');
    }

    final json = jsonDecode(resp.data!) as Map<String, dynamic>;
    final video = json['video'] as Map<String, dynamic>?;
    final title = (video?['title'] as String? ?? 'Vimeo $id').trim();
    final author = (video?['owner'] as Map?)?['name']?.toString();
    final durationSec = (video?['duration'] as num?)?.toInt();
    final thumbs = video?['thumbs'] as Map?;
    final thumb = (thumbs?['1280'] ?? thumbs?['960'] ?? thumbs?['640'] ?? thumbs?['base'])?.toString();

    final files = (json['request'] as Map?)?['files'] as Map?;
    final variants = <MediaVariant>[];
    final seen = <String>{};

    final progressive = files?['progressive'] as List<dynamic>? ?? const [];
    final sorted = progressive.whereType<Map>().toList()
      ..sort((a, b) => ((b['height'] as num?) ?? 0).compareTo((a['height'] as num?) ?? 0));
    for (final p in sorted) {
      final vUrl = p['url']?.toString() ?? '';
      if (!vUrl.startsWith('http') || !seen.add(vUrl)) continue;
      final h = (p['height'] as num?)?.toInt();
      final w = (p['width'] as num?)?.toInt();
      final q = p['quality']?.toString() ?? (h != null ? '${h}p' : 'Video');
      variants.add(
        MediaVariant(
          id: 'vimeo_$q',
          label: '$q · MP4',
          url: vUrl,
          extension: 'mp4',
          mimeType: 'video/mp4',
          width: w,
          height: h,
          headers: const {'User-Agent': kDesktopUserAgent, 'Referer': 'https://vimeo.com/'},
        ),
      );
    }

    // HLS fallback when Vimeo omits progressive MP4s.
    if (variants.isEmpty) {
      final hlsCdns = (files?['hls'] as Map?)?['cdns'] as Map?;
      if (hlsCdns != null) {
        for (final entry in hlsCdns.values) {
          final hlsUrl = (entry as Map?)?['url']?.toString();
          if (hlsUrl != null && hlsUrl.startsWith('http') && seen.add(hlsUrl)) {
            variants.add(
              MediaVariant(
                id: 'vimeo_hls',
                label: 'Stream · HLS',
                url: hlsUrl,
                extension: 'mp4',
                mimeType: 'video/mp4',
                isHls: true,
                headers: const {'User-Agent': kDesktopUserAgent, 'Referer': 'https://vimeo.com/'},
              ),
            );
            break;
          }
        }
      }
    }

    if (variants.isEmpty) {
      throw MediaExtractException('No playable streams found for this Vimeo video.');
    }
    return ExtractedMedia(
      title: title,
      author: author,
      thumbnailUrl: thumb,
      duration: durationSec != null ? Duration(seconds: durationSec) : null,
      platform: 'Vimeo',
      sourceUrl: url,
      items: [
        MediaItem(
          suggestedFileName: sanitizeFileName(title, fallback: 'vimeo_$id'),
          thumbnailUrl: thumb,
          variants: variants,
        ),
      ],
    );
  }
}

// --- Dailymotion -------------------------------------------------------------

bool isDailymotionUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return host == 'dailymotion.com' || host.endsWith('.dailymotion.com') || host == 'dai.ly';
}

class DailymotionExtractor extends MediaExtractor {
  DailymotionExtractor(this._dio);

  final Dio _dio;

  @override
  String get platformName => 'Dailymotion';

  @override
  bool canHandle(Uri uri) => isDailymotionUrl(uri.toString());

  @override
  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    final id = RegExp(r'(?:dailymotion\.com/(?:video|embed/video)/|dai\.ly/)([A-Za-z0-9]+)').firstMatch(url)?.group(1);
    if (id == null) throw MediaExtractException('Could not find a Dailymotion video ID.');

    final resp = await _dio.get<String>(
      'https://www.dailymotion.com/player/metadata/video/$id',
      cancelToken: cancelToken,
      options: Options(
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: const {'User-Agent': kDesktopUserAgent, 'Referer': 'https://www.dailymotion.com/'},
      ),
    );
    if (resp.statusCode != 200 || resp.data == null) {
      throw MediaExtractException('Could not load Dailymotion metadata (HTTP ${resp.statusCode ?? 'error'}).');
    }
    final json = jsonDecode(resp.data!) as Map<String, dynamic>;
    final title = (json['title'] as String? ?? 'Dailymotion $id').trim();
    final author = (json['owner'] as Map?)?['screenname']?.toString();
    final durationSec = (json['duration'] as num?)?.toInt();
    final posters = json['posters'] as Map?;
    final thumb = (posters?['720'] ?? posters?['480'] ?? posters?['240'])?.toString();

    final qualities = json['qualities'] as Map?;
    final variants = <MediaVariant>[];
    final seen = <String>{};
    if (qualities != null) {
      for (final entry in qualities.entries) {
        final list = entry.value as List?;
        if (list == null) continue;
        for (final q in list.whereType<Map>()) {
          final mUrl = q['url']?.toString() ?? '';
          final type = q['type']?.toString() ?? '';
          if (!mUrl.startsWith('http') || !seen.add(mUrl)) continue;
          final isHls = type.contains('mpegURL') || mUrl.contains('.m3u8');
          final h = int.tryParse(entry.key.toString());
          variants.add(
            MediaVariant(
              id: 'dm_${entry.key}_${variants.length}',
              label: h != null ? '${h}p · ${isHls ? 'HLS' : 'MP4'}' : (isHls ? 'Auto · HLS' : 'Video · MP4'),
              url: mUrl,
              extension: 'mp4',
              mimeType: 'video/mp4',
              height: h,
              isHls: isHls,
              headers: const {'User-Agent': kDesktopUserAgent, 'Referer': 'https://www.dailymotion.com/'},
            ),
          );
        }
      }
    }
    if (variants.isEmpty) throw MediaExtractException('No streams found in this Dailymotion link.');
    return ExtractedMedia(
      title: title,
      author: author,
      thumbnailUrl: thumb,
      duration: durationSec != null ? Duration(seconds: durationSec) : null,
      platform: 'Dailymotion',
      sourceUrl: url,
      items: [
        MediaItem(
          suggestedFileName: sanitizeFileName(title, fallback: 'dailymotion_$id'),
          thumbnailUrl: thumb,
          variants: variants,
        ),
      ],
    );
  }
}

// --- Threads (Meta) ----------------------------------------------------------

bool isThreadsUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return host == 'threads.net' ||
      host.endsWith('.threads.net') ||
      host == 'threads.com' ||
      host.endsWith('.threads.com');
}

class ThreadsExtractor extends MediaExtractor {
  ThreadsExtractor(this._dio);

  final Dio _dio;

  @override
  String get platformName => 'Threads';

  @override
  bool canHandle(Uri uri) => isThreadsUrl(uri.toString());

  @override
  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    final code = RegExp(r'/post/([A-Za-z0-9_-]+)').firstMatch(url)?.group(1) ?? 'threads';
    final resp = await _dio.get<String>(
      url,
      cancelToken: cancelToken,
      options: Options(
        followRedirects: true,
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: const {'User-Agent': kDesktopUserAgent, 'Accept': 'text/html,*/*'},
      ),
    );
    var html = resp.data ?? '';
    var media = html.isNotEmpty ? await Isolate.run(() => parseInstagramHtml(html, code)) : const <InstagramMedia>[];

    if (media.isEmpty && sniff != null && !(cancelToken?.isCancelled ?? false)) {
      final sniffed = await sniff(Uri.parse(url), kDesktopUserAgent, cancelToken: cancelToken);
      if (sniffed != null && !sniffed.cancelled && sniffed.html.isNotEmpty) {
        html = sniffed.html;
        media = await Isolate.run(() => parseInstagramHtml(html, code));
      }
    }

    if (media.isEmpty) {
      throw MediaExtractException('Could not extract media from this Threads post.');
    }

    final title = RegExp(r'<meta[^>]+property="og:title"[^>]+content="([^"]+)"').firstMatch(html)?.group(1);
    final cleanTitle = title != null ? unescapeHtmlEntities(title) : 'Threads Post';
    return ExtractedMedia(
      title: cleanTitle,
      platform: 'Threads',
      sourceUrl: url,
      items: [
        for (var i = 0; i < media.length; i++)
          MediaItem(
            label: media.length > 1 ? 'Slide ${i + 1}' : null,
            suggestedFileName: sanitizeFileName(
              media.length > 1 ? 'threads_${code}_${i + 1}' : 'threads_$code',
            ),
            thumbnailUrl: media[i].isVideo ? null : media[i].url,
            variants: [
              MediaVariant(
                id: 'threads_${i + 1}',
                label: media[i].isVideo ? 'Video · MP4' : 'Photo · JPG',
                url: media[i].url,
                extension: media[i].extension,
                mimeType: media[i].mimeType,
                headers: const {'User-Agent': kDesktopUserAgent, 'Referer': 'https://www.threads.net/'},
              ),
            ],
          ),
      ],
    );
  }
}

// --- Streamable --------------------------------------------------------------

bool isStreamableUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return host == 'streamable.com' || host.endsWith('.streamable.com');
}

class StreamableExtractor extends MediaExtractor {
  StreamableExtractor(this._dio);

  final Dio _dio;

  @override
  String get platformName => 'Streamable';

  @override
  bool canHandle(Uri uri) => isStreamableUrl(uri.toString());

  @override
  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    final code = RegExp(r'streamable\.com/(?:e/|o/|s/)?([A-Za-z0-9]+)').firstMatch(url)?.group(1);
    if (code == null) throw MediaExtractException('Could not find a Streamable video ID.');

    final resp = await _dio.get<String>(
      'https://api.streamable.com/videos/$code',
      cancelToken: cancelToken,
      options: Options(validateStatus: (_) => true, responseType: ResponseType.plain),
    );
    if (resp.statusCode != 200 || resp.data == null) {
      throw MediaExtractException('Could not load Streamable video (HTTP ${resp.statusCode ?? 'error'}).');
    }
    final json = jsonDecode(resp.data!) as Map<String, dynamic>;
    final title = (json['title'] as String? ?? 'Streamable $code').trim();
    final thumbRaw = json['thumbnail_url']?.toString();
    final thumb = thumbRaw != null ? (thumbRaw.startsWith('//') ? 'https:$thumbRaw' : thumbRaw) : null;
    final files = json['files'] as Map? ?? const {};

    final variants = <MediaVariant>[];
    for (final entry in files.entries) {
      final f = entry.value;
      if (f is! Map) continue;
      final rawUrl = f['url']?.toString() ?? '';
      if (rawUrl.isEmpty) continue;
      final vUrl = rawUrl.startsWith('//') ? 'https:$rawUrl' : rawUrl;
      final h = (f['height'] as num?)?.toInt();
      final w = (f['width'] as num?)?.toInt();
      final size = (f['size'] as num?)?.toInt();
      variants.add(
        MediaVariant(
          id: 'streamable_${entry.key}',
          label: h != null && h > 0 ? '${h}p · MP4' : '${entry.key} · MP4',
          url: vUrl,
          extension: 'mp4',
          mimeType: 'video/mp4',
          width: w,
          height: h,
          fileSizeBytes: size,
          headers: const {'User-Agent': kDesktopUserAgent},
        ),
      );
    }
    variants.sort((a, b) => (b.height ?? 0).compareTo(a.height ?? 0));
    if (variants.isEmpty) throw MediaExtractException('No video files found in this Streamable link.');
    return ExtractedMedia(
      title: title,
      thumbnailUrl: thumb,
      platform: 'Streamable',
      sourceUrl: url,
      items: [
        MediaItem(
          suggestedFileName: sanitizeFileName(title, fallback: 'streamable_$code'),
          thumbnailUrl: thumb,
          variants: variants,
        ),
      ],
    );
  }
}
