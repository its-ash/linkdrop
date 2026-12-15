import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:dio/dio.dart';

import '../utils/share_parser.dart';

/// Desktop Chrome. Instagram only puts the post data into the page for desktop
/// browsers (and plain HTTP clients); a mobile browser UA gets an empty shell.
const instagramDesktopUserAgent =
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

/// Instagram answers `/share/...` links with an HTML page for browser UAs but
/// with a plain redirect for curl.
const _curlUserAgent = 'curl/8.7.1';

const _webAppId = '936619743392459';

class InstagramExtractException implements Exception {
  InstagramExtractException(this.message, {this.requiresAuth = false});
  final String message;
  final bool requiresAuth;

  @override
  String toString() => message;
}

/// Resolved Instagram resource target: either a post/reel/IGTV or a story/highlight.
sealed class InstagramTarget {
  const InstagramTarget();
}

final class InstagramPostTarget extends InstagramTarget {
  const InstagramPostTarget(this.post);
  final InstagramPost post;
}

final class InstagramStoryTarget extends InstagramTarget {
  const InstagramStoryTarget(this.story);
  final InstagramStory story;
}

/// One downloadable file inside a post or story (a carousel or story tray has several).
class InstagramMedia {
  const InstagramMedia({
    required this.url,
    required this.isVideo,
    this.id,
    this.thumbnailUrl,
    this.title,
    this.author,
  });

  final String url;
  final bool isVideo;
  final String? id;
  final String? thumbnailUrl;
  final String? title;
  final String? author;

  String get extension => isVideo ? 'mp4' : 'jpg';
  String get mimeType => isVideo ? 'video/mp4' : 'image/jpeg';

  @override
  String toString() => '${isVideo ? 'video' : 'image'} $url';
}

/// Loads a page in a real browser engine and returns its HTML (plus a
/// `<video>` src if one was playing). Used as the last resort; the app plugs in
/// a WebView, tests and tools leave it null.
typedef InstagramBrowserFetch = Future<String?> Function(Uri url, String userAgent);

/// Supplies local authenticated cookies (`sessionid=...; csrftoken=...`) for
/// authorized Instagram stories and private posts. Returns null when logged out.
typedef InstagramCookieProvider = Future<String?> Function();

