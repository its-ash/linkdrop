import 'dart:convert';
import 'dart:isolate';

import 'package:dio/dio.dart';

import '../link_resolver.dart';
import 'extracted_media.dart';

/// Universal extractor for ANY website video/audio/media page or direct file URL.
///
/// Strategy:
/// 1. Rewrite known cloud share links (Google Drive, Dropbox) to direct URLs.
/// 2. Probe URL with [LinkResolver]: if it's a direct binary file (video, audio,
///    image, PDF, archive, APK) or `.m3u8` HLS playlist, return immediately.
/// 3. If it's an HTML webpage, parse in an isolate for OpenGraph video/audio,
///    JSON-LD VideoObject/AudioObject, `<video>`/`<audio>`/`<source>` tags,
///    inline `.m3u8`/`.mp4`/`.webm`/`.mp3`/`.m4a` URLs, and embedded iframes.
/// 4. If static HTML has no media (SPA / JS-signed player), invoke the native
///    Android WebView MediaSniffer to capture live network video/HLS requests
///    with their exact `Referer` and `Cookie` headers!
class GenericWebExtractor extends MediaExtractor {
  GenericWebExtractor(
    this._dio, {
    required this.linkResolver,
    this.delegateEmbeddedUrl,
  });

  final Dio _dio;
  final LinkResolver linkResolver;

  /// Optional callback to delegate discovered embedded iframes (e.g. a YouTube
  /// or Vimeo player embedded inside a blog/news article) back to the registry.
  final Future<ExtractedMedia?> Function(String url, {CancelToken? cancelToken})? delegateEmbeddedUrl;

  @override
  String get platformName => 'Web';

  @override
  bool canHandle(Uri uri) => uri.scheme == 'http' || uri.scheme == 'https';

  @override
  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    final normalized = rewriteCloudShareUrl(url);
    final uri = Uri.tryParse(normalized);
    if (uri == null || !uri.isAbsolute) {
      throw MediaExtractException('Not a valid web link.');
    }

    // 1. Direct HLS playlist URL.
    if (uri.path.toLowerCase().endsWith('.m3u8')) {
      final stem = sanitizeFileName(
        uri.pathSegments.isNotEmpty ? uri.pathSegments.last.replaceAll('.m3u8', '') : 'video',
      );
      return ExtractedMedia(
        title: stem,
        platform: _displayHost(uri),
        sourceUrl: normalized,
        items: [
          MediaItem(
            suggestedFileName: stem,
            variants: [
              MediaVariant(
                id: 'direct_hls',
                label: 'Stream · HLS',
                url: normalized,
                extension: 'mp4',
                mimeType: 'video/mp4',
                isHls: true,
                headers: const {'User-Agent': kDesktopUserAgent},
              ),
            ],
          ),
        ],
      );
    }

    // 2. Probe to check whether this is a direct file vs an HTML page.
    final probe = await linkResolver.probe(normalized, cancelToken: cancelToken);
    if (!probe.isHtml) {
      final ext = probe.fileName.contains('.') ? probe.fileName.split('.').last.toLowerCase() : '';
      final isHls = (probe.mimeType?.toLowerCase().contains('mpegurl') ?? false) || ext == 'm3u8';
      final finalExt = isHls ? 'mp4' : ext;
      final finalMime = isHls ? 'video/mp4' : (probe.mimeType ?? 'application/octet-stream');
      return ExtractedMedia(
        title: probe.fileName,
        platform: _displayHost(Uri.tryParse(probe.url) ?? uri),
        sourceUrl: probe.url,
        items: [
          MediaItem(
            suggestedFileName: probe.fileName,
            variants: [
              MediaVariant(
                id: 'direct_file',
                label: isHls
                    ? 'Stream · HLS'
                    : (finalExt.isNotEmpty ? 'Direct · ${finalExt.toUpperCase()}' : 'Direct File'),
                url: probe.url,
                extension: finalExt,
                mimeType: finalMime,
                fileSizeBytes: probe.totalBytes > 0 ? probe.totalBytes : null,
                isHls: isHls,
                headers: const {'User-Agent': kDesktopUserAgent},
              ),
            ],
          ),
        ],
      );
    }

    // 3. HTML webpage: fetch & parse in Isolate.
    final resolvedUrl = probe.url;
    String html = '';
    try {
      final resp = await _dio.get<String>(
        resolvedUrl,
        cancelToken: cancelToken,
        options: Options(
          followRedirects: true,
          maxRedirects: 8,
          validateStatus: (_) => true,
          responseType: ResponseType.plain,
          headers: const {
            'User-Agent': kDesktopUserAgent,
            'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
            'Accept-Language': 'en-US,en;q=0.9',
          },
        ),
      );
      html = resp.data ?? '';
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
    }

