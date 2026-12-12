import 'dart:convert';

enum DownloadStatus {
  queued,
  resolving,
  downloading,
  merging,
  paused,
  completed,
  failed,
  canceled,
}

class DownloadItem {
  const DownloadItem({
    required this.id,
    required this.url,
    required this.fileName,
    required this.filePath,
    required this.status,
    required this.createdAt,
    this.mimeType,
    this.totalBytes = 0,
    this.receivedBytes = 0,
    this.errorMessage,
    this.platform,
    this.title,
    this.thumbnailUrl,
    this.qualityLabel,
    this.resolvedUrl,
    this.audioUrl,
    this.headersJson,
    this.contentUri,
    this.isHls = false,
    this.maxConnections,
    this.completedAt,
  });

  final String id;
  final String url;
  final String fileName;
  final String filePath;
  final DownloadStatus status;
  final DateTime createdAt;
  final String? mimeType;
  final int totalBytes;
  final int receivedBytes;
  final String? errorMessage;

  final String? platform;
  final String? title;
  final String? thumbnailUrl;
  final String? qualityLabel;
  final String? resolvedUrl;
  final String? audioUrl;
  final String? headersJson;
  final String? contentUri;
  final bool isHls;
  final int? maxConnections;
  final DateTime? completedAt;

  double get progress => totalBytes > 0 ? (receivedBytes / totalBytes).clamp(0.0, 1.0) : 0;

  bool get isActive =>
      status == DownloadStatus.queued ||
      status == DownloadStatus.resolving ||
      status == DownloadStatus.downloading ||
      status == DownloadStatus.merging;

  String get displayTitle => (title != null && title!.trim().isNotEmpty) ? title!.trim() : fileName;

  String get openTarget => (contentUri != null && contentUri!.isNotEmpty) ? contentUri! : filePath;

  Map<String, String> get headers {
    if (headersJson == null || headersJson!.isEmpty) return const {};
    try {
      final decoded = jsonDecode(headersJson!);
      if (decoded is Map) {
        return {
          for (final e in decoded.entries)
            if (e.key is String && e.value is String) e.key as String: e.value as String,
        };
      }
    } catch (_) {}
    return const {};
  }

  DownloadItem copyWith({
    String? url,
    String? fileName,
    String? filePath,
    DownloadStatus? status,
    String? mimeType,
    int? totalBytes,
    int? receivedBytes,
    String? errorMessage,
    bool clearError = false,
    String? platform,
    String? title,
    String? thumbnailUrl,
    String? qualityLabel,
    String? resolvedUrl,
    String? audioUrl,
    bool clearAudioUrl = false,
    String? headersJson,
    String? contentUri,
    bool? isHls,
    int? maxConnections,
    DateTime? completedAt,
  }) {
    return DownloadItem(
      id: id,
      url: url ?? this.url,
      fileName: fileName ?? this.fileName,
      filePath: filePath ?? this.filePath,
      status: status ?? this.status,
      createdAt: createdAt,
      mimeType: mimeType ?? this.mimeType,
      totalBytes: totalBytes ?? this.totalBytes,
      receivedBytes: receivedBytes ?? this.receivedBytes,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      platform: platform ?? this.platform,
      title: title ?? this.title,
      thumbnailUrl: thumbnailUrl ?? this.thumbnailUrl,
      qualityLabel: qualityLabel ?? this.qualityLabel,
      resolvedUrl: resolvedUrl ?? this.resolvedUrl,
      audioUrl: clearAudioUrl ? null : (audioUrl ?? this.audioUrl),
      headersJson: headersJson ?? this.headersJson,
      contentUri: contentUri ?? this.contentUri,
      isHls: isHls ?? this.isHls,
      maxConnections: maxConnections ?? this.maxConnections,
      completedAt: completedAt ?? this.completedAt,
    );
  }

  Map<String, Object?> toMap() => {
    'id': id,
    'url': url,
    'fileName': fileName,
    'filePath': filePath,
    'status': status.name,
    'createdAt': createdAt.toIso8601String(),
    'mimeType': mimeType,
    'totalBytes': totalBytes,
    'receivedBytes': receivedBytes,
    'errorMessage': errorMessage,
    'platform': platform,
    'title': title,
    'thumbnailUrl': thumbnailUrl,
    'qualityLabel': qualityLabel,
    'resolvedUrl': resolvedUrl,
    'audioUrl': audioUrl,
    'headersJson': headersJson,
    'contentUri': contentUri,
    'isHls': isHls ? 1 : 0,
    'maxConnections': maxConnections,
    'completedAt': completedAt?.toIso8601String(),
  };

  factory DownloadItem.fromMap(Map<String, Object?> map) {
    final rawStatus = map['status'] as String? ?? 'failed';
    final status = DownloadStatus.values.firstWhere(
      (s) => s.name == rawStatus,
      orElse: () => DownloadStatus.failed,
    );
    final rawCompleted = map['completedAt'] as String?;
    return DownloadItem(
      id: map['id'] as String,
      url: map['url'] as String,
      fileName: map['fileName'] as String,
      filePath: map['filePath'] as String,
      status: status,
      createdAt: DateTime.tryParse(map['createdAt'] as String? ?? '') ?? DateTime.now(),
      mimeType: map['mimeType'] as String?,
      totalBytes: map['totalBytes'] as int? ?? 0,
      receivedBytes: map['receivedBytes'] as int? ?? 0,
      errorMessage: map['errorMessage'] as String?,
      platform: map['platform'] as String?,
      title: map['title'] as String?,
      thumbnailUrl: map['thumbnailUrl'] as String?,
      qualityLabel: map['qualityLabel'] as String?,
      resolvedUrl: map['resolvedUrl'] as String?,
      audioUrl: map['audioUrl'] as String?,
      headersJson: map['headersJson'] as String?,
      contentUri: map['contentUri'] as String?,
      isHls: (map['isHls'] as int? ?? 0) == 1,
      maxConnections: map['maxConnections'] as int?,
      completedAt: rawCompleted != null ? DateTime.tryParse(rawCompleted) : null,
    );
  }
}
