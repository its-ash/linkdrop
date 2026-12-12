import 'dart:convert';
import 'dart:isolate';

import 'package:dio/dio.dart';

import 'extracted_media.dart';

const _tiktokHosts = {'tiktok.com', 'vm.tiktok.com', 'vt.tiktok.com'};

bool isTikTokUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return _tiktokHosts.any((h) => host == h || host.endsWith('.$h'));
}

/// Extracts TikTok videos (HD/SD, watermark-free when available) and photo
/// carousels from `__UNIVERSAL_DATA_FOR_REHYDRATION__` / `SIGI_STATE`,
/// forwarding live session cookies to the downloader, with embed & native
/// WebView sniffing fallbacks.
class TikTokExtractor extends MediaExtractor {
  TikTokExtractor(this._dio);

  final Dio _dio;

  @override
  String get platformName => 'TikTok';

  @override
  bool canHandle(Uri uri) => isTikTokUrl(uri.toString());

  @override
  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    final cookies = <String, String>{};
    String resolvedUrl = url;
    String html = '';

    try {
      final resp = await _dio.get<String>(
        url,
        cancelToken: cancelToken,
        options: Options(
          followRedirects: true,
          maxRedirects: 10,
          validateStatus: (_) => true,
          responseType: ResponseType.plain,
          headers: const {
            'User-Agent': kDesktopUserAgent,
            'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
            'Accept-Language': 'en-US,en;q=0.9',
          },
        ),
      );
      resolvedUrl = resp.realUri.toString();
      html = resp.data ?? '';
      _absorbCookies(resp, cookies);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
    }

    final cookieHeader = cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
    final dlHeaders = <String, String>{
      'User-Agent': kDesktopUserAgent,
      'Referer': 'https://www.tiktok.com/',
      if (cookieHeader.isNotEmpty) 'Cookie': cookieHeader,
    };

    var parsed = html.isNotEmpty
        ? await Isolate.run(() => parseTikTokHtml(html, dlHeaders))
        : const TikTokParsedMedia();

    // Embed fallback if main page was gated.
    if (parsed.items.isEmpty && !(cancelToken?.isCancelled ?? false)) {
      final videoId = _extractVideoId(resolvedUrl);
      if (videoId != null) {
        try {
          final embedResp = await _dio.get<String>(
            'https://www.tiktok.com/embed/v2/$videoId',
            cancelToken: cancelToken,
            options: Options(
              validateStatus: (_) => true,
              responseType: ResponseType.plain,
              headers: const {
                'User-Agent': kDesktopUserAgent,
                'Referer': 'https://www.tiktok.com/',
              },
            ),
          );
          _absorbCookies(embedResp, cookies);
          final embedCookie = cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
          final embedHeaders = <String, String>{
            'User-Agent': kDesktopUserAgent,
            'Referer': 'https://www.tiktok.com/',
            if (embedCookie.isNotEmpty) 'Cookie': embedCookie,
          };
          final eHtml = embedResp.data ?? '';
          if (eHtml.isNotEmpty) {
            parsed = await Isolate.run(() => parseTikTokHtml(eHtml, embedHeaders));
          }
        } on DioException catch (e) {
          if (e.type == DioExceptionType.cancel) rethrow;
        }
      }
    }

