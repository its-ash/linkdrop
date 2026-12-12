/// Pure-Dart HLS (`.m3u8`) master and media playlist parser.
library;

class HlsMasterVariant {
  const HlsMasterVariant({
    required this.url,
    this.bandwidth,
    this.width,
    this.height,
    this.codecs,
    this.audioGroupId,
  });

  final String url;
  final int? bandwidth;
  final int? width;
  final int? height;
  final String? codecs;
  final String? audioGroupId;
}

class HlsKeyInfo {
  const HlsKeyInfo({
    required this.method,
    this.uri,
    this.ivHex,
  });

  final String method;
  final String? uri;
  final String? ivHex;

  bool get isNone => method.toUpperCase() == 'NONE';
  bool get isAes128 => method.toUpperCase() == 'AES-128';
}

class HlsSegment {
  const HlsSegment({
    required this.url,
    required this.sequence,
    this.durationSeconds = 0,
    this.byteRangeLength,
    this.byteRangeOffset,
    this.key,
  });

  final String url;
  final int sequence;
  final double durationSeconds;
  final int? byteRangeLength;
  final int? byteRangeOffset;
  final HlsKeyInfo? key;
}

class HlsMediaPlaylist {
  const HlsMediaPlaylist({
    required this.segments,
    this.initSegmentUrl,
    this.initByteRangeLength,
    this.initByteRangeOffset,
    this.isFmp4 = false,
  });

  final List<HlsSegment> segments;
  final String? initSegmentUrl;
  final int? initByteRangeLength;
  final int? initByteRangeOffset;
  final bool isFmp4;
}

bool isHlsMasterPlaylist(String text) => text.contains('#EXT-X-STREAM-INF');

/// Parses `#EXT-X-STREAM-INF` entries from a master `.m3u8`, sorted best first.
List<HlsMasterVariant> parseHlsMaster(String text, Uri baseUri) {
  final lines = text.split(RegExp(r'\r?\n'));
  final variants = <HlsMasterVariant>[];
  final seen = <String>{};

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;
    final attrs = _parseAttrs(line.substring('#EXT-X-STREAM-INF:'.length));
    // Find the next non-empty, non-comment URI line.
    String? rawUrl;
    for (var j = i + 1; j < lines.length; j++) {
      final candidate = lines[j].trim();
      if (candidate.isEmpty) continue;
      if (candidate.startsWith('#')) continue;
      rawUrl = candidate;
      i = j;
      break;
    }
    if (rawUrl == null) continue;
    final resolved = baseUri.resolve(rawUrl).toString();
    if (!seen.add(resolved)) continue;

    final bw = int.tryParse(attrs['BANDWIDTH'] ?? attrs['AVERAGE-BANDWIDTH'] ?? '');
    int? w;
    int? h;
    final res = attrs['RESOLUTION'];
    if (res != null && res.contains('x')) {
      final parts = res.toLowerCase().split('x');
      if (parts.length == 2) {
        w = int.tryParse(parts[0]);
        h = int.tryParse(parts[1]);
      }
    }
    variants.add(
      HlsMasterVariant(
        url: resolved,
        bandwidth: bw,
        width: w,
        height: h,
        codecs: attrs['CODECS'],
        audioGroupId: attrs['AUDIO'],
      ),
    );
  }

  variants.sort((a, b) {
    final hc = (b.height ?? 0).compareTo(a.height ?? 0);
    if (hc != 0) return hc;
    return (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0);
  });
  return variants;
}

/// Finds the default audio rendition URL for a given `#EXT-X-MEDIA` group ID.
String? parseHlsAudioRendition(String text, Uri baseUri, String? audioGroupId) {
  if (audioGroupId == null || audioGroupId.isEmpty) return null;
  final lines = text.split(RegExp(r'\r?\n'));
  String? fallback;
  for (final raw in lines) {
    final line = raw.trim();
    if (!line.startsWith('#EXT-X-MEDIA:')) continue;
    final attrs = _parseAttrs(line.substring('#EXT-X-MEDIA:'.length));
    if (attrs['TYPE']?.toUpperCase() != 'AUDIO') continue;
    if (attrs['GROUP-ID'] != audioGroupId) continue;
    final uri = attrs['URI'];
    if (uri == null || uri.isEmpty) continue;
    final resolved = baseUri.resolve(uri).toString();
    if (attrs['DEFAULT']?.toUpperCase() == 'YES') return resolved;
    fallback ??= resolved;
  }
  return fallback;
}

