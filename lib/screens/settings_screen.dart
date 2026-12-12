import 'package:flutter/material.dart';
import 'package:theme/theme.dart';

import '../services/android_bridge.dart';
import '../services/app_settings.dart';
import '../services/download_manager.dart';
import '../utils/formatters.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  int? _freeBytes;

  @override
  void initState() {
    super.initState();
    _loadStorage();
  }

  Future<void> _loadStorage() async {
    final free = await AndroidBridge.availableStorageBytes();
    if (mounted) setState(() => _freeBytes = free);
  }

  Future<void> _pickQuality(BuildContext context, QualityPreference current) async {
    final picked = await UiActionSheet.show<QualityPreference>(
      context,
      title: 'Default video quality',
      message: 'Pre-selected in the preview sheet and used when auto-starting downloads.',
      actions: [
        for (final q in QualityPreference.values)
          UiSheetAction(
            q.label,
            value: q,
            icon: q == current ? Icons.check_rounded : Icons.high_quality_outlined,
          ),
      ],
    );
    if (picked != null) {
      await AppSettings.instance.setDefaultQuality(picked);
    }
  }

  Future<void> _showSupportedPlatforms(BuildContext context) async {
    await UiSheet.show<void>(
      context,
      title: 'Supported platforms',
      child: const UiColumn(
        gap: UiSpace.sm,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          UiListGroup(
            header: 'Dedicated extractors',
            children: [
              UiListTile('YouTube & Shorts', subtitle: 'Up to 4K HD (auto-merged) + Audio M4A', icon: Icons.play_arrow_rounded),
              UiListTile('Instagram', subtitle: 'Reels, posts, IGTV, carousels, /share/ links', icon: Icons.camera_alt_rounded),
              UiListTile('Facebook & Watch', subtitle: 'Public videos, Reels, HD/SD & DASH', icon: Icons.ondemand_video_rounded),
              UiListTile('TikTok', subtitle: 'Videos, HD streams, audio & photo slides', icon: Icons.music_video_rounded),
              UiListTile('X (Twitter)', subtitle: 'Videos, GIFs, multi-photo posts & quality options', icon: Icons.alternate_email_rounded),
              UiListTile('Reddit', subtitle: 'Videos with audio merged, HLS & galleries', icon: Icons.forum_rounded),
              UiListTile('Pinterest, Vimeo, Threads, Dailymotion, Streamable', subtitle: 'Full-resolution videos & images', icon: Icons.movie_rounded),
            ],
          ),
          UiListGroup(
            header: 'Universal web & files',
            children: [
              UiListTile(
                'Any website with video or audio',
                subtitle: 'Extracts HTML5, OpenGraph, JSON-LD, HLS (.m3u8) and JS-loaded streams via built-in media sniffer',
                icon: Icons.public_rounded,
              ),
              UiListTile(
                'Direct links & cloud shares',
                subtitle: 'MP4, MKV, PDF, ZIP, APK, Google Drive & Dropbox links with multi-threaded resume',
                icon: Icons.cloud_download_rounded,
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = AppSettings.instance;

    return UiScaffold(
      appBar: const UiAppBar(title: 'Settings'),
      scrollable: true,
      body: ListenableBuilder(
        listenable: settings,
        builder: (context, _) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              UiListGroup(
                header: 'Download engine',
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(UiSpace.lg, UiSpace.md, UiSpace.lg, UiSpace.sm),
                    child: UiSlider(
                      label: 'Connections per download',
                      value: settings.connectionsPerDownload.toDouble(),
                      min: 1,
                      max: 16,
                      divisions: 15,
                      format: (v) => '${v.round()} threads',
                      onChanged: (v) => settings.setConnectionsPerDownload(v.round()),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(UiSpace.lg, UiSpace.sm, UiSpace.lg, UiSpace.md),
                    child: UiSlider(
                      label: 'Simultaneous downloads',
                      value: settings.maxConcurrentDownloads.toDouble(),
                      min: 1,
                      max: 5,
                      divisions: 4,
                      format: (v) => '${v.round()} at once',
                      onChanged: (v) => settings.setMaxConcurrentDownloads(v.round()),
                    ),
                  ),
                  UiListTile(
                    'Default video quality',
                    icon: Icons.high_quality_rounded,
                    value: settings.defaultQuality.label,
                    chevron: true,
                    onTap: () => _pickQuality(context, settings.defaultQuality),
                  ),
                  UiSwitchTile(
                    'Wi-Fi only',
                    subtitle: 'Pause new downloads on mobile data',
                    icon: Icons.wifi_rounded,
                    value: settings.wifiOnly,
                    onChanged: settings.setWifiOnly,
                  ),
                ],
              ),
              const UiGap(UiSpace.lg),
              UiListGroup(
                header: 'Links & sharing',
                children: [
                  UiSwitchTile(
                    'Auto-start shared links',
                    subtitle: 'Skip quality picker when sharing from other apps',
                    icon: Icons.bolt_rounded,
                    value: settings.autoStartOnShare,
                    onChanged: settings.setAutoStartOnShare,
                  ),
                  UiSwitchTile(
                    'Detect copied links',
                    subtitle: 'Show a quick download bar for links on your clipboard',
                    icon: Icons.content_paste_go_rounded,
                    value: settings.detectClipboard,
                    onChanged: settings.setDetectClipboard,
                  ),
                ],
              ),
              const UiGap(UiSpace.lg),
              UiListGroup(
                header: 'Storage & library',
                children: [
                  UiListTile(
                    'Save location',
                    subtitle: 'Downloads/LinkDrop (visible in Gallery & Files)',
                    icon: Icons.folder_rounded,
                    value: _freeBytes != null ? '${formatBytes(_freeBytes!)} free' : null,
                  ),
                  UiListTile(
                    'Clear completed history',
                    subtitle: 'Keeps downloaded files on your phone',
                    icon: Icons.cleaning_services_outlined,
                    onTap: () async {
                      final n = await DownloadManager.instance.clearCompletedHistory();
                      if (context.mounted) {
                        context.showToast(
                          n == 0 ? 'No completed entries to clear' : 'Cleared $n completed entries',
                          status: UiStatus.info,
                        );
                      }
                    },
                  ),
                  UiListTile(
                    'Clear failed & canceled',
                    icon: Icons.delete_sweep_outlined,
                    onTap: () async {
                      final n = await DownloadManager.instance.clearFailedAndCanceled();
                      if (context.mounted) {
                        context.showToast(
                          n == 0 ? 'No failed entries to clear' : 'Cleared $n entries',
                          status: UiStatus.info,
                        );
                      }
                    },
                  ),
                  UiListTile(
                    'Clean temporary cache',
                    subtitle: 'Removes abandoned partial download files',
                    icon: Icons.storage_rounded,
                    onTap: () async {
                      final freed = await DownloadManager.instance.cleanTempCache();
                      await _loadStorage();
                      if (context.mounted) {
                        context.showToast(
                          freed == 0 ? 'Temporary cache is already clean' : 'Freed ${formatBytes(freed)}',
                          status: UiStatus.success,
                        );
                      }
                    },
                  ),
                ],
              ),
              const UiGap(UiSpace.lg),
              UiListGroup(
                header: 'About',
                children: [
                  UiListTile(
                    'Supported platforms',
                    icon: Icons.public_rounded,
                    chevron: true,
                    onTap: () => _showSupportedPlatforms(context),
                  ),
                  UiListTile(
                    'Open-source licences',
                    icon: Icons.description_rounded,
                    chevron: true,
                    onTap: () => showLicensePage(context: context, applicationName: 'LinkDrop'),
                  ),
                ],
              ),
              const UiGap(UiSpace.lg),
              const UiAppearanceSection(),
              const UiGap(UiSpace.lg),
              const UiUpdateSection(storeId: 'linkdrop'),
              const UiGap(UiSpace.lg),
              const UiDeveloperSection(),
            ],
          );
        },
      ),
    );
  }
}