/// Finds the direct CDN video/image URLs behind a public Instagram post, reel
/// or IGTV link.
///
/// Instagram changes its web app often, so several independent sources are
/// tried in order and the first one that yields media wins:
/// 1. the post page itself (`/p/CODE/`), which embeds the post JSON
///    (`xig_polaris_media`) for logged-out desktop browsers;
/// 2. the logged-out GraphQL post query (`media_id` variables);
/// 3. the older GraphQL shortcode query (`xdt_shortcode_media`);
/// 4. the embed page (`/embed/captioned/`, `contextJSON` / `gql_data`);
/// 5. the post page again with a curl UA (served a different variant);
/// 6. a real WebView ([browserFetch]), if provided.
class InstagramExtractor {
  InstagramExtractor({Dio? dio, this.browserFetch, this.cookieProvider, this.log})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 20),
            ),
          );

  static final InstagramExtractor instance = InstagramExtractor();

  final Dio _dio;
  InstagramBrowserFetch? browserFetch;
  InstagramCookieProvider? cookieProvider;

  /// Optional debug sink (the CLI tool prints it).
  void Function(String message)? log;

  /// Resolves an Instagram URL to either a post/reel/IGTV or a story/highlight.
  Future<InstagramTarget> resolveTarget(String url, {CancelToken? cancelToken}) async {
    final directPost = parseInstagramPost(url);
    if (directPost != null) return InstagramPostTarget(directPost);
    final directStory = parseInstagramStory(url);
    if (directStory != null) return InstagramStoryTarget(directStory);

    final rawCookies = await _loadCookies();
    for (final ua in [_curlUserAgent, instagramDesktopUserAgent]) {
      if (cancelToken?.isCancelled ?? false) {
        throw DioException.requestCancelled(requestOptions: RequestOptions(path: url), reason: 'canceled');
      }
      try {
        final response = await _dio.getUri<String>(
          Uri.parse(url),
          cancelToken: cancelToken,
          options: Options(
            followRedirects: true,
            maxRedirects: 8,
            validateStatus: (_) => true,
            responseType: ResponseType.plain,
            headers: {
              'User-Agent': ua,
              'Accept': 'text/html,*/*',
              if (rawCookies != null && rawCookies.isNotEmpty) 'Cookie': rawCookies,
            },
          ),
        );
        final realUrl = response.realUri.toString();
        final post =
            parseInstagramPost(realUrl) ??
            _postFromRedirects(response) ??
            _postFromHtml(response.data ?? '');
        if (post != null) return InstagramPostTarget(post);

        final story =
            parseInstagramStory(realUrl) ??
            _storyFromRedirects(response) ??
            _storyFromHtml(response.data ?? '');
        if (story != null) return InstagramStoryTarget(story);
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) rethrow;
        _log('share link ($ua): ${e.type.name}');
      }
    }
    throw InstagramExtractException(
      "Couldn't find a post or story in this Instagram link. It may be a profile or invalid link.",
    );
  }

  /// Works out which post a shared link points at. Handles plain post links
  /// directly and follows redirects for instagr.am / ig.me short links and
  /// `instagram.com/share/reel/ID` links (which the Instagram app shares).
  Future<InstagramPost> resolvePost(String url, {CancelToken? cancelToken}) async {
    final target = await resolveTarget(url, cancelToken: cancelToken);
    return switch (target) {
      InstagramPostTarget(:final post) => post,
      InstagramStoryTarget() => throw InstagramExtractException(
          'Sign in to Instagram to download stories you have access to.',
          requiresAuth: true,
        ),
    };
  }

  /// Extracts media for an Instagram story or highlight using the user's local
  /// authenticated Instagram session. Only stories the signed-in account is
  /// authorized to view can be fetched.
  Future<List<InstagramMedia>> extractStoryMedia(
    InstagramStory story, {
    CancelToken? cancelToken,
    InstagramBrowserFetch? browserFetch,
  }) async {
    final rawCookies = await _loadCookies();
    final session = _Session()..seedCookies(rawCookies);
    if (!session.isAuthenticated) {
      throw InstagramExtractException(
        'Sign in to Instagram to download stories you have access to.',
        requiresAuth: true,
      );
    }

    final effectiveBrowser = browserFetch ?? this.browserFetch;
    var sawSessionExpired = false;
    var sawPrivateUnauthorized = false;
    var sawEmptyTray = false;

    Future<List<InstagramMedia>?> attempt(
      String name,
      Future<List<InstagramMedia>?> Function() run,
    ) async {
      if (cancelToken?.isCancelled ?? false) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: story.canonicalUrl),
          reason: 'canceled',
        );
      }
      try {
        final media = await run();
        if (media != null && media.isNotEmpty) {
          _log('story:$name: ${media.length} item(s)');
          return media;
        }
        _log('story:$name: nothing');
      } on _LoginWall {
        sawSessionExpired = true;
        _log('story:$name: session expired');
      } on _PrivatePost {
        sawPrivateUnauthorized = true;
        _log('story:$name: private unauthorized');
      } on _EmptyStoryTray {
        sawEmptyTray = true;
        _log('story:$name: empty tray');
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) rethrow;
        _log('story:$name: ${e.type.name} ${e.response?.statusCode ?? ''}');
      } catch (e) {
        _log('story:$name: $e');
      }
      return null;
    }

    if (story.isHighlight) {
      final reelId = 'highlight:${story.highlightId}';
      final fromReel = await attempt(
        'highlight reels_media',
        () => _fromReelsMedia(
          session,
          reelId: reelId,
          referer: story.canonicalUrl,
          storyId: story.storyId,
          cancelToken: cancelToken,
        ),
      );
      if (fromReel != null) return fromReel;

      final fromPage = await attempt(
        'highlight page',
        () => _fromStoryPage(session, story, cancelToken),
      );
      if (fromPage != null) return fromPage;

      if (effectiveBrowser != null && !sawSessionExpired) {
        final fromWeb = await attempt(
          'highlight webview',
          () => _fromStoryBrowser(story, effectiveBrowser),
        );
        if (fromWeb != null) return fromWeb;
      }
    } else {
      final fallbackAuthor = story.username != null ? '@${story.username}' : null;

      if (story.storyId != null) {
        final fromInfo = await attempt(
          'media info',
          () => _fromStoryMediaInfo(
            session,
            story.storyId!,
            referer: story.canonicalUrl,
            fallbackAuthor: fallbackAuthor,
            cancelToken: cancelToken,
          ),
        );
        if (fromInfo != null) return fromInfo;
      }

      String? userId;
      if (story.username != null && story.username!.isNotEmpty) {
        try {
          final profile = await _fetchUserProfile(session, story.username!, cancelToken);
          if (profile != null) {
            userId = profile.userId;
            if (profile.isPrivate && !profile.followedByViewer && profile.userId != session.userId) {
              sawPrivateUnauthorized = true;
            }
          }
        } on _LoginWall {
          sawSessionExpired = true;
        } on DioException catch (e) {
          if (e.type == DioExceptionType.cancel) rethrow;
          _log('story:profile: ${e.type.name}');
        } catch (e) {
          _log('story:profile: $e');
        }
      }

      if (!sawPrivateUnauthorized && userId != null && userId.isNotEmpty) {
        final fromReels = await attempt(
          'reels_media',
          () => _fromReelsMedia(
            session,
            reelId: userId!,
            referer: story.canonicalUrl,
            storyId: story.storyId,
            fallbackAuthor: fallbackAuthor,
            cancelToken: cancelToken,
          ),
        );
        if (fromReels != null) return fromReels;

        final fromUserStory = await attempt(
          'user story feed',
          () => _fromUserStoryFeed(
            session,
            userId: userId!,
            referer: story.canonicalUrl,
            storyId: story.storyId,
            fallbackAuthor: fallbackAuthor,
            cancelToken: cancelToken,
          ),
        );
        if (fromUserStory != null) return fromUserStory;
      }

      if (!sawPrivateUnauthorized) {
        final fromPage = await attempt(
          'story page',
          () => _fromStoryPage(session, story, cancelToken),
        );
        if (fromPage != null) return fromPage;

        if (effectiveBrowser != null && !sawSessionExpired) {
          final fromWeb = await attempt(
            'story webview',
            () => _fromStoryBrowser(story, effectiveBrowser),
          );
          if (fromWeb != null) return fromWeb;
        }
      }
    }

    if (sawPrivateUnauthorized) {
      final who = story.username != null ? '@${story.username}' : 'this account';
      throw InstagramExtractException(
        'This account is private. Your signed-in Instagram account must follow $who to download their stories.',
      );
    }
    if (sawSessionExpired) {
      throw InstagramExtractException(
        'Your Instagram session expired or needs verification. Sign in again to continue.',
        requiresAuth: true,
      );
    }
    if (sawEmptyTray) {
      throw InstagramExtractException(
        story.storyId != null
            ? 'This story is no longer available. Stories expire after 24 hours.'
            : 'No active stories found${story.username != null ? ' for @${story.username}' : ''}.',
      );
    }
    throw InstagramExtractException(
      "Couldn't find downloadable media in this Instagram story. It may have expired, been deleted, or belong to a private account you don't follow.",
    );
  }

  /// Returns every media file of [post], best quality first per slot.
  Future<List<InstagramMedia>> extractMedia(
    InstagramPost post, {
    CancelToken? cancelToken,
    InstagramBrowserFetch? browserFetch,
  }) async {
    final effectiveBrowser = browserFetch ?? this.browserFetch;
    final session = _Session();
    var sawLoginWall = false;
    var sawPrivate = false;

    Future<List<InstagramMedia>?> attempt(String name, Future<List<InstagramMedia>?> Function() run) async {
      if (cancelToken?.isCancelled ?? false) {
        throw DioException.requestCancelled(requestOptions: RequestOptions(path: post.canonicalUrl), reason: 'canceled');
      }
      try {
        final media = await run();
        if (media != null && media.isNotEmpty) {
          _log('$name: ${media.length} item(s)');
          return media;
        }
        _log('$name: nothing');
      } on _LoginWall {
        sawLoginWall = true;
        _log('$name: login wall');
      } on _PrivatePost {
        sawPrivate = true;
        _log('$name: private');
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) rethrow;
        _log('$name: ${e.type.name} ${e.response?.statusCode ?? ''}');
      } catch (e) {
        _log('$name: $e');
      }
      return null;
    }

    final sources = <(String, Future<List<InstagramMedia>?> Function())>[
      ('post page', () => _fromPostPage(post, session, instagramDesktopUserAgent, cancelToken)),
      ('graphql media_id', () => _fromGraphqlMediaId(post, session, cancelToken)),
      ('graphql shortcode', () => _fromGraphqlShortcode(post, session, cancelToken)),
      ('embed page', () => _fromEmbed(post, cancelToken)),
      ('post page (curl)', () => _fromPostPage(post, session, _curlUserAgent, cancelToken)),
      if (effectiveBrowser != null) ('webview', () => _fromBrowser(post, effectiveBrowser)),
    ];
    for (final (name, run) in sources) {
      final media = await attempt(name, run);
      if (media != null) return media;
    }

    // Logged-out sources failed (private account or login wall). If the user
    // signed in to Instagram in-app, retry using their authorized session.
    final rawCookies = await _loadCookies();
    final authSession = _Session()..seedCookies(rawCookies);
    if (authSession.isAuthenticated) {
      var authExpired = false;
      var authPrivate = false;

      Future<List<InstagramMedia>?> authAttempt(
        String name,
        Future<List<InstagramMedia>?> Function() run,
      ) async {
        if (cancelToken?.isCancelled ?? false) {
          throw DioException.requestCancelled(
            requestOptions: RequestOptions(path: post.canonicalUrl),
            reason: 'canceled',
          );
        }
        try {
          final media = await run();
          if (media != null && media.isNotEmpty) {
            _log('auth:$name: ${media.length} item(s)');
            return media;
          }
          _log('auth:$name: nothing');
        } on _LoginWall {
          authExpired = true;
          _log('auth:$name: session expired');
        } on _PrivatePost {
          authPrivate = true;
          _log('auth:$name: private');
        } on DioException catch (e) {
          if (e.type == DioExceptionType.cancel) rethrow;
          _log('auth:$name: ${e.type.name} ${e.response?.statusCode ?? ''}');
        } catch (e) {
          _log('auth:$name: $e');
        }
        return null;
      }

      final authSources = <(String, Future<List<InstagramMedia>?> Function())>[
        ('media info', () => _fromPostMediaInfo(post, authSession, cancelToken)),
        ('post page', () => _fromPostPage(post, authSession, instagramDesktopUserAgent, cancelToken)),
      ];
      for (final (name, run) in authSources) {
        final media = await authAttempt(name, run);
        if (media != null) return media;
      }

      if (authExpired) {
        throw InstagramExtractException(
          'Your Instagram session expired or needs verification. Sign in again to continue.',
          requiresAuth: true,
        );
      }
      if (authPrivate || sawPrivate) {
        throw InstagramExtractException(
          'This post is private and your signed-in Instagram account does not have access to it.',
        );
      }
    }

    if (sawPrivate) {
      throw InstagramExtractException(
        'This post is private. Sign in to Instagram if your account follows this creator.',
        requiresAuth: true,
      );
    }
    if (sawLoginWall) {
      throw InstagramExtractException(
        'Instagram asked for a login. Sign in to Instagram or wait a few minutes and retry.',
        requiresAuth: true,
      );
    }
    throw InstagramExtractException(
      "Couldn't find the video in this post. It may be private, deleted, or age-restricted.",
    );
  }

  // --- sources ---------------------------------------------------------------

  Future<List<InstagramMedia>?> _fromPostPage(
    InstagramPost post,
    _Session session,
    String ua,
    CancelToken? cancelToken,
  ) async {
    final response = await _dio.getUri<String>(
      Uri.parse('https://www.instagram.com/p/${post.code}/'),
      cancelToken: cancelToken,
      options: Options(
        followRedirects: true,
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: {
          'User-Agent': ua,
          'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          'Accept-Language': 'en-US,en;q=0.9',
          'Sec-Fetch-Dest': 'document',
          'Sec-Fetch-Mode': 'navigate',
          'Sec-Fetch-Site': 'none',
          'Sec-Fetch-User': '?1',
          'Upgrade-Insecure-Requests': '1',
          if (session.cookieHeader.isNotEmpty) 'Cookie': session.cookieHeader,
        },
      ),
    );
    session.absorb(response);
    final html = response.data ?? '';
    session.readTokens(html);
    if (_isLoginRedirect(response.realUri)) throw _LoginWall();
    final code = post.code;
    final media = html.isEmpty ? const <InstagramMedia>[] : await Isolate.run(() => parseInstagramHtml(html, code));
    if (media.isEmpty && _looksPrivate(html)) throw _PrivatePost();
    return media;
  }

  /// yt-dlp's logged-out query: `PolarisLoggedOutDesktopWWWPostRootContentQuery`.
  Future<List<InstagramMedia>?> _fromGraphqlMediaId(
    InstagramPost post,
    _Session session,
    CancelToken? cancelToken,
  ) async {
    if (session.lsd == null) {
      await _fromPostPage(post, session, instagramDesktopUserAgent, cancelToken).catchError((_) => null);
    }
    final data = await _graphql(
      session,
      post,
      friendlyName: 'PolarisLoggedOutDesktopWWWPostRootContentQuery',
      docId: '27130156389949648',
      variables: {'media_id': shortcodeToMediaId(post.code)},
      cancelToken: cancelToken,
    );
    if (data == null) return null;
    final code = post.code;
    return Isolate.run(() => mediaFromAnyJson(data, code));
  }

  /// cobalt's query: `PolarisPostActionLoadPostQueryQuery`.
  Future<List<InstagramMedia>?> _fromGraphqlShortcode(
    InstagramPost post,
    _Session session,
    CancelToken? cancelToken,
  ) async {
    final data = await _graphql(
      session,
      post,
      friendlyName: 'PolarisPostActionLoadPostQueryQuery',
      docId: '8845758582119845',
      variables: {
        'shortcode': post.code,
        'fetch_tagged_user_count': null,
        'hoisted_comment_id': null,
        'hoisted_reply_id': null,
      },
      path: 'graphql/query',
      cancelToken: cancelToken,
    );
    if (data == null) return null;
    final code = post.code;
    return Isolate.run(() => mediaFromAnyJson(data, code));
  }

  Future<Object?> _graphql(
    _Session session,
    InstagramPost post, {
    required String friendlyName,
    required String docId,
    required Map<String, Object?> variables,
    String path = 'api/graphql',
    CancelToken? cancelToken,
  }) async {
    final lsd = session.lsd ?? _randomToken(11);
    final response = await _dio.postUri<String>(
      Uri.parse('https://www.instagram.com/$path'),
      cancelToken: cancelToken,
      data: {
        'av': '0',
        '__d': 'www',
        '__user': '0',
        '__a': '1',
        '__comet_req': '7',
        'lsd': lsd,
        'jazoest': session.jazoest ?? '2${100 + _rand(900)}',
        'fb_api_caller_class': 'RelayModern',
        'fb_api_req_friendly_name': friendlyName,
        'server_timestamps': 'true',
        'variables': jsonEncode(variables),
        'doc_id': docId,
      },
      options: Options(
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        contentType: Headers.formUrlEncodedContentType,
        headers: {
          'User-Agent': instagramDesktopUserAgent,
          'Accept': '*/*',
          'Accept-Language': 'en-US,en;q=0.9',
          'Origin': 'https://www.instagram.com',
          'Referer': 'https://www.instagram.com/p/${post.code}/',
          'X-IG-App-ID': session.appId ?? _webAppId,
          'X-ASBD-ID': '359341',
          'X-IG-WWW-Claim': '0',
          'X-FB-LSD': lsd,
          'X-FB-Friendly-Name': friendlyName,
          'X-Requested-With': 'XMLHttpRequest',
          'Sec-Fetch-Dest': 'empty',
          'Sec-Fetch-Mode': 'cors',
          'Sec-Fetch-Site': 'same-origin',
          if (session.csrf != null) 'X-CSRFToken': session.csrf,
          if (session.cookieHeader.isNotEmpty) 'Cookie': session.cookieHeader,
        },
      ),
    );
    session.absorb(response);
    final body = (response.data ?? '').replaceFirst(RegExp(r'^for\s*\(;;\);'), '').trim();
    if (body.contains('"require_login":true')) throw _LoginWall();
    if (!body.startsWith('{')) return null;
    final json = jsonDecode(body);
    if (json is Map && json['errors'] != null && json['data'] == null) {
      final errors = jsonEncode(json['errors']);
      _log('graphql errors: ${errors.length > 160 ? errors.substring(0, 160) : errors}');
    }
    return json;
  }

  Future<List<InstagramMedia>?> _fromEmbed(InstagramPost post, CancelToken? cancelToken) async {
    final response = await _dio.getUri<String>(
      Uri.parse('https://www.instagram.com/p/${post.code}/embed/captioned/'),
      cancelToken: cancelToken,
      options: Options(
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: {
          'User-Agent': instagramDesktopUserAgent,
          'Accept': 'text/html,application/xhtml+xml,*/*;q=0.8',
          'Accept-Language': 'en-US,en;q=0.9',
          'Sec-Fetch-Dest': 'iframe',
          'Sec-Fetch-Mode': 'navigate',
          'Sec-Fetch-Site': 'cross-site',
          'Referer': 'https://www.google.com/',
        },
      ),
    );
    final html = response.data ?? '';
    final code = post.code;
    return html.isEmpty ? const [] : Isolate.run(() => parseInstagramHtml(html, code));
  }

  Future<List<InstagramMedia>?> _fromBrowser(InstagramPost post, InstagramBrowserFetch fetch) async {
    final html = await fetch(Uri.parse(post.canonicalUrl), instagramDesktopUserAgent);
    if (html == null || html.isEmpty) return null;
    final code = post.code;
    final media = await Isolate.run(() => parseInstagramHtml(html, code));
    if (media.isNotEmpty) return media;
    // The fetcher may append the playing <video> src as a marker line.
    final src = RegExp(r'<!--linkdrop-video:(https?://[^\s>]+)-->').firstMatch(html)?.group(1);
    if (src != null) return [InstagramMedia(url: src, isVideo: true)];
    return null;
  }

  // --- authenticated sources (stories, highlights & authorized private posts) ---

  Future<String?> _loadCookies() async {
    final provider = cookieProvider;
    if (provider == null) return null;
    try {
      final raw = await provider();
      return (raw != null && raw.trim().isNotEmpty) ? raw.trim() : null;
    } catch (_) {
      return null;
    }
  }

  Map<String, String> _authApiHeaders(_Session session, {String referer = 'https://www.instagram.com/'}) => {
    'User-Agent': instagramDesktopUserAgent,
    'Accept': '*/*',
    'Accept-Language': 'en-US,en;q=0.9',
    'Origin': 'https://www.instagram.com',
    'Referer': referer,
    'X-IG-App-ID': session.appId ?? _webAppId,
    'X-ASBD-ID': '359341',
    'X-IG-WWW-Claim': '0',
    'X-Requested-With': 'XMLHttpRequest',
    'Sec-Fetch-Dest': 'empty',
    'Sec-Fetch-Mode': 'cors',
    'Sec-Fetch-Site': 'same-origin',
    if (session.csrf != null && session.csrf!.isNotEmpty) 'X-CSRFToken': session.csrf!,
    if (session.cookieHeader.isNotEmpty) 'Cookie': session.cookieHeader,
  };

  Object? _decodeAuthApiJson(Response<String> response) {
    final body = (response.data ?? '').replaceFirst(RegExp(r'^for\s*\(;;\);'), '').trim();
    if (response.statusCode == 401 || _isLoginRedirect(response.realUri)) {
      throw _LoginWall();
    }
    if (body.contains('"require_login":true') ||
        body.contains('"login_required"') ||
        body.contains('"checkpoint_required"') ||
        body.contains('"challenge_required"')) {
      throw _LoginWall();
    }
    if (response.statusCode == 403 || body.contains('Not authorized to view user')) {
      throw _PrivatePost();
    }
    if (!body.startsWith('{') && !body.startsWith('[')) return null;
    return jsonDecode(body);
  }

  Future<List<InstagramMedia>?> _fromPostMediaInfo(
    InstagramPost post,
    _Session session,
    CancelToken? cancelToken,
  ) async {
    final String mediaId;
    try {
      mediaId = shortcodeToMediaId(post.code);
    } on FormatException {
      return null;
    }
    final response = await _dio.getUri<String>(
      Uri.parse('https://www.instagram.com/api/v1/media/$mediaId/info/'),
      cancelToken: cancelToken,
      options: Options(
        followRedirects: true,
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: _authApiHeaders(session, referer: post.canonicalUrl),
      ),
    );
    session.absorb(response);
    final decoded = _decodeAuthApiJson(response);
    if (decoded == null) return null;
    final code = post.code;
    return Isolate.run(() => mediaFromAnyJson(decoded, code));
  }

  Future<List<InstagramMedia>?> _fromStoryMediaInfo(
    _Session session,
    String storyId, {
    required String referer,
    String? fallbackAuthor,
    CancelToken? cancelToken,
  }) async {
    final response = await _dio.getUri<String>(
      Uri.parse('https://www.instagram.com/api/v1/media/$storyId/info/'),
      cancelToken: cancelToken,
      options: Options(
        followRedirects: true,
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: _authApiHeaders(session, referer: referer),
      ),
    );
    session.absorb(response);
    final decoded = _decodeAuthApiJson(response);
    if (decoded == null) return null;
    return Isolate.run(
      () => parseInstagramStoryItems(decoded, storyId: storyId, fallbackAuthor: fallbackAuthor),
    );
  }

  Future<_UserProfile?> _fetchUserProfile(
    _Session session,
    String username,
    CancelToken? cancelToken,
  ) async {
    final resp = await _dio.getUri<String>(
      Uri.parse('https://www.instagram.com/api/v1/users/web_profile_info/?username=${Uri.encodeQueryComponent(username)}'),
      cancelToken: cancelToken,
      options: Options(
        followRedirects: true,
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: _authApiHeaders(session, referer: 'https://www.instagram.com/$username/'),
      ),
    );
    session.absorb(resp);
    final decoded = _decodeAuthApiJson(resp);
    if (decoded is Map) {
      final data = decoded['data'];
      final user = data is Map ? data['user'] : decoded['user'];
      if (user is Map) {
        final id = user['id']?.toString();
        if (id != null && id.isNotEmpty) {
          return _UserProfile(
            userId: id,
            isPrivate: user['is_private'] == true,
            followedByViewer: user['followed_by_viewer'] == true,
          );
        }
      }
    }

    // Fallback: inspect authenticated profile HTML for numeric user id.
    final pageResp = await _dio.getUri<String>(
      Uri.parse('https://www.instagram.com/$username/'),
      cancelToken: cancelToken,
      options: Options(
        followRedirects: true,
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: {
          'User-Agent': instagramDesktopUserAgent,
          'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          'Accept-Language': 'en-US,en;q=0.9',
          if (session.cookieHeader.isNotEmpty) 'Cookie': session.cookieHeader,
        },
      ),
    );
    session.absorb(pageResp);
    if (_isLoginRedirect(pageResp.realUri)) throw _LoginWall();
    final html = pageResp.data ?? '';
    session.readTokens(html);
    final idMatch =
        RegExp(r'"profilePage_(\d+)"').firstMatch(html) ??
        RegExp(r'"target_id":"(\d+)"').firstMatch(html) ??
        RegExp('"id":"(\\d+)","username":"${RegExp.escape(username)}"', caseSensitive: false).firstMatch(html);
    final userId = idMatch?.group(1);
    if (userId == null) return null;
    return _UserProfile(
      userId: userId,
      isPrivate: html.contains('"is_private":true'),
      followedByViewer: html.contains('"followed_by_viewer":true'),
    );
  }

  Future<List<InstagramMedia>?> _fromReelsMedia(
    _Session session, {
    required String reelId,
    required String referer,
    String? storyId,
    String? fallbackAuthor,
    CancelToken? cancelToken,
  }) async {
    final response = await _dio.getUri<String>(
      Uri.parse('https://www.instagram.com/api/v1/feed/reels_media/?reel_ids=${Uri.encodeQueryComponent(reelId)}'),
      cancelToken: cancelToken,
      options: Options(
        followRedirects: true,
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: _authApiHeaders(session, referer: referer),
      ),
    );
    session.absorb(response);
    final decoded = _decodeAuthApiJson(response);
    if (decoded == null) return null;
    final items = await Isolate.run(
      () => parseInstagramStoryItems(decoded, storyId: storyId, fallbackAuthor: fallbackAuthor),
    );
    if (items.isEmpty && decoded is Map && (decoded.containsKey('reels_media') || decoded.containsKey('reels'))) {
      throw _EmptyStoryTray();
    }
    return items;
  }

  Future<List<InstagramMedia>?> _fromUserStoryFeed(
    _Session session, {
    required String userId,
    required String referer,
    String? storyId,
    String? fallbackAuthor,
    CancelToken? cancelToken,
  }) async {
    final response = await _dio.getUri<String>(
      Uri.parse('https://www.instagram.com/api/v1/feed/user/$userId/story/'),
      cancelToken: cancelToken,
      options: Options(
        followRedirects: true,
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: _authApiHeaders(session, referer: referer),
      ),
    );
    session.absorb(response);
    final decoded = _decodeAuthApiJson(response);
    if (decoded == null) return null;
    final items = await Isolate.run(
      () => parseInstagramStoryItems(decoded, storyId: storyId, fallbackAuthor: fallbackAuthor),
    );
    if (items.isEmpty && decoded is Map && decoded.containsKey('reel')) {
      throw _EmptyStoryTray();
    }
    return items;
  }

  Future<List<InstagramMedia>?> _fromStoryPage(
    _Session session,
    InstagramStory story,
    CancelToken? cancelToken,
  ) async {
    final response = await _dio.getUri<String>(
      Uri.parse(story.canonicalUrl),
      cancelToken: cancelToken,
      options: Options(
        followRedirects: true,
        validateStatus: (_) => true,
        responseType: ResponseType.plain,
        headers: {
          'User-Agent': instagramDesktopUserAgent,
          'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          'Accept-Language': 'en-US,en;q=0.9',
          'Sec-Fetch-Dest': 'document',
          'Sec-Fetch-Mode': 'navigate',
          'Sec-Fetch-Site': 'none',
          'Sec-Fetch-User': '?1',
          'Upgrade-Insecure-Requests': '1',
          if (session.cookieHeader.isNotEmpty) 'Cookie': session.cookieHeader,
        },
      ),
    );
    session.absorb(response);
    if (_isLoginRedirect(response.realUri)) throw _LoginWall();
    final html = response.data ?? '';
    session.readTokens(html);
    if (html.isEmpty) return const [];
    final storyId = story.storyId;
    final fallbackAuthor = story.username != null ? '@${story.username}' : null;
    return Isolate.run(() => parseInstagramStoryHtml(html, storyId: storyId, fallbackAuthor: fallbackAuthor));
  }

  Future<List<InstagramMedia>?> _fromStoryBrowser(
    InstagramStory story,
    InstagramBrowserFetch fetch,
  ) async {
    final html = await fetch(Uri.parse(story.canonicalUrl), instagramDesktopUserAgent);
    if (html == null || html.isEmpty) return null;
    final storyId = story.storyId;
    final fallbackAuthor = story.username != null ? '@${story.username}' : null;
    final media = await Isolate.run(
      () => parseInstagramStoryHtml(html, storyId: storyId, fallbackAuthor: fallbackAuthor),
    );
    if (media.isNotEmpty) return media;
    final src = RegExp(r'<!--linkdrop-video:(https?://[^\s>]+)-->').firstMatch(html)?.group(1);
    if (src != null) return [InstagramMedia(url: src, isVideo: true, id: storyId, author: fallbackAuthor)];
    return null;
  }

  // --- helpers ---------------------------------------------------------------

  InstagramPost? _postFromRedirects(Response<Object?> response) {
    for (final r in response.redirects.reversed) {
      final post = parseInstagramPost(r.location.toString());
      if (post != null) return post;
    }
    return null;
  }

  InstagramStory? _storyFromRedirects(Response<Object?> response) {
    for (final r in response.redirects.reversed) {
      final story = parseInstagramStory(r.location.toString());
      if (story != null) return story;
    }
    return null;
  }

  InstagramPost? _postFromHtml(String html) {
    for (final pattern in [
      RegExp(r'<meta[^>]+property="og:url"[^>]+content="([^"]+)"'),
      RegExp(r'<link[^>]+rel="canonical"[^>]+href="([^"]+)"'),
      RegExp(r'instagram\.com(?:\\?/[A-Za-z0-9_.]+)?\\?/(?:p|reel|reels|tv)\\?/[A-Za-z0-9_-]+'),
    ]) {
      final m = pattern.firstMatch(html);
      if (m == null) continue;
      var raw = (m.groupCount >= 1 ? m.group(1) : m.group(0))!.replaceAll(r'\/', '/');
      if (!raw.startsWith('http')) raw = 'https://www.$raw/';
      final post = parseInstagramPost(raw);
      if (post != null) return post;
    }
    return null;
  }

  InstagramStory? _storyFromHtml(String html) {
    for (final pattern in [
      RegExp(r'<meta[^>]+property="og:url"[^>]+content="([^"]+)"'),
      RegExp(r'<link[^>]+rel="canonical"[^>]+href="([^"]+)"'),
      RegExp(r'instagram\.com\\?/stories\\?/(?:highlights\\?/\d+|[A-Za-z0-9_.]+(?:\\?/\d+)?)'),
    ]) {
      final m = pattern.firstMatch(html);
      if (m == null) continue;
      var raw = (m.groupCount >= 1 ? m.group(1) : m.group(0))!.replaceAll(r'\/', '/');
      if (!raw.startsWith('http')) raw = 'https://www.$raw/';
      final story = parseInstagramStory(raw);
      if (story != null) return story;
    }
    return null;
  }

  bool _isLoginRedirect(Uri uri) => uri.path.startsWith('/accounts/login') || uri.path.startsWith('/challenge');

  bool _looksPrivate(String html) =>
      html.contains('polaris.privatePostPage') || html.contains('"is_private":true,"is_verified"');

  void _log(String message) => log?.call(message);
}