    var parsed = html.isNotEmpty
        ? await Isolate.run(() => parseGenericHtml(html, resolvedUrl))
        : const GenericHtmlMedia();

    // If the page embeds a known player (YouTube, Vimeo, Dailymotion, Streamable), delegate!
    if (parsed.variants.isEmpty && parsed.embeddedPlayerUrls.isNotEmpty && delegateEmbeddedUrl != null) {
      for (final embedUrl in parsed.embeddedPlayerUrls) {
        if (cancelToken?.isCancelled ?? false) break;
        try {
          final delegated = await delegateEmbeddedUrl!(embedUrl, cancelToken: cancelToken);
          if (delegated != null && delegated.items.isNotEmpty) return delegated;
        } catch (_) {}
      }
    }

    // 4. Native Android WebView MediaSniffer fallback for JS-loaded players on ANY site!
    if (parsed.variants.isEmpty && sniff != null && !(cancelToken?.isCancelled ?? false)) {
      final sniffed = await sniff(Uri.parse(resolvedUrl), kDesktopUserAgent, cancelToken: cancelToken);
      if (sniffed != null && !sniffed.cancelled) {
        final sniffVariants = <MediaVariant>[];
        final seen = <String>{};
        var idx = 0;
        for (final m in sniffed.media) {
          if (m.kind == 'dash') continue;
          if (!seen.add(m.url)) continue;
          idx++;
          final isHls = m.kind == 'hls';
          final isAudio = m.kind == 'audio';
          final ext = isHls
              ? 'mp4'
              : isAudio
              ? _extFromUrl(m.url, 'mp3')
              : _extFromUrl(m.url, 'mp4');
          final mime = isHls
              ? 'video/mp4'
              : isAudio
              ? (ext == 'm4a' ? 'audio/mp4' : 'audio/mpeg')
              : (ext == 'webm' ? 'video/webm' : 'video/mp4');
          sniffVariants.add(
            MediaVariant(
              id: 'web_sniff_$idx',
              label: isHls
                  ? 'Stream #$idx · HLS'
                  : isAudio
                  ? 'Audio #$idx · ${ext.toUpperCase()}'
                  : 'Video #$idx · ${ext.toUpperCase()}',
              url: m.url,
              extension: ext,
              mimeType: mime,
              isAudioOnly: isAudio,
              isHls: isHls,
              headers: m.headers,
            ),
          );
        }

        // Also re-parse hydrated DOM HTML if network interception caught nothing.
        if (sniffVariants.isEmpty && sniffed.html.isNotEmpty) {
          parsed = await Isolate.run(() => parseGenericHtml(sniffed.html, resolvedUrl));
        } else if (sniffVariants.isNotEmpty) {
          // Prefer direct MP4 over HLS, video over audio.
          sniffVariants.sort((a, b) {
            final aScore = (a.isAudioOnly ? 0 : 10) + (a.isHls ? 2 : 5);
            final bScore = (b.isAudioOnly ? 0 : 10) + (b.isHls ? 2 : 5);
            return bScore.compareTo(aScore);
          });
          parsed = GenericHtmlMedia(
            title: parsed.title.isNotEmpty ? parsed.title : sniffed.title,
            thumbnailUrl: parsed.thumbnailUrl,
            variants: sniffVariants,
          );
        }
      }
    }

    if (parsed.variants.isEmpty) {
      throw MediaExtractException(
        'No downloadable video, audio, or file was found on this page. '
        'DRM-protected or login-only streams cannot be downloaded.',
      );
    }

    final hostLabel = _displayHost(Uri.tryParse(resolvedUrl) ?? uri);
    final title = parsed.title.isNotEmpty ? parsed.title : hostLabel;
    return ExtractedMedia(
      title: title,
      thumbnailUrl: parsed.thumbnailUrl,
      platform: hostLabel,
      sourceUrl: resolvedUrl,
      items: [
        MediaItem(
          suggestedFileName: sanitizeFileName(title, fallback: 'video'),
          thumbnailUrl: parsed.thumbnailUrl,
          variants: parsed.variants,
        ),
      ],
    );
  }
}

/// Rewrites well-known cloud viewer links into direct download endpoints.
String rewriteCloudShareUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return url;
  final host = uri.host.toLowerCase();

  // Google Drive: https://drive.google.com/file/d/<ID>/view...
  if (host == 'drive.google.com') {
    final m = RegExp(r'/file/d/([A-Za-z0-9_-]+)').firstMatch(uri.path);
    final id = m?.group(1) ?? uri.queryParameters['id'];
    if (id != null && id.isNotEmpty) {
      return 'https://drive.usercontent.google.com/download?id=$id&export=download&confirm=t';
    }
  }

  // Dropbox: ?dl=0 -> ?dl=1
  if (host == 'dropbox.com' || host.endsWith('.dropbox.com')) {
    final qp = Map<String, String>.from(uri.queryParameters);
    qp['dl'] = '1';
    return uri.replace(queryParameters: qp).toString();
  }

  return url;
}

