import 'dart:isolate';

import 'package:dio/dio.dart';

import 'extracted_media.dart';

const _facebookHosts = {'facebook.com', 'fb.watch', 'fb.com', 'fb.gg'};

bool isFacebookUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return _facebookHosts.any((h) => host == h || host.endsWith('.$h'));
}

/// Extracts public Facebook videos, Reels, Watch links, and `/share/r/` or
/// `fb.watch` short links. Parses progressive HD/SD URLs and embedded DASH
/// audio+video manifests in an isolate, falling back to native WebView sniffing.
class FacebookExtractor extends MediaExtractor {
  FacebookExtractor(this._dio);

  final Dio _dio;

  @override
  String get platformName => 'Facebook';

  @override
  bool canHandle(Uri uri) => isFacebookUrl(uri.toString());

  @override
  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    final headers = const {
      'User-Agent': kDesktopUserAgent,
      'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
      'Accept-Language': 'en-US,en;q=0.9',
      'Sec-Fetch-Dest': 'document',
      'Sec-Fetch-Mode': 'navigate',
      'Sec-Fetch-Site': 'none',
      'Upgrade-Insecure-Requests': '1',
    };

    String html = '';
    String resolvedUrl = url;

    try {
      final resp = await _dio.get<String>(
        url,
        cancelToken: cancelToken,
        options: Options(
          followRedirects: true,
          maxRedirects: 10,
          validateStatus: (_) => true,
          responseType: ResponseType.plain,
          headers: headers,
        ),
      );
      resolvedUrl = resp.realUri.toString();
      html = resp.data ?? '';
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
    }

    var parsed = html.isNotEmpty
        ? await Isolate.run(() => parseFacebookHtml(html, resolvedUrl))
        : const FacebookParsedMedia();

    // Try mbasic/mobile fallback if desktop HTML didn't expose streams.
    if (parsed.variants.isEmpty && !(cancelToken?.isCancelled ?? false)) {
      final mobileUrl = _toMobileUrl(resolvedUrl);
      if (mobileUrl != null) {
        try {
          final resp = await _dio.get<String>(
            mobileUrl,
            cancelToken: cancelToken,
            options: Options(
              followRedirects: true,
              maxRedirects: 10,
              validateStatus: (_) => true,
              responseType: ResponseType.plain,
              headers: const {
                'User-Agent': kMobileUserAgent,
                'Accept': 'text/html,application/xhtml+xml,*/*;q=0.8',
                'Accept-Language': 'en-US,en;q=0.9',
              },
            ),
          );
          final mHtml = resp.data ?? '';
          if (mHtml.isNotEmpty) {
            parsed = await Isolate.run(() => parseFacebookHtml(mHtml, resp.realUri.toString()));
          }
        } on DioException catch (e) {
          if (e.type == DioExceptionType.cancel) rethrow;
        }
      }
    }

    // Native WebView MediaSniffer fallback for JS-hydrated / protected public reels.
    if (parsed.variants.isEmpty && sniff != null && !(cancelToken?.isCancelled ?? false)) {
      final sniffed = await sniff(Uri.parse(resolvedUrl), kDesktopUserAgent, cancelToken: cancelToken);
      if (sniffed != null && !sniffed.cancelled) {
        if (sniffed.html.isNotEmpty) {
          parsed = await Isolate.run(() => parseFacebookHtml(sniffed.html, resolvedUrl));
        }
        if (parsed.variants.isEmpty && sniffed.media.isNotEmpty) {
          final sniffVariants = <MediaVariant>[];
          var idx = 0;
          for (final m in sniffed.media) {
            if (m.kind == 'video' || m.kind == 'hls') {
              idx++;
              sniffVariants.add(
                MediaVariant(
                  id: 'fb_sniff_$idx',
                  label: m.kind == 'hls' ? 'Video · HLS' : 'Video #$idx · MP4',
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
            parsed = FacebookParsedMedia(
              title: parsed.title.isNotEmpty ? parsed.title : sniffed.title,
              thumbnailUrl: parsed.thumbnailUrl,
              variants: sniffVariants,
            );
          }
        }
      }
    }

    if (parsed.variants.isEmpty) {
      throw MediaExtractException(
        'Could not find a public video in this Facebook link. Private or login-only videos cannot be downloaded.',
      );
    }

    final title = parsed.title.isNotEmpty ? parsed.title : 'Facebook Video';
    return ExtractedMedia(
      title: title,
      thumbnailUrl: parsed.thumbnailUrl,
      platform: 'Facebook',
      sourceUrl: resolvedUrl,
      items: [
        MediaItem(
          suggestedFileName: sanitizeFileName(title, fallback: 'facebook_video'),
          thumbnailUrl: parsed.thumbnailUrl,
          variants: parsed.variants,
        ),
      ],
    );
  }

  String? _toMobileUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    if (uri.host.startsWith('m.')) return null;
    return uri.replace(host: 'm.facebook.com').toString();
  }
}

class FacebookParsedMedia {
  const FacebookParsedMedia({this.title = '', this.thumbnailUrl, this.variants = const []});