    // Native WebView MediaSniffer fallback.
    if (parsed.items.isEmpty && sniff != null && !(cancelToken?.isCancelled ?? false)) {
      final sniffed = await sniff(Uri.parse(resolvedUrl), kDesktopUserAgent, cancelToken: cancelToken);
      if (sniffed != null && !sniffed.cancelled) {
        if (sniffed.html.isNotEmpty) {
          parsed = await Isolate.run(() => parseTikTokHtml(sniffed.html, dlHeaders));
        }
        if (parsed.items.isEmpty && sniffed.media.isNotEmpty) {
          final sniffVariants = <MediaVariant>[];
          var i = 0;
          for (final m in sniffed.media) {
            if (m.kind == 'video' || m.kind == 'hls') {
              i++;
              sniffVariants.add(
                MediaVariant(
                  id: 'tt_sniff_$i',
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
          if (sniffVariants.isNotEmpty) {
            parsed = TikTokParsedMedia(
              title: parsed.title.isNotEmpty ? parsed.title : sniffed.title,
              author: parsed.author,
              thumbnailUrl: parsed.thumbnailUrl,
              items: [MediaItem(variants: sniffVariants)],
            );
          }
        }
      }
    }

    if (parsed.items.isEmpty) {
      throw MediaExtractException('Could not extract media from this TikTok link. It may be private or region-locked.');
    }

    final title = parsed.title.isNotEmpty ? parsed.title : 'TikTok Video';
    return ExtractedMedia(
      title: title,
      author: parsed.author,
      thumbnailUrl: parsed.thumbnailUrl,
      platform: 'TikTok',
      sourceUrl: resolvedUrl,
      items: [
        for (var i = 0; i < parsed.items.length; i++)
          MediaItem(
            label: parsed.items.length > 1 ? 'Slide ${i + 1}' : null,
            suggestedFileName: sanitizeFileName(
              parsed.items.length > 1 ? '${title}_${i + 1}' : title,
              fallback: 'tiktok_${i + 1}',
            ),
            thumbnailUrl: parsed.items[i].thumbnailUrl ?? parsed.thumbnailUrl,
            variants: parsed.items[i].variants,
          ),
      ],
    );
  }

  void _absorbCookies(Response<Object?> resp, Map<String, String> cookies) {
    for (final raw in resp.headers.map['set-cookie'] ?? const <String>[]) {
      final pair = raw.split(';').first;
      final eq = pair.indexOf('=');
      if (eq <= 0) continue;
      final val = pair.substring(eq + 1).trim();
      if (val.isNotEmpty) cookies[pair.substring(0, eq).trim()] = val;
    }
  }

  String? _extractVideoId(String url) =>
      RegExp(r'/(?:video|photo)/(\d+)').firstMatch(url)?.group(1);
}

class TikTokParsedMedia {
  const TikTokParsedMedia({
    this.title = '',
    this.author,
    this.thumbnailUrl,
    this.items = const [],
  });

  final String title;
  final String? author;
  final String? thumbnailUrl;
  final List<MediaItem> items;
}

/// Pure isolate-safe TikTok HTML/JSON parser (unit-tested).
TikTokParsedMedia parseTikTokHtml(String html, Map<String, String> headers) {
  Map<String, dynamic>? itemStruct;

  // 1. Modern __UNIVERSAL_DATA_FOR_REHYDRATION__ script.
  final rehydrate = RegExp(
    r'<script[^>]+id=["\x27]__UNIVERSAL_DATA_FOR_REHYDRATION__["\x27][^>]*>(.*?)</script>',
    dotAll: true,
  ).firstMatch(html);
  if (rehydrate != null) {
    try {
      final data = jsonDecode(rehydrate.group(1)!) as Map<String, dynamic>;
      final defaultScope = data['__DEFAULT_SCOPE__'] as Map<String, dynamic>?;
      final detail = defaultScope?['webapp.video-detail'] as Map<String, dynamic>?;
      final info = detail?['itemInfo'] as Map<String, dynamic>?;
      final s = info?['itemStruct'];
      if (s is Map<String, dynamic>) itemStruct = s;
    } catch (_) {}
  }

  // 2. Legacy SIGI_STATE script.
  if (itemStruct == null) {
    final sigi = RegExp(
      r'<script[^>]+id=["\x27]SIGI_STATE["\x27][^>]*>(.*?)</script>',
      dotAll: true,
    ).firstMatch(html);
    if (sigi != null) {
      try {
        final data = jsonDecode(sigi.group(1)!) as Map<String, dynamic>;
        final itemModule = data['ItemModule'] as Map<String, dynamic>?;
        if (itemModule != null && itemModule.isNotEmpty) {
          final first = itemModule.values.first;
          if (first is Map<String, dynamic>) itemStruct = first;
        }
      } catch (_) {}
    }
  }

  if (itemStruct == null) {
    // Fallback regex for playAddr / downloadAddr in embed pages.
    final m = RegExp(r'"(?:playAddr|downloadAddr)"\s*:\s*"(https?:[^"]+)"').firstMatch(html);
    if (m != null) {
      final url = unescapeJsonUrl(m.group(1)!);
      return TikTokParsedMedia(
        items: [
          MediaItem(
            variants: [
              MediaVariant(
                id: 'tt_fallback',
                label: 'Video · MP4',
                url: url,
                extension: 'mp4',
                mimeType: 'video/mp4',
                headers: headers,
              ),
            ],
          ),
        ],
      );
    }
    return const TikTokParsedMedia();
  }

  final desc = (itemStruct['desc'] as String? ?? '').trim();
  final authorObj = itemStruct['author'];
  final author = authorObj is Map
      ? (authorObj['uniqueId'] ?? authorObj['nickname'])?.toString()
      : authorObj?.toString();

  // Photo carousel mode (`imagePost.images`).
  final imagePost = itemStruct['imagePost'] as Map<String, dynamic>?;
  final images = imagePost?['images'] as List<dynamic>?;
  if (images != null && images.isNotEmpty) {
    final items = <MediaItem>[];
    for (var i = 0; i < images.length; i++) {
      final img = images[i];
      if (img is! Map) continue;
      final urlList = (img['imageURL'] as Map?)?['urlList'] as List?;
      final imgUrl = urlList?.whereType<String>().firstWhere((u) => u.startsWith('http'), orElse: () => '') ?? '';
      if (imgUrl.isEmpty) continue;
      items.add(
        MediaItem(
          thumbnailUrl: imgUrl,
          variants: [
            MediaVariant(
              id: 'tt_img_${i + 1}',
              label: 'Photo ${i + 1} · JPG',
              url: imgUrl,
              extension: 'jpg',
              mimeType: 'image/jpeg',
              headers: headers,
            ),
          ],
        ),
      );
    }
    if (items.isNotEmpty) {
      return TikTokParsedMedia(
        title: desc.isNotEmpty ? desc : 'TikTok Photos',
        author: author,
        thumbnailUrl: items.first.thumbnailUrl,
        items: items,
      );
    }
  }

  final video = itemStruct['video'] as Map<String, dynamic>?;
  final cover = (video?['originCover'] ?? video?['cover'] ?? video?['dynamicCover'])?.toString();
  final variants = <MediaVariant>[];
  final seen = <String>{};

  // Prefer bitrateInfo for multiple resolutions (HD / SD).
  final bitrateInfo = video?['bitrateInfo'] as List<dynamic>?;
  if (bitrateInfo != null) {
    final sorted = bitrateInfo.whereType<Map>().toList()
      ..sort((a, b) => ((b['Bitrate'] as num?) ?? 0).compareTo((a['Bitrate'] as num?) ?? 0));
    for (final entry in sorted) {
      final playAddr = entry['PlayAddr'] as Map?;
      final urlList = playAddr?['UrlList'] as List?;
      final vUrl = urlList?.whereType<String>().firstWhere((u) => u.startsWith('http'), orElse: () => '') ?? '';
      if (vUrl.isEmpty || !seen.add(vUrl)) continue;
      final h = (playAddr?['Height'] as num?)?.toInt();
      final w = (playAddr?['Width'] as num?)?.toInt();
      final br = (entry['Bitrate'] as num?)?.toInt();
      final size = int.tryParse(playAddr?['DataSize']?.toString() ?? '');
      final gear = entry['GearName']?.toString() ?? '';
      final label = h != null && h > 0
          ? '${h}p · MP4'
          : gear.isNotEmpty
          ? '$gear · MP4'
          : 'Video · MP4';
      variants.add(
        MediaVariant(
          id: 'tt_br_${variants.length}',
          label: label,
          url: vUrl,
          extension: 'mp4',
          mimeType: 'video/mp4',
          width: w,
          height: h,
          bitrate: br,
          fileSizeBytes: size,
          headers: headers,
        ),
      );
    }
  }

  for (final key in ['playAddr', 'downloadAddr']) {
    final raw = video?[key];
    if (raw is String && raw.startsWith('http') && seen.add(raw)) {
      final h = (video?['height'] as num?)?.toInt();
      final w = (video?['width'] as num?)?.toInt();
      variants.add(
        MediaVariant(
          id: 'tt_$key',
          label: h != null && h > 0 ? '${h}p · MP4' : 'Video · MP4',
          url: raw,
          extension: 'mp4',
          mimeType: 'video/mp4',
          width: w,
          height: h,
          headers: headers,
        ),
      );
    }
  }

  // Optional audio track (`music.playUrl`).
  final music = itemStruct['music'] as Map<String, dynamic>?;
  final musicUrl = music?['playUrl']?.toString();
  if (musicUrl != null && musicUrl.startsWith('http') && seen.add(musicUrl)) {
    variants.add(
      MediaVariant(
        id: 'tt_audio',
        label: 'Audio · MP3',
        url: musicUrl,
        extension: 'mp3',
        mimeType: 'audio/mpeg',
        isAudioOnly: true,
        headers: headers,
      ),
    );
  }

  if (variants.isEmpty) return const TikTokParsedMedia();
  return TikTokParsedMedia(
    title: desc.isNotEmpty ? desc : 'TikTok Video',
    author: author,
    thumbnailUrl: cover,
    items: [MediaItem(thumbnailUrl: cover, variants: variants)],
  );
}
