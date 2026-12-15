import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:theme/theme.dart';

import '../services/android_bridge.dart';
import '../services/app_settings.dart';
import '../services/download_manager.dart';
import '../services/extractors/extracted_media.dart';
import '../services/extractors/media_extractor_registry.dart';
import '../services/link_resolver.dart';
import '../utils/file_kind.dart';
import '../utils/formatters.dart';

/// Result returned when the user confirms a download inside [LinkInspectSheet].
class LinkInspectResult {
  const LinkInspectResult({
    this.media,
    this.selections = const [],
    this.quickDownloadUrl,
  });

  final ExtractedMedia? media;
  final List<DownloadSelection> selections;
  final String? quickDownloadUrl;

  bool get hasAction => quickDownloadUrl != null || (media != null && selections.isNotEmpty);
}

/// Interactive bottom sheet for adding a link, analyzing media from any platform,
/// picking resolution / audio format or carousel slides, and starting the download.
class LinkInspectSheet extends StatefulWidget {
  const LinkInspectSheet({super.key, this.initialUrl});

  final String? initialUrl;

  static Future<LinkInspectResult?> show(BuildContext context, {String? initialUrl}) {
    return showModalBottomSheet<LinkInspectResult>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => LinkInspectSheet(initialUrl: initialUrl),
    );
  }

  @override
  State<LinkInspectSheet> createState() => _LinkInspectSheetState();
}

enum _InspectPhase { input, loading, ready, error }

class _LinkInspectSheetState extends State<LinkInspectSheet> {
  final _urlController = TextEditingController();
  final _nameController = TextEditingController();

  _InspectPhase _phase = _InspectPhase.input;
  CancelToken? _cancelToken;
  ExtractedMedia? _media;
  String? _errorMessage;
  bool _requiresInstagramAuth = false;
  bool _signingIn = false;
  String _activeUrl = '';
  bool _audioTab = false;
  MediaVariant? _selectedVariant;
  Set<int> _selectedSlides = {};

  @override
  void initState() {
    super.initState();
    final initial = widget.initialUrl?.trim();
    if (initial != null && initial.isNotEmpty) {
      _urlController.text = initial;
      _startInspect(initial);
    }
  }

  @override
  void dispose() {
    _cancelToken?.cancel('sheet_closed');
    _urlController.dispose();
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = data?.text?.trim() ?? '';
    final extracted = extractUrl(raw) ?? raw;
    if (extracted.isEmpty) {
      if (mounted) context.showToast('Clipboard has no link.', status: UiStatus.warning);
      return;
    }
    _urlController.text = extracted;
    setState(() {});
    if (extractUrl(extracted) != null) {
      _startInspect(extractUrl(extracted)!);
    }
  }

  Future<void> _startInspect(String rawInput) async {
    final url = extractUrl(rawInput);
    if (url == null) {
      setState(() {
        _phase = _InspectPhase.error;
        _errorMessage = 'Enter a valid http:// or https:// URL.';
      });
      return;
    }

    _cancelToken?.cancel('restarted');
    final token = CancelToken();
    _cancelToken = token;

    setState(() {
      _activeUrl = url;
      _phase = _InspectPhase.loading;
      _errorMessage = null;
      _requiresInstagramAuth = false;
      _media = null;
    });

    try {
      final media = await DownloadManager.instance.inspectUrl(url, cancelToken: token);
      if (!mounted || token.isCancelled) return;

      final pref = AppSettings.instance.defaultQuality;
      final firstItem = media.items.first;
      final defaultVariant = DownloadManager.instance.pickPreferredVariant(firstItem, pref);

      _nameController.text = firstItem.suggestedFileName ?? sanitizeFileName(media.title);
      setState(() {
        _media = media;
        _selectedVariant = defaultVariant;
        _audioTab = defaultVariant.isAudioOnly && firstItem.videoVariants.isNotEmpty;
        _selectedSlides = {for (var i = 0; i < media.items.length; i++) i};
        _phase = _InspectPhase.ready;
      });
    } on MediaExtractException catch (e) {
      if (!mounted || token.isCancelled) return;
      setState(() {
        _phase = _InspectPhase.error;
        _errorMessage = e.message;
        _requiresInstagramAuth = e.requiresInstagramAuth && AndroidBridge.isSupported;
      });
    } on DioException catch (e) {
      if (!mounted || token.isCancelled || e.type == DioExceptionType.cancel) return;
      setState(() {
        _phase = _InspectPhase.error;
        _errorMessage = e.message ?? 'Network error while analyzing this link.';
        _requiresInstagramAuth = false;
      });
    } catch (e) {
      if (!mounted || token.isCancelled) return;
      setState(() {
        _phase = _InspectPhase.error;
        _errorMessage = e.toString();
        _requiresInstagramAuth = false;
      });
    }
  }

