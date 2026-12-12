import 'package:flutter/material.dart';
import 'package:theme/theme.dart';

enum FileKind { image, video, audio, pdf, archive, document, generic }

FileKind fileKindFor(String? mimeType, String fileName) {
  final mime = (mimeType ?? '').toLowerCase();
  final ext = fileName.contains('.') ? fileName.split('.').last.toLowerCase() : '';

  if (mime.startsWith('image/') || const {'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'avif'}.contains(ext)) {
    return FileKind.image;
  }
  if (mime.startsWith('video/') || const {'mp4', 'mov', 'mkv', 'webm', 'avi', 'm4v', 'ts'}.contains(ext)) {
    return FileKind.video;
  }
  if (mime.startsWith('audio/') || const {'mp3', 'wav', 'm4a', 'flac', 'ogg', 'aac', 'opus'}.contains(ext)) {
    return FileKind.audio;
  }
  if (mime.contains('pdf') || ext == 'pdf') return FileKind.pdf;
  if (mime.contains('zip') ||
      mime.contains('compressed') ||
      mime.contains('android.package-archive') ||
      const {'zip', 'rar', '7z', 'tar', 'gz', 'apk'}.contains(ext)) {
    return FileKind.archive;
  }
  if (mime.contains('word') ||
      mime.contains('document') ||
      mime.contains('text') ||
      const {'doc', 'docx', 'txt', 'rtf', 'odt', 'csv', 'json'}.contains(ext)) {
    return FileKind.document;
  }
  return FileKind.generic;
}

class FileKindStyle {
  const FileKindStyle({required this.icon, required this.color});

  final IconData icon;
  final Color color;

  static FileKindStyle of(BuildContext context, FileKind kind) {
    final c = context.colors;
    return switch (kind) {
      FileKind.image => FileKindStyle(icon: Icons.image_rounded, color: c.chartColor(1)),
      FileKind.video => FileKindStyle(icon: Icons.play_circle_filled_rounded, color: c.chartColor(4)),
      FileKind.audio => FileKindStyle(icon: Icons.graphic_eq_rounded, color: c.chartColor(5)),
      FileKind.pdf => FileKindStyle(icon: Icons.picture_as_pdf_rounded, color: c.danger),
      FileKind.archive => FileKindStyle(icon: Icons.folder_zip_rounded, color: c.warning),
      FileKind.document => FileKindStyle(icon: Icons.description_rounded, color: c.accent),
      FileKind.generic => FileKindStyle(icon: Icons.insert_drive_file_rounded, color: c.textSubtle),
    };
  }
}

IconData platformIconFor(String? platform) {
  final p = (platform ?? '').toLowerCase();
  if (p.contains('youtube')) return Icons.play_arrow_rounded;
  if (p.contains('instagram') || p.contains('threads')) return Icons.camera_alt_rounded;
  if (p.contains('facebook')) return Icons.ondemand_video_rounded;
  if (p.contains('tiktok')) return Icons.music_video_rounded;
  if (p == 'x' || p.contains('twitter')) return Icons.alternate_email_rounded;
  if (p.contains('reddit')) return Icons.forum_rounded;
  if (p.contains('pinterest')) return Icons.push_pin_rounded;
  if (p.contains('vimeo') || p.contains('dailymotion') || p.contains('streamable')) return Icons.movie_rounded;
  if (p.contains('drive') || p.contains('dropbox') || p.contains('github')) return Icons.cloud_download_rounded;
  return Icons.public_rounded;
}
