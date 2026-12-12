import 'dart:io';

import 'package:flutter/services.dart';

import 'extractors/extracted_media.dart';

export 'extractors/extracted_media.dart' show SniffResult, SniffedResource;

class PublishedFile {
  const PublishedFile({
    required this.contentUri,
    required this.displayPath,
    required this.fileName,
  });

  final String contentUri;
  final String displayPath;
  final String fileName;
}

/// Typed bridge to LinkDrop's Android native Kotlin helpers.
/// Safely no-ops on non-Android platforms (desktop CLI tools, unit tests).
class AndroidBridge {
  AndroidBridge._();

  static const _system = MethodChannel('linkdrop/system');
  static const _muxer = MethodChannel('linkdrop/muxer');
  static const _sniffer = MethodChannel('linkdrop/sniffer');
  static const _foreground = MethodChannel('linkdrop/foreground_service');

  static bool get isSupported => Platform.isAndroid;

  static Future<PublishedFile?> publishToDownloads({
    required String sourcePath,
    required String fileName,
    String? mimeType,
  }) async {
    if (!isSupported) return null;
    try {
      final res = await _system.invokeMapMethod<String, dynamic>('publishToDownloads', {
        'sourcePath': sourcePath,
        'fileName': fileName,
        'mimeType': mimeType,
      });
      if (res == null) return null;
      return PublishedFile(
        contentUri: res['contentUri'] as String? ?? '',
        displayPath: res['displayPath'] as String? ?? sourcePath,
        fileName: res['fileName'] as String? ?? fileName,
      );
    } on MissingPluginException {
      return null;
    }
  }

  static Future<bool> openFile(String pathOrUri, {String? mimeType}) async {
    if (!isSupported) return false;
    try {
      return await _system.invokeMethod<bool>('openFile', {
            'pathOrUri': pathOrUri,
            'mimeType': mimeType,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> shareFile(String pathOrUri, {String? mimeType, String? fileName}) async {
    if (!isSupported) return false;
    try {
      return await _system.invokeMethod<bool>('shareFile', {
            'pathOrUri': pathOrUri,
            'mimeType': mimeType,
            'fileName': fileName,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> deleteFile(String pathOrUri) async {
    if (!isSupported) return false;
    try {
      return await _system.invokeMethod<bool>('deleteFile', {'pathOrUri': pathOrUri}) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> fileExists(String pathOrUri) async {
    if (!isSupported) return File(pathOrUri).exists();
    try {
      return await _system.invokeMethod<bool>('fileExists', {'pathOrUri': pathOrUri}) ?? false;
    } catch (_) {
      return File(pathOrUri).exists();
    }
  }

  static Future<int?> availableStorageBytes() async {
    if (!isSupported) return null;
    try {
      final v = await _system.invokeMethod<int>('availableStorageBytes');
      return (v != null && v >= 0) ? v : null;
    } catch (_) {
      return null;
    }
  }

  static Future<bool> isOnWifi() async {
    if (!isSupported) return true;
    try {
      return await _system.invokeMethod<bool>('isOnWifi') ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> muxVideoAudio({
    required String videoPath,
    required String audioPath,
    required String outputPath,
  }) async {
    if (!isSupported) {
      throw UnsupportedError('Native MediaMuxer is only available on Android.');
    }
    await _muxer.invokeMethod<bool>('mux', {
      'videoPath': videoPath,
      'audioPath': audioPath,
      'outputPath': outputPath,
    });
  }

  static Future<SniffResult?> sniffMedia({
    required String requestId,
    required String url,
    required String userAgent,
    int timeoutMs = 15000,
  }) async {
    if (!isSupported) return null;
    try {
      final raw = await _sniffer.invokeMapMethod<String, dynamic>('sniff', {
        'id': requestId,
        'url': url,
        'userAgent': userAgent,
        'timeoutMs': timeoutMs,
      });
      if (raw == null) return null;
      final mediaRaw = raw['media'] as List<dynamic>? ?? const [];
      final media = <SniffedResource>[];
      for (final entry in mediaRaw) {
        if (entry is! Map) continue;
        final mUrl = entry['url'] as String?;
        if (mUrl == null || mUrl.isEmpty) continue;
        final rawHeaders = entry['headers'] as Map? ?? const {};
        final headers = <String, String>{
          for (final e in rawHeaders.entries)
            if (e.key is String && e.value is String) e.key as String: e.value as String,
        };
        media.add(
          SniffedResource(
            url: mUrl,
            kind: entry['kind'] as String? ?? 'video',
            headers: headers,
          ),
        );
      }
      return SniffResult(
        title: raw['title'] as String? ?? '',
        html: raw['html'] as String? ?? '',
        media: media,
        cancelled: raw['cancelled'] as bool? ?? false,
      );
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> cancelSniff(String requestId) async {
    if (!isSupported) return;
    try {
      await _sniffer.invokeMethod<bool>('cancel', {'id': requestId});
    } catch (_) {}
  }

  static Future<void> updateForegroundNotification({
    required String title,
    required String subtitle,
    required int progressPercent,
    required bool indeterminate,
  }) async {
    if (!isSupported) return;
    try {
      await _foreground.invokeMethod<bool>('update', {
        'title': title,
        'subtitle': subtitle,
        'progress': progressPercent,
        'indeterminate': indeterminate,
      });
    } catch (_) {}
  }

  static Future<void> stopForegroundNotification() async {
    if (!isSupported) return;
    try {
      await _foreground.invokeMethod<bool>('stop');
    } catch (_) {}
  }
}
