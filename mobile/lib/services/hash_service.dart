import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

/// 在独立 Isolate 中流式计算文件 SHA-256（不阻塞 UI 线程，不整读大文件到内存）。
Future<String> computeFileSha256(String filePath) {
  return Isolate.run(() async {
    final file = File(filePath);
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  });
}