class _UserProfile {
  const _UserProfile({
    required this.userId,
    required this.isPrivate,
    required this.followedByViewer,
  });

  final String userId;
  final bool isPrivate;
  final bool followedByViewer;
}

/// Cookies and page tokens carried between requests of one extraction.
class _Session {
  final Map<String, String> cookies = {};
  String? lsd;
  String? csrf;
  String? appId;
  String? jazoest;

  bool get isAuthenticated => (cookies['sessionid']?.isNotEmpty ?? false);
  String? get userId => cookies['ds_user_id'];
  String get cookieHeader => cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');

  void seedCookies(String? rawCookieHeader) {
    if (rawCookieHeader == null || rawCookieHeader.isEmpty) return;
    for (final part in rawCookieHeader.split(';')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final key = part.substring(0, eq).trim();
      final value = part.substring(eq + 1).trim();
      if (key.isEmpty || value.isEmpty || value == '""') continue;
      cookies[key] = value;
    }
    csrf = cookies['csrftoken'] ?? csrf;
  }

  void absorb(Response<Object?> response) {
    for (final raw in response.headers.map['set-cookie'] ?? const <String>[]) {
      final pair = raw.split(';').first;
      final eq = pair.indexOf('=');
      if (eq <= 0) continue;
      final value = pair.substring(eq + 1).trim();
      if (value.isEmpty || value == '""') continue;
      cookies[pair.substring(0, eq).trim()] = value;
    }
    csrf = cookies['csrftoken'] ?? csrf;
  }

