String formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var size = bytes.toDouble();
  var unitIndex = 0;
  while (size >= 1024 && unitIndex < units.length - 1) {
    size /= 1024;
    unitIndex++;
  }
  return '${size.toStringAsFixed(size >= 10 || unitIndex == 0 ? 0 : 1)} ${units[unitIndex]}';
}

String formatSpeed(double bytesPerSec) {
  if (bytesPerSec < 512) return '';
  return '${formatBytes(bytesPerSec.round())}/s';
}

String formatEta(Duration? eta) {
  if (eta == null || eta.inSeconds <= 0) return '';
  final s = eta.inSeconds;
  if (s < 60) return '${s}s left';
  final m = s ~/ 60;
  final remS = s % 60;
  if (m < 60) return remS > 0 ? '${m}m ${remS}s left' : '${m}m left';
  final h = m ~/ 60;
  final remM = m % 60;
  return remM > 0 ? '${h}h ${remM}m left' : '${h}h left';
}

String formatMediaDuration(Duration? d) {
  if (d == null || d.inSeconds <= 0) return '';
  final total = d.inSeconds;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  final ss = s.toString().padLeft(2, '0');
  if (h > 0) return '$h:${m.toString().padLeft(2, '0')}:$ss';
  return '$m:$ss';
}
