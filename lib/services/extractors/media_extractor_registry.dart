import 'package:dio/dio.dart';

import '../../utils/share_parser.dart';
import '../instagram_extractor.dart';
import '../link_resolver.dart';
import 'extracted_media.dart';
import 'facebook_extractor.dart';
import 'generic_web_extractor.dart';
import 'hls_parser.dart';
import 'other_platforms_extractor.dart';
import 'reddit_extractor.dart';
import 'tiktok_extractor.dart';
import 'twitter_extractor.dart';
import 'youtube_extractor.dart';

/// Human-friendly platform label detected purely from a URL before network I/O.
String detectPlatformName(String url) {
  if (isYouTubeUrl(url)) return 'YouTube';
  if (isInstagramUrl(url)) return 'Instagram';
  if (isFacebookUrl(url)) return 'Facebook';
  if (isTikTokUrl(url)) return 'TikTok';
  if (isTwitterUrl(url)) return 'X';
  if (isRedditUrl(url)) return 'Reddit';
  if (isPinterestUrl(url)) return 'Pinterest';
  if (isVimeoUrl(url)) return 'Vimeo';
  if (isThreadsUrl(url)) return 'Threads';
  if (isDailymotionUrl(url)) return 'Dailymotion';
  if (isStreamableUrl(url)) return 'Streamable';
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  if (host == 'drive.google.com') return 'Google Drive';
  if (host == 'dropbox.com' || host.endsWith('.dropbox.com')) return 'Dropbox';
  if (host == 'github.com' || host.endsWith('.githubusercontent.com')) return 'GitHub';
  if (host.startsWith('www.')) return host.substring(4);
  return host.isEmpty ? 'Web' : host;
}

/// Unified entry point for extracting downloadable media from ANY URL:
/// YouTube, Instagram, Facebook, TikTok, X/Twitter, Reddit, Pinterest, Vimeo,
/// Threads, Dailymotion, Streamable, HLS streams, direct files, or any website.
class MediaExtractorRegistry {
  MediaExtractorRegistry(
    this._dio, {
    required LinkResolver linkResolver,
    InstagramExtractor? instagramExtractor,
  }) : _instagram = instagramExtractor ?? InstagramExtractor(dio: _dio) {
    _dedicated = [
      YouTubeExtractor(),
      FacebookExtractor(_dio),
      TikTokExtractor(_dio),
      TwitterExtractor(_dio),
      RedditExtractor(_dio),
      PinterestExtractor(_dio),
      VimeoExtractor(_dio),
      ThreadsExtractor(_dio),
      DailymotionExtractor(_dio),
      StreamableExtractor(_dio),
    ];
    _generic = GenericWebExtractor(
      _dio,
      linkResolver: linkResolver,
      delegateEmbeddedUrl: (embedUrl, {cancelToken}) async {
        final uri = Uri.tryParse(embedUrl);
        if (uri == null) return null;
        for (final ext in _dedicated) {
          if (ext.canHandle(uri)) {
            return ext.extract(embedUrl, cancelToken: cancelToken);
          }
        }
        return null;
      },
    );
  }

