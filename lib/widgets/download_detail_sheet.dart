import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:theme/theme.dart';

import '../models/download_item.dart';
import '../utils/formatters.dart';

/// Detail sheet for any download item showing metadata, copyable link, and actions.
class DownloadDetailSheet {
  DownloadDetailSheet._();

  static Future<void> show(
    BuildContext context, {
    required DownloadItem item,
    required VoidCallback onOpen,
    required VoidCallback onShare,
    required VoidCallback onDelete,
  }) async {
    final entries = <UiKeyValue>[
      UiKeyValue('File', item.fileName, copyable: true),
      if (item.platform != null && item.platform!.isNotEmpty) UiKeyValue('Platform', item.platform!),
      if (item.qualityLabel != null && item.qualityLabel!.isNotEmpty) UiKeyValue('Quality', item.qualityLabel!),
      if (item.totalBytes > 0) UiKeyValue('Size', formatBytes(item.totalBytes)),
      if (item.mimeType != null && item.mimeType!.isNotEmpty) UiKeyValue('Type', item.mimeType!),
      UiKeyValue('Status', item.status.name.toUpperCase()),
      UiKeyValue('Added', UiFormat.relativeTime(item.createdAt)),
      if (item.filePath.isNotEmpty) UiKeyValue('Saved to', item.filePath, stacked: true, copyable: true),
      UiKeyValue('Source URL', item.url, stacked: true, copyable: true, maxLines: 3),
    ];

    await UiSheet.show<void>(
      context,
      title: item.displayTitle,
      actions: [
        if (item.status == DownloadStatus.completed) ...[
          Builder(
            builder: (ctx) => UiButton(
              'Share',
              variant: UiButtonVariant.outline,
              icon: Icons.ios_share_rounded,
              onPressed: () {
                Navigator.pop(ctx);
                onShare();
              },
            ),
          ),
          Builder(
            builder: (ctx) => UiButton(
              'Open',
              icon: Icons.open_in_new_rounded,
              onPressed: () {
                Navigator.pop(ctx);
                onOpen();
              },
            ),
          ),
        ] else
          Builder(
            builder: (ctx) => UiButton(
              'Close',
              variant: UiButtonVariant.outline,
              onPressed: () => Navigator.pop(ctx),
            ),
          ),
      ],
      child: UiColumn(
        gap: UiSpace.md,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          UiListGroup(children: [UiKeyValueList(entries)]),
          Row(
            children: [
              Expanded(
                child: UiButton(
                  'Copy link',
                  variant: UiButtonVariant.secondary,
                  size: UiSize.sm,
                  icon: Icons.copy_rounded,
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: item.url));
                    context.showToast('Link copied', status: UiStatus.success);
                  },
                ),
              ),
              const SizedBox(width: UiSpace.sm),
              Expanded(
                child: UiButton(
                  'Open source',
                  variant: UiButtonVariant.secondary,
                  size: UiSize.sm,
                  icon: Icons.public_rounded,
                  onPressed: () => UiUrl.open(item.url),
                ),
              ),
            ],
          ),
          Builder(
            builder: (ctx) => UiButton(
              'Delete download',
              variant: UiButtonVariant.ghost,
              size: UiSize.sm,
              status: UiStatus.danger,
              icon: Icons.delete_outline_rounded,
              onPressed: () {
                Navigator.pop(ctx);
                onDelete();
              },
            ),
          ),
        ],
      ),
    );
  }
}