  void readTokens(String html) {
    lsd ??= RegExp(r'\["LSD",\[\],\{"token":"([^"]+)"').firstMatch(html)?.group(1);
    final pageCsrf = RegExp(r'"csrf_token":"([^"]+)"').firstMatch(html)?.group(1);
    if (pageCsrf != null) {
      csrf ??= pageCsrf;
      cookies.putIfAbsent('csrftoken', () => pageCsrf);
    }
    appId ??= RegExp(r'"appId":"(\d+)"').firstMatch(html)?.group(1);
    jazoest ??= RegExp(r'jazoest=(\d+)').firstMatch(html)?.group(1);
    final deviceId = RegExp(r'"device_id":"([^"]+)"').firstMatch(html)?.group(1);
    final machineId = RegExp(r'"machine_id":"([^"]+)"').firstMatch(html)?.group(1);
    if (deviceId != null) cookies.putIfAbsent('ig_did', () => deviceId);
    if (machineId != null) cookies.putIfAbsent('mid', () => machineId);
    cookies.putIfAbsent('ig_nrcb', () => '1');
  }
}

class _LoginWall implements Exception {}

class _PrivatePost implements Exception {}

class _EmptyStoryTray implements Exception {}

int _seed = DateTime.now().microsecondsSinceEpoch;
int _rand(int max) {
  _seed = (_seed * 1103515245 + 12345) & 0x7fffffff;
  return _seed % max;
}

