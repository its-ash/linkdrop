import 'package:dio/dio.dart';

class SniffedResource {
  const SniffedResource({
    required this.url,
    required this.kind,
    this.headers = const {},
  });

  final String url;

  /// One of: 'hls', 'dash', 'audio', 'video'.
  final String kind;
  final Map<String, String> headers;
}

class SniffResult {
  const SniffResult({
    this.title = '',
    this.html = '',
    this.media = const [],
    this.cancelled = false,
  });

  final String title;
  final String html;
  final List<SniffedResource> media;
  final bool cancelled;

  bool get isEmpty => media.isEmpty && html.isEmpty;
}

const kDesktopUserAgent =
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

const kMobileUserAgent =
    'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';

/// Hook for browser-backed sniffing (plugged into [AndroidBridge.sniffMedia]
/// at runtime; null in pure-Dart tests and desktop CLI tools).
typedef MediaSniffCallback = Future<SniffResult?> Function(
  Uri url,
  String userAgent, {
  CancelToken? cancelToken,
});

class MediaExtractException implements Exception {
  MediaExtractException(this.message, {this.requiresInstagramAuth = false});
  final String message;
  final bool requiresInstagramAuth;

  @override
  String toString() => message;
}

class MediaVariant {
  const MediaVariant({
    required this.id,
    required this.label,
    required this.url,
    required this.extension,
    required this.mimeType,
    this.audioUrl,
    this.width,
    this.height,
    this.bitrate,
    this.fileSizeBytes,
    this.isAudioOnly = false,
    this.isHls = false,
    this.headers = const {},
    this.audioHeaders = const {},
    this.maxConnections,
  });

  final String id;
  final String label;
  final String url;
  final String? audioUrl;
  final String extension;
  final String mimeType;
  final int? width;
  final int? height;
  final int? bitrate;
  final int? fileSizeBytes;
  final bool isAudioOnly;
  final bool isHls;
  final Map<String, String> headers;
  final Map<String, String> audioHeaders;

  /// Optional per-variant thread cap (e.g. hosts that throttle >4 connections).
  final int? maxConnections;

  bool get needsMux => audioUrl != null && audioUrl!.isNotEmpty;
  bool get isVideo => mimeType.startsWith('video/') || isHls;
  bool get isImage => mimeType.startsWith('image/');

  int get qualityRank {
    if (isAudioOnly) return bitrate ?? 0;
    if (height != null && height! > 0) return height! * 10000 + (bitrate ?? 0) ~/ 1000;
    if (width != null && width! > 0) return width! * 10000 + (bitrate ?? 0) ~/ 1000;
    return bitrate ?? 0;
  }

  MediaVariant copyWith({
    String? label,
    String? url,
    String? audioUrl,
    String? extension,
    String? mimeType,
    int? width,
    int? height,
    int? bitrate,
    int? fileSizeBytes,
    bool? isAudioOnly,
    bool? isHls,
    Map<String, String>? headers,
    Map<String, String>? audioHeaders,
    int? maxConnections,
  }) {
    return MediaVariant(
      id: id,
      label: label ?? this.label,
      url: url ?? this.url,
      audioUrl: audioUrl ?? this.audioUrl,
      extension: extension ?? this.extension,
      mimeType: mimeType ?? this.mimeType,
      width: width ?? this.width,
      height: height ?? this.height,
      bitrate: bitrate ?? this.bitrate,
      fileSizeBytes: fileSizeBytes ?? this.fileSizeBytes,
      isAudioOnly: isAudioOnly ?? this.isAudioOnly,
      isHls: isHls ?? this.isHls,
      headers: headers ?? this.headers,
      audioHeaders: audioHeaders ?? this.audioHeaders,
      maxConnections: maxConnections ?? this.maxConnections,
    );
  }
}

class MediaItem {
  const MediaItem({
    required this.variants,
    this.suggestedFileName,
    this.label,
    this.thumbnailUrl,
  });

  /// Sorted best quality first.
  final List<MediaVariant> variants;
  final String? suggestedFileName;
  final String? label;
  final String? thumbnailUrl;

  MediaVariant get bestVariant => variants.first;

  List<MediaVariant> get videoVariants => variants.where((v) => !v.isAudioOnly).toList();
  List<MediaVariant> get audioVariants => variants.where((v) => v.isAudioOnly).toList();
}

class ExtractedMedia {
  const ExtractedMedia({
    required this.title,
    required this.platform,
    required this.sourceUrl,
    required this.items,
    this.author,
    this.thumbnailUrl,
    this.duration,
  });

  final String title;
  final String platform;
  final String sourceUrl;
  final List<MediaItem> items;
  final String? author;
  final String? thumbnailUrl;
  final Duration? duration;

  bool get isCarousel => items.length > 1;
}

abstract class MediaExtractor {
  String get platformName;

  bool canHandle(Uri uri);

  Future<ExtractedMedia> extract(
    String url, {
    CancelToken? cancelToken,
    MediaSniffCallback? sniff,
  });
}

/// Cleans arbitrary titles / URL segments into safe cross-platform filenames.
String sanitizeFileName(String raw, {String fallback = 'download', int maxBaseLength = 80}) {
  var s = raw
      .replaceAll(RegExp(r'[\x00-\x1f<>:"/\\|?*]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll('..', '')
      .trim();
  while (s.startsWith('.')) {
    s = s.substring(1).trim();
  }
  while (s.endsWith('.')) {
    s = s.substring(0, s.length - 1).trim();
  }
  if (s.isEmpty) return fallback;
  if (s.length > maxBaseLength) {
    s = s.substring(0, maxBaseLength).trim();
  }
  return s.isEmpty ? fallback : s;
}

String buildDownloadFileName({
  required String baseName,
  required String extension,
  int? slideIndex,
  String? qualitySuffix,
}) {
  final cleanExt = extension.replaceFirst(RegExp(r'^\.+'), '').toLowerCase();
  var stem = baseName;
  if (cleanExt.isNotEmpty && stem.toLowerCase().endsWith('.$cleanExt')) {
    stem = stem.substring(0, stem.length - cleanExt.length - 1);
  }
  stem = sanitizeFileName(stem, maxBaseLength: 72);
  final suffixParts = <String>[
    if (slideIndex != null) '$slideIndex',
    if (qualitySuffix != null && qualitySuffix.isNotEmpty) sanitizeFileName(qualitySuffix, maxBaseLength: 16),
  ];
  final withSuffix = suffixParts.isEmpty ? stem : '${stem}_${suffixParts.join('_')}';
  return cleanExt.isEmpty ? withSuffix : '$withSuffix.$cleanExt';
}

String unescapeHtmlEntities(String s) => s
    .replaceAll('&amp;', '&')
    .replaceAll('&quot;', '"')
    .replaceAll('&#039;', "'")
    .replaceAll('&#x27;', "'")
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll(r'\/', '/');

String unescapeJsonUrl(String s) => s
    .replaceAll(r'\/', '/')
    .replaceAll(r'\u0026', '&')
    .replaceAll(r'\u002F', '/')
    .replaceAll(r'\u003D', '=')
    .replaceAll(r'\u003F', '?')
    .replaceAll('&amp;', '&');