  final Dio _dio;
  final InstagramExtractor _instagram;
  late final List<MediaExtractor> _dedicated;
  late final GenericWebExtractor _generic;

  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.isAbsolute || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw MediaExtractException('Please enter a valid http:// or https:// link.');
    }

    ExtractedMedia result;
    if (isInstagramUrl(url)) {
      result = await _extractInstagram(url, cancelToken: cancelToken, sniff: sniff);
    } else {
      final dedicated = _dedicated.where((e) => e.canHandle(uri)).firstOrNull;
      if (dedicated != null) {
        try {
          result = await dedicated.extract(url, cancelToken: cancelToken, sniff: sniff);
        } on DioException {
          rethrow;
        } on MediaExtractException {
          rethrow;
        } catch (e) {
          throw MediaExtractException('Failed to extract from ${dedicated.platformName}: $e');
        }
      } else {
        result = await _generic.extract(url, cancelToken: cancelToken, sniff: sniff);
      }
    }

    // Expand HLS master playlists into selectable resolution options (1080p, 720p, 480p...).
    return _expandHlsMasters(result, cancelToken: cancelToken);
  }

  Future<ExtractedMedia> _extractInstagram(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  }) async {
    InstagramBrowserFetch? browserFetch;
    if (sniff != null) {
      browserFetch = (uri, ua) async {
        final res = await sniff(uri, ua, cancelToken: cancelToken);
        if (res == null || res.cancelled) return null;
        var html = res.html;
        for (final m in res.media) {
          if (m.kind == 'video') {
            html += '<!--linkdrop-video:${m.url}-->';
            break;
          }
        }
        return html;
      };
    }

    const igHeaders = {
      'User-Agent': instagramDesktopUserAgent,
      'Referer': 'https://www.instagram.com/',
    };

    try {
      final target = await _instagram.resolveTarget(url, cancelToken: cancelToken);

      switch (target) {
        case InstagramPostTarget(:final post):
          final all = await _instagram.extractMedia(
            post,
            cancelToken: cancelToken,
            browserFetch: browserFetch,
          );
          final slide = instagramSlideIndex(url);
          final selected = slide != null && slide <= all.length && all.length > 1 ? [all[slide - 1]] : all;

          final items = <MediaItem>[];
          for (var i = 0; i < selected.length; i++) {
            final m = selected[i];
            final number = selected.length > 1 ? i + 1 : slide;
            final name = number == null ? 'instagram_${post.code}' : 'instagram_${post.code}_$number';
            items.add(
              MediaItem(
                label: selected.length > 1 ? 'Slide ${i + 1}' : (m.isVideo ? 'Video' : 'Photo'),
                suggestedFileName: name,
                thumbnailUrl: m.thumbnailUrl ?? (m.isVideo ? null : m.url),
                variants: [
                  MediaVariant(
                    id: 'ig_${post.code}_${i + 1}',
                    label: m.isVideo ? 'HD · MP4' : 'Photo · JPG',
                    url: m.url,
                    extension: m.extension,
                    mimeType: m.mimeType,
                    headers: igHeaders,
                  ),
                ],
              ),
            );
          }

          final caption = selected.firstOrNull?.title;
          return ExtractedMedia(
            title: caption != null && caption.isNotEmpty ? caption : 'Instagram ${post.kind == 'reel' ? 'Reel' : 'Post'}',
            author: selected.firstOrNull?.author,
            thumbnailUrl: items.firstOrNull?.thumbnailUrl,
            platform: 'Instagram',
            sourceUrl: slide != null ? '${post.canonicalUrl}?img_index=$slide' : post.canonicalUrl,
            items: items,
          );

        case InstagramStoryTarget(:final story):
          final all = await _instagram.extractStoryMedia(
            story,
            cancelToken: cancelToken,
            browserFetch: browserFetch,
          );
          final slug = sanitizeFileName(
            story.username ?? story.highlightId ?? 'story',
            fallback: 'story',
            maxBaseLength: 32,
          );

          final items = <MediaItem>[];
          for (var i = 0; i < all.length; i++) {
            final m = all[i];
            final suffix = m.id ?? '${i + 1}';
            final name = story.isHighlight ? 'instagram_highlight_${slug}_$suffix' : 'instagram_story_${slug}_$suffix';
            items.add(
              MediaItem(
                label: all.length > 1 ? 'Story ${i + 1}' : (m.isVideo ? 'Story Video' : 'Story Photo'),
                suggestedFileName: name,
                thumbnailUrl: m.thumbnailUrl ?? (m.isVideo ? null : m.url),
                variants: [
                  MediaVariant(
                    id: 'ig_story_${slug}_$suffix',
                    label: m.isVideo ? 'HD · MP4' : 'Photo · JPG',
                    url: m.url,
                    extension: m.extension,
                    mimeType: m.mimeType,
                    headers: igHeaders,
                  ),
                ],
              ),
            );
          }

          final author = all.firstOrNull?.author ?? (story.username != null ? '@${story.username}' : null);
          final title = story.isHighlight
              ? 'Instagram Highlight'
              : (author != null ? '$author Story' : 'Instagram Story');
          return ExtractedMedia(
            title: title,
            author: author,
            thumbnailUrl: items.firstOrNull?.thumbnailUrl,
            platform: 'Instagram',
            sourceUrl: story.canonicalUrl,
            items: items,
          );
      }
    } on InstagramExtractException catch (e) {
      throw MediaExtractException(e.message, requiresInstagramAuth: e.requiresAuth);
    }
  }

  Future<ExtractedMedia> _expandHlsMasters(
    ExtractedMedia media, {
    CancelToken? cancelToken,
  }) async {
    if (media.items.length != 1) return media;
    final item = media.items.first;
    final hlsOnly = item.variants.where((v) => v.isHls).toList();
    if (hlsOnly.isEmpty || item.variants.length > 2) return media;

    final masterCandidate = hlsOnly.first;
    try {
      final resp = await _dio.get<String>(
        masterCandidate.url,
        cancelToken: cancelToken,
        options: Options(
          validateStatus: (s) => s != null && s < 400,
          responseType: ResponseType.plain,
          headers: masterCandidate.headers,
        ),
      );
      final text = resp.data ?? '';
      if (!isHlsMasterPlaylist(text)) return media;

      final baseUri = resp.realUri;
      final parsed = parseHlsMaster(text, baseUri);
      if (parsed.isEmpty) return media;

      final expanded = <MediaVariant>[];
      final seenHeights = <int>{};
      for (var i = 0; i < parsed.length; i++) {
        final v = parsed[i];
        if (v.height != null && !seenHeights.add(v.height!)) continue;
        final audioPlaylist = parseHlsAudioRendition(text, baseUri, v.audioGroupId);
        final label = v.height != null
            ? '${v.height}p · HLS'
            : v.bandwidth != null
            ? '${(v.bandwidth! / 1000).round()}k · HLS'
            : 'Stream ${i + 1} · HLS';
        expanded.add(
          MediaVariant(
            id: '${masterCandidate.id}_$i',
            label: label,
            url: v.url,
            audioUrl: audioPlaylist,
            extension: 'mp4',
            mimeType: 'video/mp4',
            width: v.width,
            height: v.height,
            bitrate: v.bandwidth,
            isHls: true,
            headers: masterCandidate.headers,
            audioHeaders: masterCandidate.headers,
          ),
        );
      }

      if (expanded.isEmpty) return media;
      final nonHls = item.variants.where((v) => !v.isHls).toList();
      final combined = [...nonHls, ...expanded];
      return ExtractedMedia(
        title: media.title,
        author: media.author,
        thumbnailUrl: media.thumbnailUrl,
        duration: media.duration,
        platform: media.platform,
        sourceUrl: media.sourceUrl,
        items: [
          MediaItem(
            label: item.label,
            suggestedFileName: item.suggestedFileName,
            thumbnailUrl: item.thumbnailUrl,
            variants: combined,
          ),
        ],
      );
    } catch (_) {
      return media;
    }
  }
}
