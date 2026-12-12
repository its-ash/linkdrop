import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:theme/theme.dart';

import '../models/download_item.dart';
import '../services/parallel_downloader.dart';
import '../utils/file_kind.dart';
import '../utils/formatters.dart';

class DownloadTile extends StatelessWidget {
  const DownloadTile({
    super.key,
    required this.item,
    required this.progressListenable,
    required this.onOpen,
    required this.onShare,
    required this.onDetails,
    required this.onPause,
    required this.onResume,
    required this.onCancel,
    required this.onRetry,
    required this.onDelete,
    this.searchQuery = '',
  });

  final DownloadItem item;
  final ValueListenable<DownloadProgress?> progressListenable;
  final VoidCallback onOpen;
  final VoidCallback onShare;
  final VoidCallback onDetails;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onCancel;
  final VoidCallback onRetry;
  final VoidCallback onDelete;
  final String searchQuery;

  (UiStatus, String) get _statusInfo => switch (item.status) {
    DownloadStatus.queued => (UiStatus.neutral, 'Queued'),
    DownloadStatus.resolving => (UiStatus.info, 'Analyzing'),
    DownloadStatus.downloading => (UiStatus.accent, 'Downloading'),
    DownloadStatus.merging => (UiStatus.info, 'Merging'),
    DownloadStatus.paused => (UiStatus.warning, 'Paused'),
    DownloadStatus.completed => (UiStatus.success, 'Saved'),
    DownloadStatus.failed => (UiStatus.danger, 'Failed'),
    DownloadStatus.canceled => (UiStatus.neutral, 'Canceled'),
  };

  @override
  Widget build(BuildContext context) {
    final (status, label) = _statusInfo;
    final isActive = item.isActive;
    final isOpenable = item.status == DownloadStatus.completed;
    final kind = fileKindFor(item.mimeType, item.fileName);
    final kindStyle = FileKindStyle.of(context, kind);
    final text = context.text;
    final colors = context.colors;

    final metaParts = <String>[
      if (item.platform != null && item.platform!.isNotEmpty) item.platform!,
      if (item.qualityLabel != null && item.qualityLabel!.isNotEmpty) item.qualityLabel!,
      if (item.status == DownloadStatus.completed && item.totalBytes > 0) formatBytes(item.totalBytes),
      UiFormat.relativeTime(item.completedAt ?? item.createdAt),
    ];

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: UiSpace.lg, vertical: 5),
      child: UiCard(
        padding: const EdgeInsets.all(14),
        onTap: isOpenable ? onOpen : onDetails,
        onLongPress: onDetails,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _LeadingThumb(item: item, kind: kind, style: kindStyle),
                const SizedBox(width: UiSpace.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      searchQuery.isEmpty
                          ? Text(
                              item.displayTitle,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: text.titleSmall,
                            )
                          : UiHighlightText(
                              item.displayTitle,
                              searchQuery,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: text.titleSmall,
                            ),
                      const SizedBox(height: 4),
                      Text(
                        metaParts.join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: text.bodySmall,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: UiSpace.xs),
                if (isOpenable)
                  UiMenuButton<String>(
                    items: const [
                      UiMenuItem('open', 'Open', icon: Icons.open_in_new_rounded),
                      UiMenuItem('share', 'Share', icon: Icons.ios_share_rounded),
                      UiMenuItem('details', 'Details', icon: Icons.info_outline_rounded),
                      UiMenuItem.divider(),
                      UiMenuItem('delete', 'Delete', icon: Icons.delete_outline_rounded, destructive: true),
                    ],
                    onSelected: (action) {
                      switch (action) {
                        case 'open':
                          onOpen();
                        case 'share':
                          onShare();
                        case 'details':
                          onDetails();
                        case 'delete':
                          onDelete();
                      }
                    },
                  )
                else
                  UiStatusPill(label, status: status, dot: item.status == DownloadStatus.downloading),
              ],
            ),

