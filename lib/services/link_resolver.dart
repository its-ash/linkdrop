import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

export '../utils/share_parser.dart' show extractUrl;

class ResolvedLink {
  const ResolvedLink({
    required this.url,
    required this.fileName,
    required this.mimeType,
    required this.totalBytes,
    this.isHtml = false,
    this.acceptsRanges = false,
  });

  final String url;
  final String fileName;
  final String? mimeType;
  final int totalBytes;
  final bool isHtml;
  final bool acceptsRanges;
}

class LinkResolveException implements Exception {
  LinkResolveException(this.message);
  final String message;

  @override
  String toString() => message;
}

class LinkResolver {
  LinkResolver(this._dio);

  final Dio _dio;

  /// Probes a URL via HEAD (falling back to a byte-ranged GET) and returns
  /// metadata including whether it is an HTML page vs direct downloadable file.
  Future<ResolvedLink> probe(String url, {CancelToken? cancelToken}) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.isAbsolute || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw LinkResolveException('Not a valid downloadable link.');
    }

    Response<dynamic>? response;
    try {
      response = await _dio.headUri<void>(
        uri,
        cancelToken: cancelToken,
        options: Options(
          followRedirects: true,
          maxRedirects: 10,
          validateStatus: (_) => true,
          headers: const {
            'User-Agent':
                'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
                '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
          },
        ),
      );
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
      // Some hosts drop HEAD connections; try ranged GET before failing.
      response = null;
    }

    if (response == null || response.statusCode == null || response.statusCode! >= 400) {
      try {
        final ranged = await _dio.getUri<ResponseBody>(
          uri,
          cancelToken: cancelToken,
          options: Options(
            followRedirects: true,
            maxRedirects: 10,
            validateStatus: (_) => true,
            headers: const {
              'Range': 'bytes=0-0',
              'User-Agent':
                  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
                  '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
            },
            responseType: ResponseType.stream,
          ),
        );
        try {
          await ranged.data?.stream.listen(null).cancel();
        } catch (_) {}
        response = ranged;
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) rethrow;
        throw LinkResolveException(_describeDioError(e));
      }
    }

    if (response.statusCode == null || response.statusCode! >= 400) {
      throw LinkResolveException(
        'Resource is not accessible (HTTP ${response.statusCode ?? 'error'}).',
      );
    }

    final headers = response.headers;
    final finalUri = response.realUri;
    final contentType = headers.value(Headers.contentTypeHeader)?.split(';').first.trim().toLowerCase();
    final contentLength = response.statusCode == 206
        ? _totalFromContentRange(headers.value('content-range')) ?? 0
        : int.tryParse(headers.value(Headers.contentLengthHeader) ?? '') ?? 0;

    final acceptRanges = headers.value('accept-ranges')?.toLowerCase() ?? '';
    final supportsRange = response.statusCode == 206 || acceptRanges.contains('bytes');

    final contentDisposition = headers.value('content-disposition');
    final isAttachment = contentDisposition?.toLowerCase().contains('attachment') ?? false;
    final isHtml = !isAttachment &&
        (contentType == 'text/html' || contentType == 'application/xhtml+xml');

    final fileName = _resolveFileName(contentDisposition, finalUri, contentType);

    return ResolvedLink(
      url: finalUri.toString(),
      fileName: fileName,
      mimeType: contentType,
      totalBytes: contentLength,
      isHtml: isHtml,
      acceptsRanges: supportsRange,
    );
  }

  /// Resolves a direct downloadable file URL; throws if the target is an HTML page.
  Future<ResolvedLink> resolve(String url, {CancelToken? cancelToken}) async {
    final probed = await probe(url, cancelToken: cancelToken);
    if (probed.isHtml) {
      throw LinkResolveException('This link points to a web page rather than a direct file.');
    }
    return probed;
  }

  String _describeDioError(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.sendTimeout:
        return 'Connection to the resource timed out.';
      case DioExceptionType.connectionError:
        return 'Could not connect to the resource.';
      default:
        return 'Failed to resolve the link.';
    }
  }

  int? _totalFromContentRange(String? value) {
    final m = RegExp(r'/(\d+)\s*$').firstMatch(value ?? '');
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  String _sanitizeFileName(String raw) {
    var name = p.basename(raw.replaceAll('\\', '/')).trim();
    name = name.replaceAll(RegExp(r'[\x00/\\]+'), '').replaceAll('..', '').trim();
    if (name.isEmpty || name == '.') return '';
    return name;
  }

  String _resolveFileName(String? contentDisposition, Uri finalUri, String? contentType) {
    if (contentDisposition != null) {
      final starMatch = RegExp(
        '''filename\\*=(?:UTF-8'')?"?([^;"]+)"?''',
        caseSensitive: false,
      ).firstMatch(contentDisposition);
      final plainMatch = RegExp('filename="?([^;"]+)"?', caseSensitive: false).firstMatch(contentDisposition);
      final raw = starMatch?.group(1) ?? plainMatch?.group(1);
      if (raw != null && raw.trim().isNotEmpty) {
        final trimmed = raw.trim();
        String decoded;
        try {
          decoded = Uri.decodeComponent(trimmed);
        } catch (_) {
          decoded = trimmed;
        }
        final safe = _sanitizeFileName(decoded);
        if (safe.isNotEmpty) return safe;
      }
    }

    final segments = finalUri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.isNotEmpty && segments.last.contains('.')) {
      final safe = _sanitizeFileName(segments.last);
      if (safe.isNotEmpty) return safe;
    }

    final ext = _extensionForMime(contentType);
    final rawBase = segments.isNotEmpty ? _sanitizeFileName(segments.last) : '';
    final base = rawBase.isNotEmpty ? rawBase : 'download';
    return '$base${ext.isNotEmpty ? '.$ext' : ''}';
  }

  String _extensionForMime(String? mimeType) {
    return switch (mimeType) {
      'image/jpeg' => 'jpg',
      'image/png' => 'png',
      'image/gif' => 'gif',
      'image/webp' => 'webp',
      'video/mp4' => 'mp4',
      'video/webm' => 'webm',
      'video/quicktime' => 'mov',
      'video/x-matroska' => 'mkv',
      'audio/mpeg' => 'mp3',
      'audio/mp4' || 'audio/x-m4a' => 'm4a',
      'audio/ogg' => 'ogg',
      'audio/wav' => 'wav',
      'audio/flac' => 'flac',
      'application/pdf' => 'pdf',
      'application/zip' => 'zip',
      'application/vnd.android.package-archive' => 'apk',
      'text/plain' => 'txt',
      'application/json' => 'json',
      _ => '',
    };
  }
}