  Future<void> _signInInstagramAndRetry() async {
    if (_signingIn) return;
    setState(() => _signingIn = true);
    try {
      final status = await AndroidBridge.openInstagramLogin();
      if (!mounted) return;
      if (status.signedIn) {
        context.showToast('Signed in to Instagram', status: UiStatus.success);
        await _startInspect(_urlController.text);
      }
    } finally {
      if (mounted) setState(() => _signingIn = false);
    }
  }

  void _confirmDownload() {
    final media = _media;
    if (media == null) return;

    final selections = <DownloadSelection>[];
    if (media.isCarousel) {
      final sorted = _selectedSlides.toList()..sort();
      for (final idx in sorted) {
        if (idx >= 0 && idx < media.items.length) {
          final item = media.items[idx];
          selections.add(DownloadSelection(item: item, variant: item.bestVariant));
        }
      }
    } else {
      final item = media.items.first;
      final variant = _selectedVariant ?? item.bestVariant;
      final customName = _nameController.text.trim();
      selections.add(
        DownloadSelection(
          item: item,
          variant: variant,
          customFileName: customName.isNotEmpty ? customName : null,
        ),
      );
    }

    if (selections.isEmpty) return;
    Navigator.pop(context, LinkInspectResult(media: media, selections: selections));
  }

