import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

import 'extracted_media.dart';

const _redditHosts = {'reddit.com', 'redd.it', 'v.redd.it', 'i.redd.it'};

bool isRedditUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return _redditHosts.any((h) => host == h || host.endsWith('.$h'));
}

/// Extracts Reddit videos (automatically locating & pairing the separate
/// audio track for lossless native MediaMuxer merging!), HLS fallback,
/// multi-image galleries, and direct image/GIF posts.
class RedditExtractor extends MediaExtractor {
  RedditExtractor(this._dio);

  final Dio _dio;

  @override
  String get platformName => 'Reddit';

  @override
  bool canHandle(Uri uri) => isRedditUrl(uri.toString());

  @override
  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    final uri = Uri.parse(url);
    final host = uri.host.toLowerCase();

    // Direct i.redd.it image/gif link.
    if (host == 'i.redd.it') {
      final name = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : 'reddit_image.jpg';
      final ext = name.contains('.') ? name.split('.').last.toLowerCase() : 'jpg';
      final mime = ext == 'gif'
          ? 'image/gif'
          : ext == 'png'
          ? 'image/png'
          : ext == 'webp'
          ? 'image/webp'
          : 'image/jpeg';
      return ExtractedMedia(
        title: name,
        platform: 'Reddit',
        sourceUrl: url,
        thumbnailUrl: url,
        items: [
          MediaItem(
            suggestedFileName: sanitizeFileName(name),
            thumbnailUrl: url,
            variants: [
              MediaVariant(
                id: 'reddit_direct',
                label: 'Original · ${ext.toUpperCase()}',
                url: url,
                extension: ext,
                mimeType: mime,
                headers: const {'User-Agent': kDesktopUserAgent},
              ),
            ],
          ),
        ],
      );
    }