String _randomToken(int length) {
  const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-';
  return List.generate(length, (_) => chars[_rand(chars.length)]).join();
}

// --- pure parsing (unit-tested) ------------------------------------------------

const _shortcodeAlphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';

/// Instagram's numeric media id (pk) for a post shortcode.
String shortcodeToMediaId(String shortcode) {
  // Private-post shortcodes carry 28 extra characters after the real code.
  final code = shortcode.length > 28 ? shortcode.substring(0, shortcode.length - 28) : shortcode;
  var id = BigInt.zero;
  final base = BigInt.from(64);
  for (final ch in code.split('')) {
    final digit = _shortcodeAlphabet.indexOf(ch);
    if (digit < 0) throw FormatException('Bad shortcode character: $ch');
    id = id * base + BigInt.from(digit);
  }
  return id.toString();
}

/// Finds the media of post [shortcode] in an Instagram HTML page: JSON script
/// blocks first, then loose regexes for older/odd page variants.
List<InstagramMedia> parseInstagramHtml(String html, String shortcode) {
  if (html.isEmpty) return const [];
  final scripts = RegExp(
    r'<script[^>]*type="application/json"[^>]*>(.*?)</script>',
    dotAll: true,
  ).allMatches(html);
  for (final m in scripts) {
    final text = m.group(1)!;
    if (!text.contains('video_versions') &&
        !text.contains('image_versions2') &&
        !text.contains('video_url') &&
        !text.contains('display_url')) {
      continue;
    }
    try {
      final media = mediaFromAnyJson(jsonDecode(text), shortcode);
      if (media.isNotEmpty) return media;
    } catch (_) {}
  }

  // Embed pages carry the post as an escaped JSON string in `contextJSON`.
  final ctxAt = html.indexOf('"contextJSON":"');
  if (ctxAt >= 0) {
    final literal = readJsonValueAt(html, ctxAt + '"contextJSON":'.length);
    if (literal != null) {
      try {
        final media = mediaFromAnyJson(jsonDecode(jsonDecode(literal) as String), shortcode);
        if (media.isNotEmpty) return media;
      } catch (_) {}
    }
  }

  // Any JSON object literal that holds the media keys.
  for (final key in ['"video_versions":', '"carousel_media":', '"video_url":']) {
    var at = html.indexOf(key);
    while (at >= 0) {
      final value = readJsonValueAt(html, at + key.length);
      if (value != null) {
        try {
          final decoded = jsonDecode(value);
          final media = key == '"video_versions":'
              ? _bestVideo(decoded)
              : key == '"carousel_media":'
              ? _fromCarousel(decoded)
              : (decoded is String && decoded.startsWith('http') ? [InstagramMedia(url: decoded, isVideo: true)] : null);
          if (media != null && media.isNotEmpty) return media;
        } catch (_) {}
      }
      at = html.indexOf(key, at + key.length);
    }
  }

  final ogVideo = RegExp(
    r'<meta[^>]+property="og:video(?::secure_url)?"[^>]+content="([^"]+)"',
  ).firstMatch(html)?.group(1);
  if (ogVideo != null) return [InstagramMedia(url: _unescapeHtml(ogVideo), isVideo: true)];
  return const [];
}

