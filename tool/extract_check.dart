// Live check for multi-platform extraction and parallel/HLS downloading.
//
//   dart run tool/extract_check.dart <url> [more urls...]
//   dart run tool/extract_check.dart --download <dir> <url>
import 'dart:io';

import 'package:linkdrop/services/extractors/extracted_media.dart';
import 'package:linkdrop/services/extractors/media_extractor_registry.dart';
import 'package:linkdrop/services/hls_downloader.dart';
import 'package:linkdrop/services/link_resolver.dart';
import 'package:linkdrop/services/parallel_downloader.dart';

Future<void> main(List<String> args) async {
  String? downloadDir;
  final urls = <String>[];
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--download' && i + 1 < args.length) {
      downloadDir = args[++i];
    } else {
      urls.add(args[i]);
    }
  }
  if (urls.isEmpty) {
    stderr.writeln('usage: dart run tool/extract_check.dart [--download <dir>] <url>...');
    exit(64);
  }

  final dio = createDownloadDio();
  final registry = MediaExtractorRegistry(dio, linkResolver: LinkResolver(dio));
  final downloader = ParallelDownloader(dio);
  final hls = HlsDownloader(dio);

  var failures = 0;
  for (final url in urls) {
    stdout.writeln('=== $url ===');
    try {
      final media = await registry.extract(url);
      stdout.writeln('  Platform: ${media.platform}');
      stdout.writeln('  Title:    ${media.title}');
      if (media.author != null) stdout.writeln('  Author:   ${media.author}');
      stdout.writeln('  Items:    ${media.items.length}');
      for (var i = 0; i < media.items.length; i++) {
        final item = media.items[i];
        stdout.writeln('  Item ${i + 1}: ${item.variants.length} variant(s)');
        for (final v in item.variants.take(6)) {
          stdout.writeln(
            '    - [${v.label}] ext=${v.extension} size=${v.fileSizeBytes ?? 0} '
            'hls=${v.isHls} mux=${v.needsMux}',
          );
        }
        if (downloadDir != null && i == 0) {
          final v = item.bestVariant;
          final fileName = buildDownloadFileName(
            baseName: item.suggestedFileName ?? media.title,
            extension: v.extension,
          );
          final outPath = '$downloadDir/$fileName';
          final sw = Stopwatch()..start();
          final bytes = v.isHls
              ? await hls.download(v.url, outPath, headers: v.headers)
              : await downloader.download(v.url, outPath, headers: v.headers);
          stdout.writeln('  Downloaded $bytes bytes -> $outPath in ${sw.elapsedMilliseconds} ms');
        }
      }
    } catch (e) {
      failures++;
      stdout.writeln('  FAILED: $e');
    }
  }
  dio.close(force: true);
  exit(failures == 0 ? 0 : 1);
}
