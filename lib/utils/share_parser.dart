/// Pure helpers for turning shared text into a clean URL and for recognising
/// Instagram links. Kept free of Flutter/plugin imports so they are unit-testable.
library;

import 'dart:convert';

final RegExp _urlPattern = RegExp(r'https?://[^\s<>"]+', caseSensitive: false);

/// Characters that commonly trail a URL in prose ("see https://x.com/a).")
/// but are never part of it.
final RegExp _trailingJunk = RegExp('[)\\]}>.,;:!?…”’"\']+\$');

/// Extracts the first http(s) URL from arbitrary shared text, stripping
/// trailing punctuation that belongs to the sentence, not the link.
/// When several links are present, a recognised media-platform link wins.
String? extractUrl(String sharedText) {
  final matches = _urlPattern
      .allMatches(sharedText.trim())
      .map((m) => m.group(0)!.replaceFirst(_trailingJunk, ''))
      .where((u) => Uri.tryParse(u)?.host.isNotEmpty ?? false)
      .toList();
  if (matches.isEmpty) return null;
  return matches.firstWhere(
    isKnownPlatformUrl,
    orElse: () => matches.first,
  );
}

const _knownPlatformHosts = {
  'instagram.com',
  'instagr.am',
  'ig.me',
  'youtube.com',
  'youtu.be',
  'facebook.com',
  'fb.watch',
  'fb.com',
  'tiktok.com',
  'x.com',
  'twitter.com',
  'reddit.com',
  'redd.it',
  'pinterest.com',
  'pin.it',
  'vimeo.com',
  'threads.net',
  'threads.com',
  'dailymotion.com',
  'dai.ly',
  'streamable.com',
};

bool isKnownPlatformUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return _knownPlatformHosts.any((h) => host == h || host.endsWith('.$h'));
}

const _instagramHosts = {'instagram.com', 'instagr.am', 'ig.me'};

bool isInstagramUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return _instagramHosts.any((h) => host == h || host.endsWith('.$h'));
}

/// A resolved Instagram post reference.
class InstagramPost {
  const InstagramPost(this.kind, this.code);

  /// `p`, `reel` or `tv`.
  final String kind;
  final String code;

  String get embedUrl => 'https://www.instagram.com/$kind/$code/embed/captioned/';
  String get canonicalUrl => 'https://www.instagram.com/$kind/$code/';
}

const _kinds = {'p': 'p', 'reel': 'reel', 'reels': 'reel', 'tv': 'tv'};

/// Parses an Instagram post/reel/IGTV link, tolerating `/username/` prefixes,
/// `?igsh=`/`?utm_source=` params, `m.`/`www.` hosts, and the login-wall
/// redirect form `accounts/login/?next=/reel/CODE/`.
/// Returns null for links with no post code (stories, profiles, `/share/...`
/// and short links, which need their redirect followed first).
InstagramPost? parseInstagramPost(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  final fromPath = _fromSegments(uri.pathSegments);
  if (fromPath != null) return fromPath;
  final next = uri.queryParameters['next'];
  if (next != null) {
    final nextUri = Uri.tryParse(next);
    if (nextUri != null) return _fromSegments(nextUri.pathSegments);
  }
  return null;
}

InstagramPost? _fromSegments(List<String> raw) {
  final segments = raw.where((s) => s.isNotEmpty).toList();
  // `/share/reel/<token>` carries a share token, not the post code.
  if (segments.isNotEmpty && segments.first == 'share') return null;
  for (var i = 0; i + 1 < segments.length; i++) {
    final kind = _kinds[segments[i]];
    if (kind != null) {
      final code = segments[i + 1];
      if (RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(code)) return InstagramPost(kind, code);
    }
  }
  return null;
}

/// True when the link needs a redirect followed to learn the post code
/// (instagr.am / ig.me short links, `/share/reel/ID` links).
bool instagramNeedsRedirect(String url) => isInstagramUrl(url) && parseInstagramPost(url) == null;

/// The 1-based carousel slide a link points at (`?img_index=3`), or null for
/// the whole post.
int? instagramSlideIndex(String url) {
  final raw = Uri.tryParse(url)?.queryParameters['img_index'];
  final index = raw == null ? null : int.tryParse(raw);
  return index != null && index > 0 ? index : null;
}

class InstagramStory {
  const InstagramStory({
    this.username,
    this.storyId,
    this.highlightId,
  });