class GenericHtmlMedia {
  const GenericHtmlMedia({
    this.title = '',
    this.thumbnailUrl,
    this.variants = const [],
    this.embeddedPlayerUrls = const [],
  });

  final String title;
  final String? thumbnailUrl;
  final List<MediaVariant> variants;
  final List<String> embeddedPlayerUrls;
}

/// Pure isolate-safe HTML media extractor for ANY website (unit-tested).
GenericHtmlMedia parseGenericHtml(String html, String pageUrl) {
  final baseUri = Uri.parse(pageUrl);
  final headers = {'User-Agent': kDesktopUserAgent, 'Referer': pageUrl};

  final title = _meta(html, 'og:title') ?? _meta(html, 'twitter:title') ?? _titleTag(html) ?? '';
  final thumb = _meta(html, 'og:image') ?? _meta(html, 'twitter:image');

  final variants = <MediaVariant>[];
  final seen = <String>{};

  void addCandidate(String rawUrl, {String? forcedKind, String? customLabel}) {
    var cleaned = unescapeJsonUrl(unescapeHtmlEntities(rawUrl)).trim();
    if (cleaned.isEmpty || cleaned.startsWith('blob:') || cleaned.startsWith('data:')) return;
    try {
      cleaned = baseUri.resolve(cleaned).toString();
    } catch (_) {
      return;
    }
    if (!cleaned.startsWith('http://') && !cleaned.startsWith('https://')) return;
    if (!seen.add(cleaned)) return;

    final lower = cleaned.toLowerCase();
    final path = lower.split('?').first.split('#').first;
    final isHls = forcedKind == 'hls' || path.endsWith('.m3u8') || lower.contains('.m3u8');
    final isAudio = forcedKind == 'audio' ||
        path.endsWith('.mp3') ||
        path.endsWith('.m4a') ||
        path.endsWith('.ogg') ||
        path.endsWith('.wav') ||
        path.endsWith('.flac') ||
        path.endsWith('.aac');

    final ext = isHls
        ? 'mp4'
        : isAudio
        ? _extFromUrl(cleaned, 'mp3')
        : _extFromUrl(cleaned, 'mp4');
    final mime = isHls
        ? 'video/mp4'
        : isAudio
        ? _audioMime(ext)
        : (ext == 'webm' ? 'video/webm' : 'video/mp4');

    final resMatch = RegExp(r'(\d{3,4})p').firstMatch(cleaned);
    final h = resMatch != null ? int.tryParse(resMatch.group(1)!) : null;

    final label = customLabel ??
        (isHls
            ? (h != null ? '${h}p · HLS' : 'Stream · HLS')
            : isAudio
            ? 'Audio · ${ext.toUpperCase()}'
            : (h != null ? '${h}p · ${ext.toUpperCase()}' : 'Video · ${ext.toUpperCase()}'));

    variants.add(
      MediaVariant(
        id: 'web_${variants.length}',
        label: label,
        url: cleaned,
        extension: ext,
        mimeType: mime,
        height: h,
        isAudioOnly: isAudio,
        isHls: isHls,
        headers: headers,
      ),
    );
  }

  // 1. OpenGraph / Twitter stream meta tags.
  for (final key in ['og:video:secure_url', 'og:video:url', 'og:video', 'twitter:player:stream']) {
    final val = _meta(html, key);
    if (val != null && _looksDirectMediaOrStream(val)) {
      addCandidate(val);
    }
  }
  for (final key in ['og:audio:secure_url', 'og:audio']) {
    final val = _meta(html, key);
    if (val != null) addCandidate(val, forcedKind: 'audio');
  }

  // 2. JSON-LD VideoObject / AudioObject.
  for (final m in RegExp(
    r'<script[^>]+type=["\x27]application/ld\+json["\x27][^>]*>(.*?)</script>',
    dotAll: true,
    caseSensitive: false,
  ).allMatches(html)) {
    try {
      final decoded = jsonDecode(m.group(1)!);
      _walkJsonLd(decoded, addCandidate);
    } catch (_) {}
  }

  // 3. HTML5 <video>, <audio>, and <source> elements.
  for (final m in RegExp(
    r'<(?:video|source|audio)[^>]+src=["\x27]([^"\x27]+)["\x27]',
    caseSensitive: false,
  ).allMatches(html)) {
    final tag = m.group(0)!.toLowerCase();
    final src = m.group(1)!;
    if (tag.startsWith('<audio')) {
      addCandidate(src, forcedKind: 'audio');
    } else {
      addCandidate(src);
    }
  }

  // 4. Direct media/stream URLs inside inline JS / JSON blobs.
  final inlineRe = RegExp(
    r'''https?:\\?/\\?/[^\s"'<>\\`]+\.(?:m3u8|mp4|webm|mov|m4v|mp3|m4a)(?:\?[^\s"'<>\\`]*)?''',
    caseSensitive: false,
  );
  for (final m in inlineRe.allMatches(html)) {
    final raw = m.group(0)!;
    // Skip obvious schema/template URLs or tiny preview thumbnails if labeled clearly.
    if (raw.contains('{') || raw.contains('}')) continue;
    addCandidate(raw);
    if (variants.length >= 16) break;
  }

  // 5. Embedded iframes pointing to supported video platforms.
  final embeds = <String>[];
  final seenEmbeds = <String>{};
  for (final m in RegExp(r'<iframe[^>]+src=["\x27]([^"\x27]+)["\x27]', caseSensitive: false).allMatches(html)) {
    final raw = unescapeHtmlEntities(m.group(1)!.trim());
    String resolved;
    try {
      resolved = baseUri.resolve(raw).toString();
    } catch (_) {
      continue;
    }
    final lower = resolved.toLowerCase();
    if ((lower.contains('youtube.com/embed/') ||
            lower.contains('youtube-nocookie.com/embed/') ||
            lower.contains('player.vimeo.com/video/') ||
            lower.contains('dailymotion.com/embed/') ||
            lower.contains('streamable.com/')) &&
        seenEmbeds.add(resolved)) {
      embeds.add(resolved);
    }
  }

  // Sort: direct MP4/WebM first (higher height first), then HLS, then audio.
  variants.sort((a, b) {
    final aCat = a.isAudioOnly ? 0 : (a.isHls ? 1 : 2);
    final bCat = b.isAudioOnly ? 0 : (b.isHls ? 1 : 2);
    if (aCat != bCat) return bCat.compareTo(aCat);
    return (b.height ?? 0).compareTo(a.height ?? 0);
  });

  return GenericHtmlMedia(
    title: unescapeHtmlEntities(title).trim(),
    thumbnailUrl: thumb != null ? _resolveThumb(baseUri, thumb) : null,
    variants: variants,
    embeddedPlayerUrls: embeds,
  );
}