    // Resolve short /s/ or redd.it links.
    var canonicalUrl = url;
    if (host == 'redd.it' || host == 'v.redd.it' || uri.path.contains('/s/')) {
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
        canonicalUrl = r.realUri.toString();
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) rethrow;
      }
    }

    final cleanUri = Uri.parse(canonicalUrl).replace(queryParameters: const {}, fragment: '');
    final jsonPath = cleanUri.path.endsWith('/')
        ? '${cleanUri.path.substring(0, cleanUri.path.length - 1)}.json'
        : '${cleanUri.path}.json';
    final jsonUrl = cleanUri
        .replace(host: 'www.reddit.com', path: jsonPath, queryParameters: {'raw_json': '1'})
        .toString();

    final resp = await _dio.get<String>(
      jsonUrl,
      cancelToken: cancelToken,
      options: Options(
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: const {
          'User-Agent': 'LinkDrop/2.0 (Android; +https://linkdrop.itsash.in)',
          'Accept': 'application/json',
        },
      ),
    );

    if (resp.statusCode != 200 || resp.data == null) {
      throw MediaExtractException('Could not load Reddit post (HTTP ${resp.statusCode ?? 'error'}).');
    }

    final decoded = jsonDecode(resp.data!);
    final postData = _extractPostData(decoded);
    if (postData == null) {
      throw MediaExtractException('Could not parse this Reddit post.');
    }

    final title = (postData['title'] as String? ?? 'Reddit Media').trim();
    final author = postData['author'] != null ? 'u/${postData['author']}' : null;
    final thumb = _validThumb(postData['thumbnail']?.toString());

    // Unwrap crosspost if the outer post has no media.
    final mediaPost = _effectiveMediaPost(postData);

    // 1. Native Reddit video (`v.redd.it`).
    final redditVideo = (mediaPost['secure_media'] as Map?)?['reddit_video'] as Map? ??
        (mediaPost['media'] as Map?)?['reddit_video'] as Map?;
    if (redditVideo != null) {
      final fallbackUrl = redditVideo['fallback_url']?.toString();
      final hlsUrl = redditVideo['hls_url']?.toString();
      final height = (redditVideo['height'] as num?)?.toInt();
      final width = (redditVideo['width'] as num?)?.toInt();
      final hasAudio = redditVideo['has_audio'] != false;
      final durationSec = (redditVideo['duration'] as num?)?.toInt();

      String? audioUrl;
      if (hasAudio && fallbackUrl != null && Platform.isAndroid) {
        audioUrl = await _probeRedditAudio(fallbackUrl, cancelToken);
      }

      final variants = <MediaVariant>[];
      if (fallbackUrl != null && fallbackUrl.startsWith('http')) {
        variants.add(
          MediaVariant(
            id: 'reddit_mp4',
            label: height != null && height > 0 ? '${height}p · MP4' : 'Video · MP4',
            url: fallbackUrl,
            audioUrl: audioUrl,
            extension: 'mp4',
            mimeType: 'video/mp4',
            width: width,
            height: height,
            headers: const {'User-Agent': kDesktopUserAgent},
            audioHeaders: const {'User-Agent': kDesktopUserAgent},
          ),
        );
      }
      if (hlsUrl != null && hlsUrl.startsWith('http')) {
        variants.add(
          MediaVariant(
            id: 'reddit_hls',
            label: 'Stream · HLS',
            url: hlsUrl,
            extension: 'mp4',
            mimeType: 'video/mp4',
            isHls: true,
            headers: const {'User-Agent': kDesktopUserAgent},
          ),
        );
      }
      if (variants.isNotEmpty) {
        return ExtractedMedia(
          title: title,
          author: author,
          thumbnailUrl: thumb,
          duration: durationSec != null ? Duration(seconds: durationSec) : null,
          platform: 'Reddit',
          sourceUrl: canonicalUrl,
          items: [
            MediaItem(
              suggestedFileName: sanitizeFileName(title, fallback: 'reddit_video'),
              thumbnailUrl: thumb,
              variants: variants,
            ),
          ],
        );
      }
    }

    // 2. Multi-image gallery (`gallery_data` + `media_metadata`).
    final galleryItems = parseRedditGallery(mediaPost, title);
    if (galleryItems.isNotEmpty) {
      return ExtractedMedia(
        title: title,
        author: author,
        thumbnailUrl: galleryItems.first.thumbnailUrl ?? thumb,
        platform: 'Reddit',
        sourceUrl: canonicalUrl,
        items: galleryItems,
      );
    }

    // 3. Direct image/GIF post (`url_overridden_by_dest`).
    final destUrl = mediaPost['url_overridden_by_dest']?.toString() ?? mediaPost['url']?.toString();
    if (destUrl != null && RegExp(r'\.(jpg|jpeg|png|gif|webp|mp4)(\?|$)', caseSensitive: false).hasMatch(destUrl)) {
      final ext = RegExp(r'\.(jpg|jpeg|png|gif|webp|mp4)', caseSensitive: false).firstMatch(destUrl)!.group(1)!.toLowerCase();
      final isVid = ext == 'mp4';
      return ExtractedMedia(
        title: title,
        author: author,
        thumbnailUrl: isVid ? thumb : destUrl,
        platform: 'Reddit',
        sourceUrl: canonicalUrl,
        items: [
          MediaItem(
            suggestedFileName: sanitizeFileName(title, fallback: 'reddit_media'),
            thumbnailUrl: isVid ? thumb : destUrl,
            variants: [
              MediaVariant(
                id: 'reddit_file',
                label: 'Original · ${ext.toUpperCase()}',
                url: destUrl,
                extension: ext,
                mimeType: isVid ? 'video/mp4' : 'image/${ext == 'jpg' ? 'jpeg' : ext}',
                headers: const {'User-Agent': kDesktopUserAgent},
              ),
            ],
          ),
        ],
      );
    }

    throw MediaExtractException('This Reddit post does not contain a direct video or image.');
  }

  Future<String?> _probeRedditAudio(String fallbackVideoUrl, CancelToken? cancelToken) async {
    final uri = Uri.tryParse(fallbackVideoUrl);
    if (uri == null) return null;
    final base = fallbackVideoUrl.substring(0, fallbackVideoUrl.lastIndexOf('/') + 1);
    const candidates = [
      'CMAF_AUDIO_128.mp4',
      'CMAF_AUDIO_64.mp4',
      'DASH_AUDIO_128.mp4',
      'DASH_AUDIO_64.mp4',
      'DASH_audio.mp4',
      'audio',
    ];
    for (final name in candidates) {
      if (cancelToken?.isCancelled ?? false) return null;
      final candidate = '$base$name';
      try {
        final r = await _dio.head<void>(
          candidate,
          cancelToken: cancelToken,
          options: Options(validateStatus: (_) => true, headers: const {'User-Agent': kDesktopUserAgent}),
        );
        if (r.statusCode == 200 || r.statusCode == 206) return candidate;
      } catch (_) {}
    }
    return null;
  }
}

