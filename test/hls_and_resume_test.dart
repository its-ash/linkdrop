import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkdrop/services/extractors/hls_parser.dart';
import 'package:linkdrop/services/hls_downloader.dart';
import 'package:linkdrop/services/parallel_downloader.dart';

void main() {
  group('HLS parser', () {
    test('parses master playlist and sorts variants highest resolution first', () {
      const master = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,URI="audio/index.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,AUDIO="aud"
360p/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=3500000,RESOLUTION=1920x1080,AUDIO="aud"
1080p/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1800000,RESOLUTION=1280x720,AUDIO="aud"
720p/index.m3u8
''';
      final base = Uri.parse('https://cdn.example.com/hls/master.m3u8');
      expect(isHlsMasterPlaylist(master), isTrue);
      final variants = parseHlsMaster(master, base);
      expect(variants.map((v) => v.height), [1080, 720, 360]);
      expect(variants.first.url, 'https://cdn.example.com/hls/1080p/index.m3u8');
      expect(
        parseHlsAudioRendition(master, base, variants.first.audioGroupId),
        'https://cdn.example.com/hls/audio/index.m3u8',
      );
    });

    test('parses fMP4 media playlist with init segment and byte ranges', () {
      const media = '''
#EXTM3U
#EXT-X-MEDIA-SEQUENCE:10
#EXT-X-MAP:URI="init.mp4",BYTERANGE="720@0"
#EXTINF:4.0,
#EXT-X-BYTERANGE:1000@720
seg.m4s
#EXTINF:4.0,
#EXT-X-BYTERANGE:1200
seg.m4s
''';
      final parsed = parseHlsMedia(media, Uri.parse('https://cdn.example.com/v/list.m3u8'));
      expect(parsed.isFmp4, isTrue);
      expect(parsed.initSegmentUrl, 'https://cdn.example.com/v/init.mp4');
      expect(parsed.initByteRangeLength, 720);
      expect(parsed.initByteRangeOffset, 0);
      expect(parsed.segments, hasLength(2));
      expect(parsed.segments[0].sequence, 10);
      expect(parsed.segments[1].byteRangeOffset, 1720);
      expect(parsed.segments[1].byteRangeLength, 1200);
    });
  });

  group('Multi-threaded HLS downloader', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('hls_test'));
    tearDown(() async => dir.delete(recursive: true));

    test('downloads master -> media playlist segments in parallel and preserves exact order', () async {
      final segments = List.generate(
        10,
        (i) => Uint8List.fromList(List.generate(32 * 1024, (j) => (i * 17 + j) & 0xff)),
      );
      final expected = BytesBuilder(copy: false);
      for (final s in segments) {
        expected.add(s);
      }

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/master.m3u8') {
          req.response.write('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720\n/720.m3u8\n');
        } else if (path == '/720.m3u8') {
          final buf = StringBuffer('#EXTM3U\n');
          for (var i = 0; i < segments.length; i++) {
            buf.writeln('#EXTINF:2.0,');
            buf.writeln('/seg_$i.ts');
          }
          req.response.write(buf.toString());
        } else if (path.startsWith('/seg_')) {
          final idx = int.parse(path.substring(5, path.indexOf('.ts')));
          // Delay earlier segments slightly so out-of-order completion exercises the reorder buffer!
          if (idx.isEven) await Future<void>.delayed(const Duration(milliseconds: 25));
          req.response.add(segments[idx]);
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final outPath = '${dir.path}/stream.mp4';
      final dio = createDownloadDio();
      try {
        final written = await HlsDownloader(dio, maxConnections: 4).download(
          'http://127.0.0.1:${server.port}/master.m3u8',
          outPath,
        );
        expect(written, expected.length);
        expect(await File(outPath).readAsBytes(), expected.takeBytes());
      } finally {
        dio.close(force: true);
        await server.close(force: true);
      }
    });
  });

  group('ParallelDownloader pause/resume & fail-fast', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('resume_test'));
    tearDown(() async => dir.delete(recursive: true));

    test('pauses cleanly, persists manifest, and resumes remaining chunks to exact bytes', () async {
      final body = Uint8List.fromList(List.generate(2 * 1024 * 1024 + 77, (i) => (i * 19 + 3) & 0xff));
      var bytesServedOnResume = 0;
      var resumePhase = false;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final res = req.response;
        res.headers.set('etag', '"v1"');
        final range = req.headers.value('range');
        final m = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
        if (m == null) {
          res.add(body);
          await res.close();
          return;
        }
        final start = int.parse(m.group(1)!);
        final end = m.group(2)!.isEmpty ? body.length - 1 : int.parse(m.group(2)!);
        final slice = body.sublist(start, end + 1);
        res.statusCode = 206;
        res.headers.set('content-range', 'bytes $start-$end/${body.length}');
        res.contentLength = slice.length;
        if (resumePhase && slice.length > 1) bytesServedOnResume += slice.length;
        if (!resumePhase && slice.length > 1) {
          // Drip gently so pause fires mid-download.
          final mid = slice.length ~/ 2;
          res.add(slice.sublist(0, mid));
          await res.flush();
          await Future<void>.delayed(const Duration(milliseconds: 40));
          res.add(slice.sublist(mid));
        } else {
          res.add(slice);
        }
        await res.close();
      });

      final partPath = '${dir.path}/video.mp4.part';
      final dio = createDownloadDio();
      final pd = ParallelDownloader(dio, maxConnections: 4, minChunkSize: 64 * 1024, writeBufferSize: 64 * 1024);

      try {
        final pauseToken = PauseToken();
        var pausedTriggered = false;

        await expectLater(
          pd.download(
            'http://127.0.0.1:${server.port}/video.mp4',
            partPath,
            pauseToken: pauseToken,
            onProgress: (received, total) {
              if (!pausedTriggered && received >= 256 * 1024) {
                pausedTriggered = true;
                pauseToken.pause();
              }
            },
          ),
          throwsA(isA<DownloadPausedException>()),
        );

        expect(await File(partPath).exists(), isTrue);
        expect(await File(ParallelDownloader.metaPathFor(partPath)).exists(), isTrue);

        // Resume the exact same partial file.
        resumePhase = true;
        final totalWritten = await pd.download('http://127.0.0.1:${server.port}/video.mp4', partPath);
        expect(totalWritten, body.length);
        expect(await File(partPath).readAsBytes(), body);
        expect(await File(ParallelDownloader.metaPathFor(partPath)).exists(), isFalse);
        expect(bytesServedOnResume, lessThan(body.length));
      } finally {
        dio.close(force: true);
        await server.close(force: true);
      }
    });

    test('fails fast on permanent HTTP 404 without wasting retries', () async {
      var hits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        hits++;
        req.response.statusCode = 404;
        await req.response.close();
      });

      final dio = createDownloadDio();
      try {
        await expectLater(
          ParallelDownloader(dio, maxRetries: 5).download(
            'http://127.0.0.1:${server.port}/missing.mp4',
            '${dir.path}/missing.mp4',
          ),
          throwsA(isA<DioException>()),
        );
        expect(hits, 1);
      } finally {
        dio.close(force: true);
        await server.close(force: true);
      }
    });
  });
}
