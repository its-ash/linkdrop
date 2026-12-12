import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum QualityPreference {
  best('Best available'),
  p1080('Up to 1080p'),
  p720('Up to 720p'),
  p480('Up to 480p'),
  audioOnly('Audio only');

  const QualityPreference(this.label);
  final String label;

  int? get maxHeight => switch (this) {
    QualityPreference.best => null,
    QualityPreference.p1080 => 1080,
    QualityPreference.p720 => 720,
    QualityPreference.p480 => 480,
    QualityPreference.audioOnly => 0,
  };
}

class AppSettings extends ChangeNotifier {
  AppSettings._();

  static final AppSettings instance = AppSettings._();

  static const _kConnections = 'ld_connections';
  static const _kConcurrent = 'ld_concurrent';
  static const _kQuality = 'ld_quality';
  static const _kAutoStart = 'ld_auto_start';
  static const _kClipboard = 'ld_clipboard';
  static const _kWifiOnly = 'ld_wifi_only';

  int _connectionsPerDownload = 8;
  int _maxConcurrentDownloads = 3;
  QualityPreference _defaultQuality = QualityPreference.best;
  bool _autoStartOnShare = false;
  bool _detectClipboard = true;
  bool _wifiOnly = false;
  SharedPreferences? _prefs;

  int get connectionsPerDownload => _connectionsPerDownload;
  int get maxConcurrentDownloads => _maxConcurrentDownloads;
  QualityPreference get defaultQuality => _defaultQuality;
  bool get autoStartOnShare => _autoStartOnShare;
  bool get detectClipboard => _detectClipboard;
  bool get wifiOnly => _wifiOnly;

  Future<void> init() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _prefs = prefs;
      _connectionsPerDownload = (prefs.getInt(_kConnections) ?? 8).clamp(1, 16);
      _maxConcurrentDownloads = (prefs.getInt(_kConcurrent) ?? 3).clamp(1, 5);
      final qName = prefs.getString(_kQuality);
      _defaultQuality = QualityPreference.values.firstWhere(
        (q) => q.name == qName,
        orElse: () => QualityPreference.best,
      );
      _autoStartOnShare = prefs.getBool(_kAutoStart) ?? false;
      _detectClipboard = prefs.getBool(_kClipboard) ?? true;
      _wifiOnly = prefs.getBool(_kWifiOnly) ?? false;
      notifyListeners();
    } catch (_) {}
  }

  Future<void> setConnectionsPerDownload(int value) async {
    final v = value.clamp(1, 16);
    if (_connectionsPerDownload == v) return;
    _connectionsPerDownload = v;
    notifyListeners();
    await _prefs?.setInt(_kConnections, v);
  }

  Future<void> setMaxConcurrentDownloads(int value) async {
    final v = value.clamp(1, 5);
    if (_maxConcurrentDownloads == v) return;
    _maxConcurrentDownloads = v;
    notifyListeners();
    await _prefs?.setInt(_kConcurrent, v);
  }

  Future<void> setDefaultQuality(QualityPreference value) async {
    if (_defaultQuality == value) return;
    _defaultQuality = value;
    notifyListeners();
    await _prefs?.setString(_kQuality, value.name);
  }

  Future<void> setAutoStartOnShare(bool value) async {
    if (_autoStartOnShare == value) return;
    _autoStartOnShare = value;
    notifyListeners();
    await _prefs?.setBool(_kAutoStart, value);
  }

  Future<void> setDetectClipboard(bool value) async {
    if (_detectClipboard == value) return;
    _detectClipboard = value;
    notifyListeners();
    await _prefs?.setBool(_kClipboard, value);
  }

  Future<void> setWifiOnly(bool value) async {
    if (_wifiOnly == value) return;
    _wifiOnly = value;
    notifyListeners();
    await _prefs?.setBool(_kWifiOnly, value);
  }
}
