import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:theme/theme.dart';

import 'screens/library_screen.dart';
import 'services/download_manager.dart';
import 'services/share_intent_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Future.wait([
    DownloadManager.instance.init(),
    ShareIntentService.instance.init(),
  ]);
  runApp(const LinkDropApp());
  unawaited(_requestOptionalPermissions());
}

Future<void> _requestOptionalPermissions() async {
  if (!Platform.isAndroid) return;
  try {
    // Active-download progress notification on Android 13+; safe if declined.
    if (await Permission.notification.isDenied) {
      await Permission.notification.request();
    }
  } catch (_) {}
}

class LinkDropApp extends StatelessWidget {
  const LinkDropApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const UiApp(title: 'LinkDrop', home: LibraryScreen());
  }
}