void _walkJsonLd(Object? node, void Function(String url, {String? forcedKind, String? customLabel}) onUrl) {
  if (node is List) {
    for (final item in node) {
      _walkJsonLd(item, onUrl);
    }
    return;
  }
  if (node is! Map) return;
  final type = node['@type']?.toString().toLowerCase() ?? '';
  if (type.contains('video') || type.contains('audio')) {
    final contentUrl = node['contentUrl']?.toString();
    if (contentUrl != null && contentUrl.startsWith('http')) {
      onUrl(contentUrl, forcedKind: type.contains('audio') ? 'audio' : null);
    }
  }
  for (final v in node.values) {
    if (v is Map || v is List) _walkJsonLd(v, onUrl);
  }
}

bool _looksDirectMediaOrStream(String url) {
  final lower = url.toLowerCase();
  if (lower.endsWith('.html') || lower.endsWith('.htm')) return false;
  return RegExp(r'\.(mp4|webm|mov|m4v|m3u8|mp3|m4a|ogg)(\?|$)').hasMatch(lower) ||
      lower.contains('video') ||
      lower.contains('stream') ||
      lower.contains('cdn');
}

String _extFromUrl(String url, String fallback) {
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
  final m = RegExp(r'\.([a-z0-9]{2,5})$').firstMatch(path);
  final ext = m?.group(1);
  if (ext != null && const {'mp4', 'webm', 'mov', 'm4v', 'mkv', 'mp3', 'm4a', 'ogg', 'wav', 'flac', 'aac'}.contains(ext)) {
    return ext;
  }
  return fallback;
}

String _audioMime(String ext) => switch (ext) {
  'm4a' => 'audio/mp4',
  'ogg' => 'audio/ogg',
  'wav' => 'audio/wav',
  'flac' => 'audio/flac',
  'aac' => 'audio/aac',
  _ => 'audio/mpeg',
};

String _displayHost(Uri uri) {
  var h = uri.host.toLowerCase();
  if (h.startsWith('www.')) h = h.substring(4);
  if (h.startsWith('m.')) h = h.substring(2);
  return h.isEmpty ? 'Web' : h;
}

String? _resolveThumb(Uri base, String raw) {
  try {
    return base.resolve(unescapeHtmlEntities(raw).trim()).toString();
  } catch (_) {
    return null;
  }
}

String? _meta(String html, String prop) {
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

String? _titleTag(String html) =>
    RegExp(r'<title[^>]*>([^<]+)</title>', caseSensitive: false).firstMatch(html)?.group(1)?.trim();
