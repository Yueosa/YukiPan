import 'dart:io';

import 'package:flutter/services.dart';

import '../models/models.dart';

/// 接收来自 Android 系统「分享到 YukiPan」的图片与文件（Linux 桌面端安全空实现）。
class ShareReceiver {
  static const _channel = MethodChannel('yukipan/share');

  static void listen(void Function(List<LocalUploadItem> items) onReceived) {
    if (!Platform.isAndroid) return;

    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onSharedFiles') {
        final items = await _parseList(call.arguments);
        if (items.isNotEmpty) onReceived(items);
      }
    });

    Future.microtask(() async {
      try {
        final raw = await _channel.invokeMethod<dynamic>('getInitialSharedFiles');
        final items = await _parseList(raw);
        if (items.isNotEmpty) onReceived(items);
      } catch (_) {
        // 非 Android 或无初始分享
      }
    });
  }

  static Future<List<LocalUploadItem>> _parseList(dynamic raw) async {
    if (raw is! List) return const [];
    final out = <LocalUploadItem>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final path = entry['path']?.toString() ?? '';
      final name = entry['name']?.toString() ?? '';
      if (path.isEmpty || name.isEmpty) continue;
      final file = File(path);
      if (!await file.exists()) continue;
      final stat = await file.stat();
      out.add(LocalUploadItem(
        localPath: path,
        name: name,
        size: stat.size,
      ));
    }
    return out;
  }
}