/// Walks any decoded JSON for the media object of [shortcode] in either API
/// shape: the new one (`video_versions`, `image_versions2`, `carousel_media`)
/// or the old GraphQL one (`video_url`, `display_url`, `edge_sidecar_to_children`).
List<InstagramMedia> mediaFromAnyJson(Object? json, String shortcode) {
  Map<String, Object?>? best;
  var bestScore = 0;

  void consider(Map<String, Object?> node) {
    final hasMedia =
        node.containsKey('video_versions') ||
        node.containsKey('carousel_media') ||
        node.containsKey('image_versions2') ||
        node.containsKey('video_url') ||
        node.containsKey('edge_sidecar_to_children') ||
        node.containsKey('display_url');
    if (!hasMedia) return;
    final code = node['code'] ?? node['shortcode'];
    var score = 1;
    if (code == shortcode) score += 10;
    if (node['video_versions'] is List || node['video_url'] is String) score += 2;
    if (node['carousel_media'] is List || node['edge_sidecar_to_children'] is Map) score += 3;
    if (score > bestScore) {
      bestScore = score;
      best = node;
    }
  }

  void walk(Object? o, int depth) {
    if (depth > 60) return;
    if (o is Map) {
      final map = o.cast<String, Object?>();
      // Preferred, well-known containers.
      final polaris = map['xig_polaris_media'];
      if (polaris is Map && polaris['if_not_gated_logged_out'] is Map) {
        consider((polaris['if_not_gated_logged_out'] as Map).cast<String, Object?>());
      }
      for (final key in ['xdt_shortcode_media', 'shortcode_media']) {
        if (map[key] is Map) consider((map[key] as Map).cast<String, Object?>());
      }
      consider(map);
      for (final v in map.values) {
        walk(v, depth + 1);
      }
    } else if (o is List) {
      for (final v in o) {
        walk(v, depth + 1);
      }
    }
  }

  walk(json, 0);
  final node = best;
  if (node == null) return const [];
  return mediaFromNode(node);
}

