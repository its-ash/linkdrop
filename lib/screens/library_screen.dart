import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:theme/theme.dart';

import '../models/download_item.dart';
import '../services/app_settings.dart';
import '../services/download_manager.dart';
import '../services/extractors/media_extractor_registry.dart';
import '../services/link_resolver.dart';
import '../services/share_intent_service.dart';
import '../utils/file_kind.dart';
import '../utils/formatters.dart';
import '../widgets/download_detail_sheet.dart';
import '../widgets/download_tile.dart';
import '../widgets/link_inspect_sheet.dart';
import 'settings_screen.dart';

enum _LibraryFilter { all, active, videos, audio, images, files, failed }

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> with WidgetsBindingObserver {
  List<DownloadItem> _items = [];
  StreamSubscription<List<DownloadItem>>? _itemsSub;
  StreamSubscription<String>? _shareSub;

  final _searchController = TextEditingController();
  bool _showSearch = false;
  String _searchQuery = '';
  _LibraryFilter _filter = _LibraryFilter.all;

  // Serialized queue of incoming shared links so sheets never stack on top of each other.
  final Queue<String> _shareQueue = Queue<String>();
  bool _inspectSheetOpen = false;

  // Smart clipboard suggestion state.
  String? _clipboardUrl;
  String? _dismissedClipboardUrl;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _items = DownloadManager.instance.items;
    _itemsSub = DownloadManager.instance.itemsStream.listen((items) {
      if (mounted) setState(() => _items = items);
    });
    _shareSub = ShareIntentService.instance.sharedText.listen(_enqueueSharedText);

    final pending = ShareIntentService.instance.consumePending();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final text in pending) {
        _enqueueSharedText(text);
      }
      unawaited(_checkClipboard());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _itemsSub?.cancel();
    _shareSub?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_checkClipboard());
    }
  }

  Future<void> _checkClipboard() async {
    if (!AppSettings.instance.detectClipboard) return;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final raw = data?.text?.trim() ?? '';
      final url = extractUrl(raw);
      if (!mounted) return;
      if (url == null || url == _dismissedClipboardUrl || DownloadManager.instance.isInProgress(url)) {
        return;
      }
      if (_clipboardUrl != url) {
        setState(() => _clipboardUrl = url);
      }
    } catch (_) {}
  }

  void _enqueueSharedText(String sharedText) {
    final url = extractUrl(sharedText);
    if (url == null) {
      if (mounted) {
        context.showToast('No downloadable link found in the shared content.', status: UiStatus.warning);
      }
      return;
    }
    if (DownloadManager.instance.isInProgress(url)) {
      if (mounted) context.showToast('Already downloading this link.', status: UiStatus.info);
      return;
    }
    if (AppSettings.instance.autoStartOnShare) {
      unawaited(DownloadManager.instance.startFromSharedUrl(url));
      if (mounted) {
        context.showToast('Started downloading from ${detectPlatformName(url)}', status: UiStatus.info);
      }
      return;
    }
    _shareQueue.addLast(url);
    unawaited(_drainShareQueue());
  }

  Future<void> _drainShareQueue() async {
    if (_inspectSheetOpen || !mounted) return;
    while (_shareQueue.isNotEmpty && mounted) {
      final url = _shareQueue.removeFirst();
      await _openInspectSheet(initialUrl: url);
    }
  }

  Future<void> _openInspectSheet({String? initialUrl}) async {
    if (_inspectSheetOpen || !mounted) return;
    _inspectSheetOpen = true;
    try {
      final result = await LinkInspectSheet.show(context, initialUrl: initialUrl);
      if (!mounted || result == null || !result.hasAction) return;

      if (result.quickDownloadUrl != null) {
        unawaited(DownloadManager.instance.startFromSharedUrl(result.quickDownloadUrl!));
        context.showToast('Downloading in background…', status: UiStatus.info);
      } else if (result.media != null && result.selections.isNotEmpty) {
        try {
          await DownloadManager.instance.enqueueSelections(result.media!, result.selections);
          if (!mounted) return;
          final count = result.selections.length;
          context.showToast(
            count == 1 ? 'Download started' : 'Started $count downloads',
            status: UiStatus.success,
          );
        } catch (e) {
          if (mounted) context.showToast(e.toString(), status: UiStatus.warning);
        }
      }
    } finally {
      _inspectSheetOpen = false;
    }
  }

  Future<void> _openFile(DownloadItem item) async {
    final ok = await DownloadManager.instance.openItem(item);
    if (!ok && mounted) {
      context.showToast('Could not open ${item.fileName}. File may have been moved.', status: UiStatus.danger);
    }
  }

  Future<void> _shareFile(DownloadItem item) async {
    final ok = await DownloadManager.instance.shareItem(item);
    if (!ok && mounted) {
      context.showToast('Could not share ${item.fileName}.', status: UiStatus.danger);
    }
  }

  Future<void> _confirmDelete(DownloadItem item) async {
    final confirmed = await UiDialog.confirm(
      context,
      title: 'Delete download?',
      message: item.status == DownloadStatus.completed
          ? '${item.fileName} will be removed from LinkDrop and deleted from Downloads/LinkDrop.'
          : '${item.fileName} will be removed from your library.',
      confirmLabel: 'Delete',
      destructive: true,
    );
    if (confirmed) {
      await DownloadManager.instance.deleteCompletedFile(item.id);
    }
  }

  List<DownloadItem> get _filteredItems {
    final q = _searchQuery.trim().toLowerCase();
    return _items.where((item) {
      final matchesFilter = switch (_filter) {
        _LibraryFilter.all => true,
        _LibraryFilter.active => item.isActive || item.status == DownloadStatus.paused,
        _LibraryFilter.videos => fileKindFor(item.mimeType, item.fileName) == FileKind.video,
        _LibraryFilter.audio => fileKindFor(item.mimeType, item.fileName) == FileKind.audio,
        _LibraryFilter.images => fileKindFor(item.mimeType, item.fileName) == FileKind.image,
        _LibraryFilter.files => const {
            FileKind.pdf,
            FileKind.archive,
            FileKind.document,
            FileKind.generic,
          }.contains(fileKindFor(item.mimeType, item.fileName)),
        _LibraryFilter.failed =>
          item.status == DownloadStatus.failed || item.status == DownloadStatus.canceled,
      };
      if (!matchesFilter) return false;
      if (q.isEmpty) return true;
      return item.displayTitle.toLowerCase().contains(q) ||
          item.fileName.toLowerCase().contains(q) ||
          (item.platform?.toLowerCase().contains(q) ?? false) ||
          item.url.toLowerCase().contains(q);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _filteredItems;
    final hasAny = _items.isNotEmpty;

    return UiScaffold.slivers(
      padding: EdgeInsets.zero,
      appBar: UiAppBar(
        title: 'LinkDrop',
        actions: [
          if (hasAny)
            UiIconButton(
              _showSearch ? Icons.search_off_rounded : Icons.search_rounded,
              tooltip: _showSearch ? 'Close search' : 'Search downloads',
              onPressed: () {
                setState(() {
                  _showSearch = !_showSearch;
                  if (!_showSearch) {
                    _searchController.clear();
                    _searchQuery = '';
                  }
                });
              },
            ),
          UiIconButton(
            Icons.settings_outlined,
            tooltip: 'Settings',
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen())),
          ),
        ],
      ),
      fab: UiFab(
        Icons.add_link_rounded,
        label: 'Add link',
        onPressed: () => _openInspectSheet(),
      ),
      slivers: [
        // Live transfer summary bar (isolated rebuilds via ValueListenableBuilder!)
        SliverToBoxAdapter(
          child: ValueListenableBuilder<TransferSummary>(
            valueListenable: DownloadManager.instance.summaryNotifier,
            builder: (context, summary, _) {
              if (!summary.hasActivity) return const SizedBox.shrink();
              final speedStr = formatSpeed(summary.totalSpeedBytesPerSec);
              final msg = <String>[
                if (summary.activeCount > 0)
                  '${summary.activeCount} active ${summary.activeCount == 1 ? 'download' : 'downloads'}',
                if (summary.queuedCount > 0) '${summary.queuedCount} queued',
                if (speedStr.isNotEmpty) speedStr,
              ].join(' · ');
              return Padding(
                padding: const EdgeInsets.fromLTRB(UiSpace.lg, UiSpace.sm, UiSpace.lg, 0),
                child: UiAlert(
                  msg,
                  status: UiStatus.accent,
                  icon: Icons.downloading_rounded,
                ),
              );
            },
          ),
        ),

        // Smart clipboard detection banner
        if (_clipboardUrl != null)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(UiSpace.lg, UiSpace.sm, UiSpace.lg, 0),
              child: UiCard(
                variant: UiCardVariant.filled,
                padding: const EdgeInsets.all(UiSpace.md),
                child: Row(
                  children: [
                    UiIconBox(
                      platformIconFor(detectPlatformName(_clipboardUrl!)),
                      status: UiStatus.accent,
                      size: 40,
                    ),
                    const SizedBox(width: UiSpace.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Copied ${detectPlatformName(_clipboardUrl!)} link',
                            style: context.text.titleSmall,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _clipboardUrl!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.text.bodySmall,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: UiSpace.xs),
                    UiButton(
                      'Get',
                      size: UiSize.sm,
                      onPressed: () {
                        final target = _clipboardUrl!;
                        setState(() {
                          _dismissedClipboardUrl = target;
                          _clipboardUrl = null;
                        });
                        _openInspectSheet(initialUrl: target);
                      },
                    ),
                    UiIconButton(
                      Icons.close_rounded,
                      tooltip: 'Dismiss',
                      size: UiSize.sm,
                      onPressed: () {
                        setState(() {
                          _dismissedClipboardUrl = _clipboardUrl;
                          _clipboardUrl = null;
                        });
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),

        // Search + filter bar when items exist
        if (hasAny) ...[
          if (_showSearch)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(UiSpace.lg, UiSpace.md, UiSpace.lg, UiSpace.xs),
                child: UiSearchField(
                  controller: _searchController,
                  autofocus: true,
                  hint: 'Search by title, platform, or file name',
                  debounce: const Duration(milliseconds: 120),
                  onChanged: (q) => setState(() => _searchQuery = q),
                  onClear: () => setState(() => _searchQuery = ''),
                ),
              ),
            ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(UiSpace.lg, UiSpace.md, UiSpace.lg, UiSpace.sm),
              child: UiChoiceChips<_LibraryFilter>(
                scrollable: true,
                value: _filter,
                onChanged: (v) => setState(() => _filter = v),
                options: [
                  UiChoice(_LibraryFilter.all, 'All (${_items.length})'),
                  if (_items.any((i) => i.isActive || i.status == DownloadStatus.paused))
                    const UiChoice(_LibraryFilter.active, 'Active', icon: Icons.downloading_rounded),
                  const UiChoice(_LibraryFilter.videos, 'Videos', icon: Icons.play_circle_outline_rounded),
                  const UiChoice(_LibraryFilter.audio, 'Audio', icon: Icons.audiotrack_rounded),
                  const UiChoice(_LibraryFilter.images, 'Images', icon: Icons.image_outlined),
                  const UiChoice(_LibraryFilter.files, 'Files', icon: Icons.insert_drive_file_outlined),
                  if (_items.any((i) => i.status == DownloadStatus.failed || i.status == DownloadStatus.canceled))
                    const UiChoice(_LibraryFilter.failed, 'Failed', icon: Icons.error_outline_rounded),
                ],
              ),
            ),
          ),
        ],

        // Empty or filtered-empty states
        if (!hasAny)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(UiSpace.xl, UiSpace.xl, UiSpace.xl, 96),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  UiEmptyState(
                    title: 'Ready to download',
                    message:
                        'Paste a link or share from any app. LinkDrop extracts videos, audio, photos, and files with multi-threaded speed.',
                    icon: Icons.download_for_offline_outlined,
                    action: UiButton(
                      'Add link',
                      icon: Icons.add_link_rounded,
                      onPressed: () => _openInspectSheet(),
                    ),
                  ),
                  const SizedBox(height: UiSpace.lg),
                  const Wrap(
                    alignment: WrapAlignment.center,
                    spacing: UiSpace.xs,
                    runSpacing: UiSpace.xs,
                    children: [
                      UiTag('YouTube'),
                      UiTag('Instagram'),
                      UiTag('Facebook'),
                      UiTag('TikTok'),
                      UiTag('X'),
                      UiTag('Reddit'),
                      UiTag('Pinterest'),
                      UiTag('Vimeo'),
                      UiTag('Any site'),
                    ],
                  ),
                ],
              ),
            ),
          )
        else if (filtered.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: UiEmptyState(
              title: 'No matching downloads',
              message: 'Try clearing your search or switching the filter.',
              icon: Icons.filter_list_off_rounded,
              action: UiButton(
                'Reset filters',
                variant: UiButtonVariant.outline,
                onPressed: () {
                  _searchController.clear();
                  setState(() {
                    _searchQuery = '';
                    _filter = _LibraryFilter.all;
                  });
                },
              ),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.only(bottom: 96),
            sliver: SliverList.builder(
              itemCount: filtered.length,
              itemBuilder: (context, index) {
                final item = filtered[index];
                return DownloadTile(
                  key: ValueKey(item.id),
                  item: item,
                  searchQuery: _searchQuery,
                  progressListenable: DownloadManager.instance.progressFor(item.id),
                  onOpen: () => _openFile(item),
                  onShare: () => _shareFile(item),
                  onDetails: () => DownloadDetailSheet.show(
                    context,
                    item: item,
                    onOpen: () => _openFile(item),
                    onShare: () => _shareFile(item),
                    onDelete: () => _confirmDelete(item),
                  ),
                  onPause: () => DownloadManager.instance.pause(item.id),
                  onResume: () => DownloadManager.instance.resume(item.id),
                  onCancel: () => DownloadManager.instance.cancel(item.id),
                  onRetry: () => DownloadManager.instance.retry(item.id),
                  onDelete: () => _confirmDelete(item),
                );
              },
            ),
          ),
      ],
    );
  }
}