  final String title;
  final String? thumbnailUrl;
  final List<MediaVariant> variants;
}

/// Pure isolate-safe Facebook HTML/JSON parser (unit-tested).
FacebookParsedMedia parseFacebookHtml(String html, String pageUrl) {
  final title = _extractMeta(html, 'og:title') ?? _extractTitleTag(html) ?? '';
  final thumb = _extractMeta(html, 'og:image');

  final seen = <String>{};
  final variants = <MediaVariant>[];
  const dlHeaders = {
    'User-Agent': kDesktopUserAgent,
    'Referer': 'https://www.facebook.com/',
  };

  void addProgressive(String id, String label, String rawUrl, {int? height}) {
    final clean = unescapeJsonUrl(rawUrl).trim();
    if (!clean.startsWith('http') || !seen.add(clean)) return;
    variants.add(
      MediaVariant(
        id: id,
        label: label,
        url: clean,
        extension: 'mp4',
        mimeType: 'video/mp4',
        height: height,
        headers: dlHeaders,
      ),
    );
  }

  final hdPatterns = <RegExp>[
    RegExp(r'"browser_native_hd_url"\s*:\s*"(https?:[^"]+)"'),
    RegExp(r'"playable_url_quality_hd"\s*:\s*"(https?:[^"]+)"'),
    RegExp(r'"hd_src_no_ratelimit"\s*:\s*"(https?:[^"]+)"'),
    RegExp(r'"hd_src"\s*:\s*"(https?:[^"]+)"'),
  ];
  for (final re in hdPatterns) {
    final m = re.firstMatch(html);
    if (m != null) {
      addProgressive('fb_hd', 'HD · MP4', m.group(1)!, height: 720);
      break;
    }
  }

  final sdPatterns = <RegExp>[
    RegExp(r'"browser_native_sd_url"\s*:\s*"(https?:[^"]+)"'),
    RegExp(r'"playable_url"\s*:\s*"(https?:[^"]+)"'),
    RegExp(r'"sd_src_no_ratelimit"\s*:\s*"(https?:[^"]+)"'),
    RegExp(r'"sd_src"\s*:\s*"(https?:[^"]+)"'),
  ];
  for (final re in sdPatterns) {
    final m = re.firstMatch(html);
    if (m != null) {
      addProgressive('fb_sd', 'SD · MP4', m.group(1)!, height: 480);
      break;
    }
  }

  // Fallback: DASH manifest embedded in page JSON (for Reels/Watch where HD is DASH-only).
  if (variants.isEmpty) {
    final dashMatch = RegExp(r'"dash_manifest"\s*:\s*"((?:\\.|[^"\\])+)"').firstMatch(html);
    if (dashMatch != null) {
      final xml = dashMatch
          .group(1)!
          .replaceAll(r'\n', '\n')
          .replaceAll(r'\"', '"')
          .replaceAll(r'\/', '/')
          .replaceAll(r'\u003C', '<')
          .replaceAll(r'\u003E', '>')
          .replaceAll(r'\u0026', '&');
      final dashVariants = _parseFacebookDashXml(xml, dlHeaders);
      for (final v in dashVariants) {
        if (seen.add(v.url)) variants.add(v);
      }
    }
  }

  // Fallback: og:video meta tag.
  if (variants.isEmpty) {
    final ogVideo = _extractMeta(html, 'og:video:secure_url') ?? _extractMeta(html, 'og:video');
    if (ogVideo != null && ogVideo.startsWith('http')) {
      addProgressive('fb_og', 'Video · MP4', ogVideo);
    }
  }

  return FacebookParsedMedia(
    title: unescapeHtmlEntities(title).replaceAll(RegExp(r'\s*\|\s*Facebook\s*$'), '').trim(),
    thumbnailUrl: thumb != null ? unescapeHtmlEntities(thumb) : null,
    variants: variants,
  );
}

List<MediaVariant> _parseFacebookDashXml(String xml, Map<String, String> headers) {
  final repRegex = RegExp(r'<Representation([^>]*)>(.*?)</Representation>', dotAll: true);
  final baseUrlRegex = RegExp(r'<BaseURL[^>]*>(.*?)</BaseURL>', dotAll: true);
  final heightRegex = RegExp(r'height="(\d+)"');
  final widthRegex = RegExp(r'width="(\d+)"');
  final mimeRegex = RegExp(r'mimeType="([^"]+)"');
  final bwRegex = RegExp(r'bandwidth="(\d+)"');

  String? bestAudioUrl;
  var bestAudioBw = -1;
  final videoReps = <({String url, int width, int height, int bw})>[];

  for (final m in repRegex.allMatches(xml)) {
    final attrs = m.group(1) ?? '';
    final body = m.group(2) ?? '';
    final urlMatch = baseUrlRegex.firstMatch(body);
    if (urlMatch == null) continue;
    final url = unescapeHtmlEntities(urlMatch.group(1)!.trim());
    if (!url.startsWith('http')) continue;
    final mime = mimeRegex.firstMatch(attrs)?.group(1) ?? '';
    final bw = int.tryParse(bwRegex.firstMatch(attrs)?.group(1) ?? '') ?? 0;

    if (mime.startsWith('audio/')) {
      if (bw > bestAudioBw) {
        bestAudioBw = bw;
        bestAudioUrl = url;
      }
    } else if (mime.startsWith('video/') || heightRegex.hasMatch(attrs)) {
      final h = int.tryParse(heightRegex.firstMatch(attrs)?.group(1) ?? '') ?? 0;
      final w = int.tryParse(widthRegex.firstMatch(attrs)?.group(1) ?? '') ?? 0;
      videoReps.add((url: url, width: w, height: h, bw: bw));
    }
  }

  videoReps.sort((a, b) {
    final hc = b.height.compareTo(a.height);
    return hc != 0 ? hc : b.bw.compareTo(a.bw);
  });

  final byHeight = <int, MediaVariant>{};
  for (final v in videoReps) {
    final key = v.height > 0 ? v.height : v.bw;
    if (byHeight.containsKey(key)) continue;
    byHeight[key] = MediaVariant(
      id: 'fb_dash_${v.height}_${v.bw}',
      label: v.height > 0 ? '${v.height}p · MP4' : 'Video · MP4',
      url: v.url,
      audioUrl: bestAudioUrl,
      extension: 'mp4',
      mimeType: 'video/mp4',
      width: v.width > 0 ? v.width : null,
      height: v.height > 0 ? v.height : null,
      bitrate: v.bw > 0 ? v.bw : null,
      headers: headers,
      audioHeaders: headers,
    );
  }
  return byHeight.values.toList();
}

String? _extractMeta(String html, String prop) {
  final patterns = [
    RegExp('<meta[^>]+(?:property|name)=["\']$prop["\'][^>]+content=["\']([^"\']+)["\']', caseSensitive: false),
    RegExp('<meta[^>]+content=["\']([^"\']+)["\'][^>]+(?:property|name)=["\']$prop["\']', caseSensitive: false),
  ];
  for (final p in patterns) {
    final m = p.firstMatch(html);
    if (m != null) return m.group(1);
  }
  return null;
}

String? _extractTitleTag(String html) {
  final m = RegExp(r'<title[^>]*>([^<]+)</title>', caseSensitive: false).firstMatch(html);
  return m?.group(1)?.trim();
}