            // Isolated live progress section (only this rebuilds on download ticks!)
            if (isActive || item.status == DownloadStatus.paused) ...[
              const SizedBox(height: UiSpace.md),
              ValueListenableBuilder<DownloadProgress?>(
                valueListenable: progressListenable,
                builder: (context, live, _) {
                  final received = live?.receivedBytes ?? item.receivedBytes;
                  final total = (live != null && live.totalBytes > 0) ? live.totalBytes : item.totalBytes;
                  final fraction = item.status == DownloadStatus.resolving || item.status == DownloadStatus.merging
                      ? null
                      : (total > 0 ? (received / total).clamp(0.0, 1.0) : null);
                  final speedStr = live != null ? formatSpeed(live.speedBytesPerSec) : '';
                  final etaStr = live != null ? formatEta(live.eta) : '';
                  final conns = live?.activeConnections ?? 0;

                  final telemetry = <String>[
                    if (live?.phaseLabel != null && live!.phaseLabel!.isNotEmpty) live.phaseLabel!,
                    if (total > 0)
                      '${formatBytes(received)} / ${formatBytes(total)}'
                    else if (received > 0)
                      formatBytes(received),
                    if (item.status == DownloadStatus.downloading && speedStr.isNotEmpty) speedStr,
                    if (item.status == DownloadStatus.downloading && etaStr.isNotEmpty) etaStr,
                    if (item.status == DownloadStatus.downloading && conns > 1) '${conns}x',
                  ];

                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      UiProgressBar(
                        fraction,
                        status: item.status == DownloadStatus.paused ? UiStatus.warning : UiStatus.accent,
                        height: 4,
                      ),
                      if (telemetry.isNotEmpty) ...[
                        const SizedBox(height: UiSpace.xs),
                        Text(telemetry.join(' · '), style: text.bodySmall),
                      ],
                    ],
                  );
                },
              ),
            ],

            if ((item.status == DownloadStatus.failed || item.status == DownloadStatus.paused) &&
                item.errorMessage != null &&
                item.errorMessage!.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                item.errorMessage!,
                style: text.bodySmall?.copyWith(
                  color: item.status == DownloadStatus.failed ? colors.danger : colors.warning,
                ),
              ),
            ],

            if (!isOpenable) ...[
              const SizedBox(height: 8),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: UiSpace.xs,
                runSpacing: UiSpace.xs,
                children: [
                  if (item.status == DownloadStatus.downloading && !item.isHls)
                    UiButton(
                      'Pause',
                      variant: UiButtonVariant.ghost,
                      size: UiSize.sm,
                      icon: Icons.pause_rounded,
                      onPressed: onPause,
                    ),
                  if (item.status == DownloadStatus.paused)
                    UiButton(
                      'Resume',
                      variant: UiButtonVariant.soft,
                      size: UiSize.sm,
                      icon: Icons.play_arrow_rounded,
                      onPressed: onResume,
                    ),
                  if (isActive || item.status == DownloadStatus.paused)
                    UiButton(
                      'Cancel',
                      variant: UiButtonVariant.ghost,
                      size: UiSize.sm,
                      icon: Icons.close_rounded,
                      onPressed: onCancel,
                    ),
                  if (item.status == DownloadStatus.failed || item.status == DownloadStatus.canceled)
                    UiButton(
                      'Retry',
                      variant: UiButtonVariant.soft,
                      size: UiSize.sm,
                      icon: Icons.refresh_rounded,
                      onPressed: onRetry,
                    ),
                  if (!isActive)
                    UiButton(
                      'Delete',
                      variant: UiButtonVariant.ghost,
                      size: UiSize.sm,
                      icon: Icons.delete_outline_rounded,
                      onPressed: onDelete,
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _LeadingThumb extends StatelessWidget {
  const _LeadingThumb({required this.item, required this.kind, required this.style});

  final DownloadItem item;
  final FileKind kind;
  final FileKindStyle style;

  @override
  Widget build(BuildContext context) {
    final fallback = UiIconBox(style.icon, color: style.color, size: 48);

    // 1. Local completed image thumbnail (zero network cost!).
    if (item.status == DownloadStatus.completed && kind == FileKind.image && item.filePath.isNotEmpty) {
      final f = File(item.filePath);
      if (f.existsSync()) {
        return ClipRRect(
          borderRadius: BorderRadius.circular(UiRadius.md),
          child: Image.file(
            f,
            width: 48,
            height: 48,
            fit: BoxFit.cover,
            cacheWidth: 160,
            errorBuilder: (_, _, _) => fallback,
          ),
        );
      }
    }

    // 2. Remote media thumbnail (YouTube / Instagram / TikTok / X / Vimeo / etc.).
    final thumb = item.thumbnailUrl;
    if (thumb != null && thumb.startsWith('http')) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(UiRadius.md),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Image.network(
              thumb,
              width: 48,
              height: 48,
              fit: BoxFit.cover,
              cacheWidth: 160,
              errorBuilder: (_, _, _) => fallback,
            ),
            if (kind == FileKind.video)
              Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: context.colors.scrim,
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.play_arrow_rounded, size: 16, color: context.colors.onSurfaceInverse),
              ),
          ],
        ),
      );
    }

    return fallback;
  }
}