Map<String, dynamic>? _extractPostData(Object? decoded) {
  if (decoded is List && decoded.isNotEmpty) {
    final listing = decoded.first;
    if (listing is Map) {
      final children = (listing['data'] as Map?)?['children'] as List?;
      if (children != null && children.isNotEmpty) {
        final d = (children.first as Map?)?['data'];
        if (d is Map) return d.cast<String, dynamic>();
      }
    }
  }
  return null;
}

Map<String, dynamic> _effectiveMediaPost(Map<String, dynamic> post) {
  final hasOwnMedia = post['secure_media'] != null ||
      post['media'] != null ||
      post['is_gallery'] == true;
  if (!hasOwnMedia) {
    final crossposts = post['crosspost_parent_list'] as List?;
    if (crossposts != null && crossposts.isNotEmpty && crossposts.first is Map) {
      return (crossposts.first as Map).cast<String, dynamic>();
    }
  }
  return post;
}

List<MediaItem> parseRedditGallery(Map<String, dynamic> post, String title) {
  final metadata = post['media_metadata'] as Map?;
  final galleryItems = (post['gallery_data'] as Map?)?['items'] as List?;
  if (metadata == null || galleryItems == null || galleryItems.isEmpty) return const [];

  final out = <MediaItem>[];
  for (var i = 0; i < galleryItems.length; i++) {
    final g = galleryItems[i];
    if (g is! Map) continue;
    final mediaId = g['media_id']?.toString();
    final meta = mediaId != null ? metadata[mediaId] as Map? : null;
    if (meta == null) continue;
    final src = meta['s'] as Map?;
    final rawUrl = (src?['u'] ?? src?['gif'] ?? src?['mp4'])?.toString();
    if (rawUrl == null || !rawUrl.startsWith('http')) continue;
    final url = unescapeHtmlEntities(rawUrl);
    final isMp4 = src?['mp4'] != null && rawUrl == src?['mp4'];
    final mime = isMp4 ? 'video/mp4' : (meta['m']?.toString() ?? 'image/jpeg');
    final ext = isMp4
        ? 'mp4'
        : mime.contains('png')
        ? 'png'
        : mime.contains('gif')
        ? 'gif'
        : mime.contains('webp')
        ? 'webp'
        : 'jpg';
    out.add(
      MediaItem(
        label: 'Slide ${i + 1}',
        suggestedFileName: sanitizeFileName('${title}_${i + 1}', fallback: 'reddit_${i + 1}'),
        thumbnailUrl: isMp4 ? null : url,
        variants: [
          MediaVariant(
            id: 'reddit_gal_${i + 1}',
            label: 'Slide ${i + 1} · ${ext.toUpperCase()}',
            url: url,
            extension: ext,
            mimeType: mime,
            width: (src?['x'] as num?)?.toInt(),
            height: (src?['y'] as num?)?.toInt(),
            headers: const {'User-Agent': kDesktopUserAgent},
          ),
        ],
      ),
    );
  }
  return out;
}

String? _validThumb(String? raw) =>
    raw != null && raw.startsWith('http') ? unescapeHtmlEntities(raw) : null;