/// Parses a media playlist into ordered downloadable segments + optional fMP4 init segment.
HlsMediaPlaylist parseHlsMedia(String text, Uri baseUri) {
  final lines = text.split(RegExp(r'\r?\n'));
  var mediaSeq = 0;
  HlsKeyInfo? currentKey;
  String? initUrl;
  int? initRangeLen;
  int? initRangeOff;

  double pendingDur = 0;
  int? pendingRangeLen;
  int? pendingRangeOff;
  var prevEndOffset = 0;
  var isFmp4 = false;
  final segments = <HlsSegment>[];

  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) continue;

    if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
      mediaSeq = int.tryParse(line.substring('#EXT-X-MEDIA-SEQUENCE:'.length).trim()) ?? 0;
      continue;
    }
    if (line.startsWith('#EXT-X-KEY:')) {
      final attrs = _parseAttrs(line.substring('#EXT-X-KEY:'.length));
      final method = attrs['METHOD'] ?? 'NONE';
      final keyUri = attrs['URI'];
      currentKey = HlsKeyInfo(
        method: method,
        uri: keyUri != null && keyUri.isNotEmpty ? baseUri.resolve(keyUri).toString() : null,
        ivHex: attrs['IV'],
      );
      continue;
    }
    if (line.startsWith('#EXT-X-MAP:')) {
      final attrs = _parseAttrs(line.substring('#EXT-X-MAP:'.length));
      final mapUri = attrs['URI'];
      if (mapUri != null && mapUri.isNotEmpty) {
        initUrl = baseUri.resolve(mapUri).toString();
        isFmp4 = true;
        final br = attrs['BYTERANGE'];
        if (br != null) {
          final parsed = _parseByteRange(br, 0);
          initRangeLen = parsed.$1;
          initRangeOff = parsed.$2;
        }
      }
      continue;
    }
    if (line.startsWith('#EXTINF:')) {
      final durStr = line.substring('#EXTINF:'.length).split(',').first.trim();
      pendingDur = double.tryParse(durStr) ?? 0;
      continue;
    }
    if (line.startsWith('#EXT-X-BYTERANGE:')) {
      final br = line.substring('#EXT-X-BYTERANGE:'.length).trim();
      final parsed = _parseByteRange(br, prevEndOffset);
      pendingRangeLen = parsed.$1;
      pendingRangeOff = parsed.$2;
      if (parsed.$1 != null && parsed.$2 != null) {
        prevEndOffset = parsed.$2! + parsed.$1!;
      }
      continue;
    }
    if (line.startsWith('#')) continue;

    final segUrl = baseUri.resolve(line).toString();
    if (segUrl.toLowerCase().contains('.m4s') || segUrl.toLowerCase().contains('.mp4')) {
      isFmp4 = true;
    }
    segments.add(
      HlsSegment(
        url: segUrl,
        sequence: mediaSeq + segments.length,
        durationSeconds: pendingDur,
        byteRangeLength: pendingRangeLen,
        byteRangeOffset: pendingRangeOff,
        key: currentKey,
      ),
    );
    pendingDur = 0;
    pendingRangeLen = null;
    pendingRangeOff = null;
  }

  return HlsMediaPlaylist(
    segments: segments,
    initSegmentUrl: initUrl,
    initByteRangeLength: initRangeLen,
    initByteRangeOffset: initRangeOff,
    isFmp4: isFmp4,
  );
}

(int?, int?) _parseByteRange(String raw, int defaultOffset) {
  final parts = raw.split('@');
  final len = int.tryParse(parts[0].trim());
  final off = parts.length > 1 ? int.tryParse(parts[1].trim()) : defaultOffset;
  return (len, off);
}

Map<String, String> _parseAttrs(String input) {
  final out = <String, String>{};
  final re = RegExp(r'([A-Z0-9-]+)=("([^"]*)"|([^,]*))');
  for (final m in re.allMatches(input)) {
    final key = m.group(1)!.toUpperCase();
    final value = m.group(3) ?? m.group(4) ?? '';
    out[key] = value.trim();
  }
  return out;
}