  void _quickDownloadInBackground() {
    final url = extractUrl(_activeUrl.isNotEmpty ? _activeUrl : _urlController.text);
    if (url == null) return;
    _cancelToken?.cancel('quick_download');
    Navigator.pop(context, LinkInspectResult(quickDownloadUrl: url));
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return Container(
      decoration: BoxDecoration(
        color: colors.surfaceRaised,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(UiRadius.xl)),
      ),
      padding: EdgeInsets.only(bottom: bottomInset),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.88),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Drag handle
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(top: 12, bottom: 8),
                  decoration: BoxDecoration(
                    color: colors.gray(4),
                    borderRadius: BorderRadius.circular(UiRadius.full),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(UiSpace.xl, UiSpace.xs, UiSpace.md, UiSpace.sm),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        switch (_phase) {
                          _InspectPhase.input => 'Download from link',
                          _InspectPhase.loading => 'Analyzing link…',
                          _InspectPhase.ready => 'Ready to download',
                          _InspectPhase.error => 'Could not extract media',
                        },
                        style: context.text.titleLarge,
                      ),
                    ),
                    UiIconButton(
                      Icons.close_rounded,
                      tooltip: 'Close',
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(UiSpace.xl, UiSpace.xs, UiSpace.xl, UiSpace.lg),
                  child: switch (_phase) {
                    _InspectPhase.input => _buildInputView(context),
                    _InspectPhase.loading => _buildLoadingView(context),
                    _InspectPhase.ready => _buildReadyView(context),
                    _InspectPhase.error => _buildErrorView(context),
                  },
                ),
              ),
              _buildFooter(context),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInputView(BuildContext context) {
    final detected = extractUrl(_urlController.text);
    final platform = detected != null ? detectPlatformName(detected) : null;

    return UiColumn(
      gap: UiSpace.md,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        UiTextField(
          label: 'Video, media, or file URL',
          hint: 'https://youtube.com/watch?v=... or any link',
          controller: _urlController,
          autofocus: true,
          prefixIcon: Icons.link_rounded,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.go,
          onChanged: (_) => setState(() {}),
          onSubmitted: (v) => _startInspect(v),
          suffix: UiIconButton(
            Icons.content_paste_rounded,
            tooltip: 'Paste',
            size: UiSize.sm,
            onPressed: _pasteFromClipboard,
          ),
        ),
        if (platform != null)
          Row(
            children: [
              UiTag(
                platform,
                icon: platformIconFor(platform),
                status: UiStatus.accent,
              ),
            ],
          ),
        Text(
          'Supports YouTube, Instagram, Facebook, TikTok, X, Reddit, Pinterest, Vimeo, Threads, Dailymotion, HLS streams, direct files, and web video pages.',
          style: context.text.bodySmall,
        ),
      ],
    );
  }

  Widget _buildLoadingView(BuildContext context) {
    final platform = detectPlatformName(_activeUrl);
    return UiColumn(
      gap: UiSpace.md,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        UiCard(
          variant: UiCardVariant.filled,
          padding: const EdgeInsets.all(UiSpace.md),
          child: Row(
            children: [
              UiIconBox(platformIconFor(platform), status: UiStatus.accent, size: 40),
              const SizedBox(width: UiSpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Checking $platform', style: context.text.titleSmall),
                    const SizedBox(height: 2),
                    Text(_activeUrl, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.bodySmall),
                  ],
                ),
              ),
              const SizedBox(width: UiSpace.sm),
              const UiSpinner(size: 20),
            ],
          ),
        ),
        const UiShimmer(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              UiSkeleton.box(height: 68, radius: UiRadius.md),
              SizedBox(height: UiSpace.sm),
              UiSkeleton.box(height: 44, radius: UiRadius.md),
              SizedBox(height: UiSpace.sm),
              UiSkeleton.box(height: 44, radius: UiRadius.md),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildReadyView(BuildContext context) {
    final media = _media!;
    final firstItem = media.items.first;
    final videoVariants = firstItem.videoVariants;
    final audioVariants = firstItem.audioVariants;
    final showTypeToggle = !media.isCarousel && videoVariants.isNotEmpty && audioVariants.isNotEmpty;
    final visibleVariants = showTypeToggle
        ? (_audioTab ? audioVariants : videoVariants)
        : firstItem.variants;

    return UiColumn(
      gap: UiSpace.md,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Media header card
        UiCard(
          variant: UiCardVariant.filled,
          padding: const EdgeInsets.all(UiSpace.md),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _MediaThumb(url: media.thumbnailUrl, platform: media.platform),
              const SizedBox(width: UiSpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: UiSpace.xs,
                      runSpacing: UiSpace.xs,
                      children: [
                        UiTag(media.platform, icon: platformIconFor(media.platform), status: UiStatus.accent),
                        if (media.duration != null && media.duration!.inSeconds > 0)
                          UiTag(formatMediaDuration(media.duration), status: UiStatus.neutral),
                        if (media.isCarousel)
                          UiTag('${media.items.length} items', status: UiStatus.info),
                      ],
                    ),
                    const SizedBox(height: UiSpace.xs),
                    Text(media.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: context.text.titleSmall),
                    if (media.author != null && media.author!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(media.author!, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.bodySmall),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),

        // Carousel slide selector
        if (media.isCarousel) ...[
          Row(
            children: [
              Expanded(child: Text('Select items', style: context.text.titleSmall)),
              UiButton(
                _selectedSlides.length == media.items.length ? 'Clear all' : 'Select all',
                variant: UiButtonVariant.ghost,
                size: UiSize.sm,
                onPressed: () {
                  setState(() {
                    if (_selectedSlides.length == media.items.length) {
                      _selectedSlides.clear();
                    } else {
                      _selectedSlides = {for (var i = 0; i < media.items.length; i++) i};
                    }
                  });
                },
              ),
            ],
          ),
          UiListGroup(
            children: [
              for (var i = 0; i < media.items.length; i++)
                UiCheckboxTile(
                  media.items[i].label ?? 'Item ${i + 1}',
                  subtitle: media.items[i].bestVariant.label,
                  value: _selectedSlides.contains(i),
                  onChanged: (checked) {
                    setState(() {
                      if (checked == true) {
                        _selectedSlides.add(i);
                      } else {
                        _selectedSlides.remove(i);
                      }
                    });
                  },
                ),
            ],
          ),
        ] else ...[
          if (showTypeToggle)
            UiSegmentedControl<bool>(
              const [
                UiSegment(false, label: 'Video', icon: Icons.videocam_rounded),
                UiSegment(true, label: 'Audio', icon: Icons.audiotrack_rounded),
              ],
              value: _audioTab,
              expand: true,
              onChanged: (isAudio) {
                setState(() {
                  _audioTab = isAudio;
                  final list = isAudio ? audioVariants : videoVariants;
                  if (list.isNotEmpty) _selectedVariant = list.first;
                });
              },
            ),

          if (visibleVariants.length > 1) ...[
            Text('Quality', style: context.text.titleSmall),
            UiColumn(
              gap: UiSpace.xs,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final v in visibleVariants) _buildVariantCard(context, v),
              ],
            ),
          ] else if (visibleVariants.length == 1) ...[
            _buildVariantCard(context, visibleVariants.first),
          ],

          UiTextField(
            label: 'File name',
            controller: _nameController,
            prefixIcon: Icons.edit_outlined,
            helper: 'Saved to Downloads/LinkDrop',
          ),
        ],
      ],
    );
  }

  Widget _buildVariantCard(BuildContext context, MediaVariant v) {
    final selected = _selectedVariant?.id == v.id;
    final meta = <String>[
      if (v.fileSizeBytes != null && v.fileSizeBytes! > 0) formatBytes(v.fileSizeBytes!),
      if (v.needsMux) 'HD + Audio merge',
      if (v.isHls) 'Multi-segment stream',
    ];

    return UiCard(
      selected: selected,
      padding: const EdgeInsets.symmetric(horizontal: UiSpace.md, vertical: UiSpace.sm),
      onTap: () => setState(() => _selectedVariant = v),
      child: Row(
        children: [
          Icon(
            selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
            size: 20,
            color: selected ? context.colors.accent : context.colors.textSubtle,
          ),
          const SizedBox(width: UiSpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(v.label, style: context.text.titleSmall),
                if (meta.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(meta.join(' · '), style: context.text.bodySmall),
                ],
              ],
            ),
          ),
          if (v.height != null && v.height! >= 1080 && !v.isAudioOnly)
            const UiStatusPill('HD', status: UiStatus.success),
        ],
      ),
    );
  }

  Widget _buildErrorView(BuildContext context) {
    return UiColumn(
      gap: UiSpace.md,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        UiAlert(
          _errorMessage ?? 'Unable to extract media from this URL.',
          title: _requiresInstagramAuth ? 'Instagram sign-in required' : 'Extraction failed',
          status: _requiresInstagramAuth ? UiStatus.warning : UiStatus.danger,
        ),
        if (_requiresInstagramAuth)
          Text(
            'Sign in with your own Instagram account to download stories or private posts you are authorized to view. Session cookies stay local on this device.',
            style: context.text.bodySmall,
          ),
        UiTextField(
          label: 'Edit URL',
          controller: _urlController,
          prefixIcon: Icons.link_rounded,
          onSubmitted: (v) => _startInspect(v),
        ),
      ],
    );
  }

  Widget _buildFooter(BuildContext context) {
    final colors = context.colors;
    final children = switch (_phase) {
      _InspectPhase.input => [
          UiButton('Cancel', variant: UiButtonVariant.outline, onPressed: () => Navigator.pop(context)),
          UiButton(
            'Analyze link',
            icon: Icons.search_rounded,
            onPressed: extractUrl(_urlController.text) != null ? () => _startInspect(_urlController.text) : null,
          ),
        ],
      _InspectPhase.loading => [
          UiButton('Cancel', variant: UiButtonVariant.outline, onPressed: () => Navigator.pop(context)),
          UiButton(
            'Background download',
            variant: UiButtonVariant.soft,
            icon: Icons.download_rounded,
            onPressed: _quickDownloadInBackground,
          ),
        ],
      _InspectPhase.ready => [
          UiButton('Cancel', variant: UiButtonVariant.outline, onPressed: () => Navigator.pop(context)),
          UiButton(
            _media!.isCarousel ? 'Download (${_selectedSlides.length})' : 'Download',
            icon: Icons.download_rounded,
            onPressed: (!_media!.isCarousel || _selectedSlides.isNotEmpty) ? _confirmDownload : null,
          ),
        ],
      _InspectPhase.error => _requiresInstagramAuth
          ? [
              UiButton('Cancel', variant: UiButtonVariant.outline, onPressed: () => Navigator.pop(context)),
              UiButton(
                _signingIn ? 'Opening login…' : 'Sign in to Instagram',
                icon: Icons.login_rounded,
                onPressed: _signingIn ? null : _signInInstagramAndRetry,
              ),
            ]
          : [
              if (_activeUrl.isNotEmpty)
                UiButton(
                  'Open in browser',
                  variant: UiButtonVariant.outline,
                  icon: Icons.open_in_new_rounded,
                  onPressed: () => UiUrl.open(_activeUrl),
                ),
              UiButton(
                'Retry',
                icon: Icons.refresh_rounded,
                onPressed: () => _startInspect(_urlController.text),
              ),
            ],
    };

    return Container(
      padding: const EdgeInsets.fromLTRB(UiSpace.xl, UiSpace.sm, UiSpace.xl, UiSpace.md),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: colors.border)),
      ),
      child: UiButtonBar(children, expand: true),
    );
  }
}

class _MediaThumb extends StatelessWidget {
  const _MediaThumb({required this.url, required this.platform});

  final String? url;
  final String platform;

  @override
  Widget build(BuildContext context) {
    final fallback = UiIconBox(platformIconFor(platform), status: UiStatus.accent, size: 64);
    if (url == null || url!.isEmpty) return fallback;
    return ClipRRect(
      borderRadius: BorderRadius.circular(UiRadius.md),
      child: Image.network(
        url!,
        width: 84,
        height: 64,
        fit: BoxFit.cover,
        cacheWidth: 240,
        errorBuilder: (_, _, _) => fallback,
      ),
    );
  }
}
