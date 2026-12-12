import 'package:flutter_test/flutter_test.dart';
import 'package:linkdrop/models/download_item.dart';
import 'package:linkdrop/utils/formatters.dart';

void main() {
  group('DownloadItem model & migration compatibility', () {
    test('deserializes legacy v1 database rows cleanly', () {
      final legacyRow = <String, Object?>{
        'id': 'item-1',
        'url': 'https://example.com/a.pdf',
        'fileName': 'a.pdf',
        'filePath': '/storage/emulated/0/Download/LinkDrop/a.pdf',
        'status': 'completed',
        'createdAt': '2026-11-17T10:00:00.000',
        'mimeType': 'application/pdf',
        'totalBytes': 1024,
        'receivedBytes': 1024,
        'errorMessage': null,
      };
      final item = DownloadItem.fromMap(legacyRow);
      expect(item.id, 'item-1');
      expect(item.status, DownloadStatus.completed);
      expect(item.displayTitle, 'a.pdf');
      expect(item.isHls, isFalse);
      expect(item.headers, isEmpty);
    });

    test('unknown status falls back safely to failed', () {
      final row = <String, Object?>{
        'id': 'item-2',
        'url': 'https://example.com/a.mp4',
        'fileName': 'a.mp4',
        'filePath': '',
        'status': 'future_status_v9',
        'createdAt': '2026-11-17T10:00:00.000',
      };
      expect(DownloadItem.fromMap(row).status, DownloadStatus.failed);
    });

    test('copyWith preserves errorMessage unless clearError is true', () {
      final item = DownloadItem(
        id: '1',
        url: 'https://example.com/a.mp4',
        fileName: 'a.mp4',
        filePath: '',
        status: DownloadStatus.failed,
        createdAt: DateTime(2026),
        errorMessage: 'HTTP 403',
      );
      expect(item.copyWith(receivedBytes: 10).errorMessage, 'HTTP 403');
      expect(item.copyWith(status: DownloadStatus.queued, clearError: true).errorMessage, isNull);
    });

    test('round-trips full v2 map including headers and audioUrl', () {
      final item = DownloadItem(
        id: 'v2-1',
        url: 'https://youtube.com/watch?v=dQw4w9WgXcQ',
        fileName: 'clip.mp4',
        filePath: '/tmp/clip.mp4',
        status: DownloadStatus.downloading,
        createdAt: DateTime(2026, 12, 1),
        mimeType: 'video/mp4',
        totalBytes: 50000,
        receivedBytes: 12000,
        platform: 'YouTube',
        title: 'Clip Title',
        thumbnailUrl: 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
        qualityLabel: '1080p HD · MP4',
        resolvedUrl: 'https://googlevideo.com/v',
        audioUrl: 'https://googlevideo.com/a',
        headersJson: '{"User-Agent":"Chrome"}',
        contentUri: 'content://media/external/downloads/42',
        isHls: false,
        maxConnections: 4,
      );
      final restored = DownloadItem.fromMap(item.toMap());
      expect(restored.platform, 'YouTube');
      expect(restored.displayTitle, 'Clip Title');
      expect(restored.audioUrl, 'https://googlevideo.com/a');
      expect(restored.headers['User-Agent'], 'Chrome');
      expect(restored.openTarget, 'content://media/external/downloads/42');
      expect(restored.maxConnections, 4);
    });
  });

  group('formatters', () {
    test('formatSpeed, formatEta, formatMediaDuration', () {
      expect(formatSpeed(0), '');
      expect(formatSpeed(2 * 1024 * 1024), '2.0 MB/s');
      expect(formatEta(const Duration(seconds: 42)), '42s left');
      expect(formatEta(const Duration(minutes: 2, seconds: 5)), '2m 5s left');
      expect(formatMediaDuration(const Duration(minutes: 4, seconds: 9)), '4:09');
      expect(formatMediaDuration(const Duration(hours: 1, minutes: 2, seconds: 3)), '1:02:03');
    });
  });
}