/// Media of one post or story node, in either API shape.
List<InstagramMedia> mediaFromNode(Map<String, Object?> node) {
  final thumb = _bestImage(node['image_versions2'])?.url ??
      (node['display_url'] is String ? node['display_url'] as String : null);
  final author = _extractAuthor(node);
  final title = _extractCaption(node);
  final itemId = _extractMediaPk(node);

  InstagramMedia decorate(InstagramMedia m) => InstagramMedia(
        url: m.url,
        isVideo: m.isVideo,
        id: m.id ?? itemId,
        thumbnailUrl: m.thumbnailUrl ?? thumb,
        title: m.title ?? title,
        author: m.author ?? author,
      );

  final carousel = _fromCarousel(node['carousel_media']);
  if (carousel != null && carousel.isNotEmpty) {
    return carousel.map(decorate).toList();
  }

  final sidecar = node['edge_sidecar_to_children'];
  if (sidecar is Map && sidecar['edges'] is List) {
    final items = <InstagramMedia>[];
    for (final edge in sidecar['edges'] as List) {
      final child = edge is Map ? edge['node'] : null;
      if (child is Map) items.addAll(mediaFromNode(child.cast<String, Object?>()));
    }
    if (items.isNotEmpty) return items.map(decorate).toList();
  }

  final video = _bestVideo(node['video_versions']);
  if (video != null) return video.map(decorate).toList();
  final videoUrl = node['video_url'];
  if (videoUrl is String && videoUrl.startsWith('http')) {
    return [decorate(InstagramMedia(url: videoUrl, isVideo: true))];
  }

  final image = _bestImage(node['image_versions2']);
  if (image != null) return [decorate(image)];
  final displayUrl = node['display_url'];
  if (displayUrl is String && displayUrl.startsWith('http')) {
    return [decorate(InstagramMedia(url: displayUrl, isVideo: false))];
  }
  return const [];
}

String? _extractMediaPk(Map<String, Object?> node) {
  final pk = node['pk'] ?? node['id'];
  if (pk == null) return null;
  final raw = pk.toString().trim();
  if (raw.isEmpty) return null;
  final head = raw.split('_').first;
  return RegExp(r'^\d+$').hasMatch(head) ? head : null;
}