  final String? username;
  final String? storyId;
  final String? highlightId;

  bool get isHighlight => highlightId != null && highlightId!.isNotEmpty;

  String get canonicalUrl {
    if (isHighlight) {
      return 'https://www.instagram.com/stories/highlights/$highlightId/';
    }
    if (storyId != null && storyId!.isNotEmpty) {
      return 'https://www.instagram.com/stories/$username/$storyId/';
    }
    return 'https://www.instagram.com/stories/$username/';
  }
}

final RegExp _igUsernamePattern = RegExp(r'^[A-Za-z0-9._]+$');
final RegExp _digitsPattern = RegExp(r'^\d+$');

/// Parses an Instagram story or story highlight link, including login-wall
/// redirects (`accounts/login/?next=/stories/...`) and `/s/<base64>` highlight
/// share links.
InstagramStory? parseInstagramStory(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  final direct = _storyFromUri(uri);
  if (direct != null) return direct;
  final next = uri.queryParameters['next'];
  if (next != null) {
    final nextUri = Uri.tryParse(next);
    if (nextUri != null) return _storyFromUri(nextUri);
  }
  return null;
}

InstagramStory? _storyFromUri(Uri uri) {
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) return null;

  final mediaParam = uri.queryParameters['story_media_id'];
  final queryStoryId = mediaParam != null && _digitsPattern.hasMatch(mediaParam.split('_').first)
      ? mediaParam.split('_').first
      : null;

  // `/s/<base64("highlight:<id>")>` share link format for story highlights.
  if (segments.first == 's' && segments.length >= 2) {
    final hl = _decodeHighlightToken(segments[1]);
    if (hl != null) {
      return InstagramStory(highlightId: hl, storyId: queryStoryId);
    }
  }

  for (var i = 0; i + 1 < segments.length; i++) {
    if (segments[i] != 'stories') continue;
    final target = segments[i + 1];
    if (target == 'highlights' && i + 2 < segments.length) {
      final hlId = segments[i + 2];
      if (_digitsPattern.hasMatch(hlId)) {
        return InstagramStory(highlightId: hlId, storyId: queryStoryId);
      }
      return null;
    }
    if (target != 'highlights' && _igUsernamePattern.hasMatch(target)) {
      final rawId = i + 2 < segments.length ? segments[i + 2] : null;
      final storyId = rawId != null && _digitsPattern.hasMatch(rawId) ? rawId : queryStoryId;
      return InstagramStory(username: target, storyId: storyId);
    }
  }
  return null;
}

String? _decodeHighlightToken(String token) {
  try {
    final normalized = base64Url.normalize(token);
    final decoded = utf8.decode(base64Url.decode(normalized));
    if (decoded.startsWith('highlight:')) {
      final id = decoded.substring('highlight:'.length);
      if (_digitsPattern.hasMatch(id)) return id;
    }
  } catch (_) {}
  return null;
}

bool isInstagramStory(String url) =>
    parseInstagramStory(url) != null || (Uri.tryParse(url)?.pathSegments ?? const <String>[]).contains('stories');

/// Canonical form used for duplicate detection: lower-case host, no
/// tracking params (igsh, utm_*, fbclid...), no fragment, no trailing slash.
/// Instagram post links collapse to `/<kind>/<code>/`.
String normalizeUrl(String url) {
  final post = parseInstagramPost(url);
  if (post != null && isInstagramUrl(url)) return post.canonicalUrl;
  final story = parseInstagramStory(url);
  if (story != null && isInstagramUrl(url)) return story.canonicalUrl;
  final uri = Uri.tryParse(url);
  if (uri == null) return url;
  final kept = Map<String, List<String>>.fromEntries(
    uri.queryParametersAll.entries.where((e) {
      final k = e.key.toLowerCase();
      return !(k.startsWith('utm_') || k == 'igsh' || k == 'igshid' || k == 'fbclid' || k == 'si');
    }),
  );
  var path = uri.path;
  if (path.length > 1 && path.endsWith('/')) path = path.substring(0, path.length - 1);
  return Uri(
    scheme: uri.scheme.toLowerCase(),
    host: uri.host.toLowerCase(),
    port: uri.hasPort ? uri.port : null,
    path: path,
    queryParameters: kept.isEmpty ? null : kept,
  ).toString();
}