/// Extracts story items from Instagram's story JSON payloads
/// (`media/{id}/info`, `feed/reels_media`, `feed/user/{id}/story`, or embedded
/// `xdt_api__v1__feed__reels_media` blocks).
///
/// When [storyId] is provided, only the item matching that story ID is returned.
List<InstagramMedia> parseInstagramStoryItems(
  Object? json, {
  String? storyId,
  String? fallbackAuthor,
}) {
  final results = <InstagramMedia>[];
  final seenKeys = <String>{};

  void addStoryItem(Map<String, Object?> item, String? reelAuthor) {
    final parsed = mediaFromNode(item);
    if (parsed.isEmpty) return;
    final m = parsed.first;
    final normalizedId = m.id ?? _extractMediaPk(item);
    final key = normalizedId ?? m.url;
    if (!seenKeys.add(key)) return;
    results.add(
      InstagramMedia(
        url: m.url,
        isVideo: m.isVideo,
        id: normalizedId,
        thumbnailUrl: m.thumbnailUrl,
        title: m.title,
        author: m.author ?? reelAuthor ?? fallbackAuthor,
      ),
    );
  }

  void inspectReel(Map<String, Object?> reel) {
    final reelAuthor = _extractAuthor(reel);
    final items = reel['items'];
    if (items is List) {
      for (final child in items) {
        if (child is Map) {
          addStoryItem(child.cast<String, Object?>(), reelAuthor);
        }
      }
    }
  }

  void walk(Object? o, int depth) {
    if (depth > 40) return;
    if (o is Map) {
      final map = o.cast<String, Object?>();
      final reelsMedia = map['reels_media'];
      if (reelsMedia is List) {
        for (final reel in reelsMedia) {
          if (reel is Map) inspectReel(reel.cast<String, Object?>());
        }
      }
      final reelsMap = map['reels'];
      if (reelsMap is Map) {
        for (final reel in reelsMap.values) {
          if (reel is Map) inspectReel(reel.cast<String, Object?>());
        }
      }
      final singleReel = map['reel'];
      if (singleReel is Map) {
        inspectReel(singleReel.cast<String, Object?>());
      }
      final directItems = map['items'];
      if (directItems is List && !map.containsKey('reels_media') && !map.containsKey('reels')) {
        inspectReel(map);
      }
      for (final entry in map.entries) {
        if (entry.key == 'reels_media' || entry.key == 'reels' || entry.key == 'reel' || entry.key == 'items') {
          continue;
        }
        walk(entry.value, depth + 1);
      }
    } else if (o is List) {
      for (final v in o) {
        walk(v, depth + 1);
      }
    }
  }

  walk(json, 0);
  if (storyId != null && storyId.isNotEmpty) {
    final target = storyId.split('_').first;
    final matched = results.where((m) => m.id == target).toList();
    return matched;
  }
  return results;
}

/// Scans an Instagram story HTML page for embedded story JSON script blocks.
List<InstagramMedia> parseInstagramStoryHtml(
  String html, {
  String? storyId,
  String? fallbackAuthor,
}) {
  if (html.isEmpty) return const [];
  final scripts = RegExp(
    r'<script[^>]*type="application/json"[^>]*>(.*?)</script>',
    dotAll: true,
  ).allMatches(html);
  for (final m in scripts) {
    final text = m.group(1)!;
    if (!text.contains('reels_media') &&
        !text.contains('video_versions') &&
        !text.contains('image_versions2')) {
      continue;
    }
    try {
      final items = parseInstagramStoryItems(
        jsonDecode(text),
        storyId: storyId,
        fallbackAuthor: fallbackAuthor,
      );
      if (items.isNotEmpty) return items;
    } catch (_) {}
  }
  return const [];
}

String? _extractAuthor(Map<String, Object?> node) {
  final user = node['user'] ?? node['owner'];
  if (user is Map) {
    final name = user['username']?.toString();
    if (name != null && name.isNotEmpty) return '@$name';
  }
  return null;
}

String? _extractCaption(Map<String, Object?> node) {
  final cap = node['caption'];
  if (cap is Map && cap['text'] is String) {
    final t = (cap['text'] as String).trim();
    if (t.isNotEmpty) return t.split('\n').first.trim();
  }
  final edges = (node['edge_media_to_caption'] as Map?)?['edges'];
  if (edges is List && edges.isNotEmpty) {
    final first = edges.first;
    if (first is Map) {
      final nodeMap = first['node'];
      final text = nodeMap is Map ? nodeMap['text'] : null;
      if (text is String && text.trim().isNotEmpty) return text.trim().split('\n').first.trim();
    }
  }
  return null;
}

List<InstagramMedia>? _fromCarousel(Object? carousel) {
  if (carousel is! List) return null;
  final items = <InstagramMedia>[];
  for (final child in carousel) {
    if (child is Map) {
      final media = mediaFromNode(child.cast<String, Object?>());
      if (media.isNotEmpty) items.add(media.first);
    }
  }
  return items;
}

/// The largest progressive MP4 (with audio) from a `video_versions` list.
List<InstagramMedia>? _bestVideo(Object? versions) {
  if (versions is! List || versions.isEmpty) return null;
  Map? best;
  var bestPixels = -1;
  for (final v in versions) {
    if (v is! Map || v['url'] is! String) continue;
    final pixels = ((v['width'] as num?) ?? 0) * ((v['height'] as num?) ?? 0);
    // Ties keep the first entry, which Instagram lists as the best one.
    if (pixels > bestPixels) {
      bestPixels = pixels.toInt();
      best = v;
    }
  }
  if (best == null) return null;
  return [InstagramMedia(url: best['url'] as String, isVideo: true)];
}

InstagramMedia? _bestImage(Object? imageVersions) {
  final candidates = imageVersions is Map ? imageVersions['candidates'] : null;
  if (candidates is! List || candidates.isEmpty) return null;
  Map? best;
  var bestPixels = -1;
  for (final c in candidates) {
    if (c is! Map || c['url'] is! String) continue;
    final pixels = (((c['width'] as num?) ?? 0) * ((c['height'] as num?) ?? 0)).toInt();
    if (pixels > bestPixels) {
      bestPixels = pixels;
      best = c;
    }
  }
  return best == null ? null : InstagramMedia(url: best['url'] as String, isVideo: false);
}

/// Returns the raw JSON text of the value (object, array, string, number,
/// literal) that starts at or after [start] in [s], or null.
String? readJsonValueAt(String s, int start) {
  var i = start;
  while (i < s.length && (s[i] == ' ' || s[i] == '\n' || s[i] == '\t' || s[i] == '\r')) {
    i++;
  }
  if (i >= s.length) return null;
  final first = s[i];
  if (first == '"') {
    var j = i + 1;
    while (j < s.length) {
      final c = s[j];
      if (c == r'\') {
        j += 2;
        continue;
      }
      if (c == '"') return s.substring(i, j + 1);
      j++;
    }
    return null;
  }
  if (first == '{' || first == '[') {
    var depth = 0;
    var inString = false;
    for (var j = i; j < s.length; j++) {
      final c = s[j];
      if (inString) {
        if (c == r'\') {
          j++;
        } else if (c == '"') {
          inString = false;
        }
        continue;
      }
      if (c == '"') {
        inString = true;
      } else if (c == '{' || c == '[') {
        depth++;
      } else if (c == '}' || c == ']') {
        depth--;
        if (depth == 0) return s.substring(i, j + 1);
      }
    }
    return null;
  }
  final end = RegExp(r'[,}\]]').firstMatch(s.substring(i))?.start;
  return end == null ? null : s.substring(i, i + end).trim();
}

String _unescapeHtml(String s) =>
    s.replaceAll('&amp;', '&').replaceAll('&quot;', '"').replaceAll('&#039;', "'").replaceAll('&lt;', '<').replaceAll('&gt;', '>');
