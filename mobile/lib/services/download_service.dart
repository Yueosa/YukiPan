import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../theme.dart';
import 'api_client.dart';
import 'format.dart';

/// 统一下载与系统原生打开服务：
/// - Android：图片经 MediaStore 写入公开相册 `Pictures/YukiPan`，普通文件写入 `Download/YukiPan`；
///   视频/PDF 支持先下载到缓存再用系统 FileProvider + Intent 原生打开。
/// - Linux/桌面：写入 `~/Downloads/YukiPan`，支持 `xdg-open` 原生打开。
/// - 全程带实时进度弹窗与 CancelToken 取消，文件名经 basename 清洗防路径穿越。
class DownloadService {
  static const _channel = MethodChannel('yukipan/downloads');

  static Future<String?> downloadFile({
    required BuildContext context,
    required YukiApiClient api,
    required String url,
    required String filename,
    bool saveToGallery = false,
  }) async {
    final safeName = sanitizeDownloadFilename(filename);
    return _runDownloadWithDialog(
      context: context,
      label: safeName,
      task: (cancelToken, onProgress) async {
        final tempDir = await getTemporaryDirectory();
        final tmpPath = p.join(
          tempDir.path,
          'dl_${DateTime.now().microsecondsSinceEpoch}_$safeName',
        );
        try {
          await api.downloadUrlToFile(
            url,
            tmpPath,
            cancelToken: cancelToken,
            onProgress: onProgress,
          );
          return await _commitDownloadedFile(
            tmpPath: tmpPath,
            safeName: safeName,
            saveToGallery: saveToGallery,
          );
        } catch (_) {
          final f = File(tmpPath);
          if (await f.exists()) {
            try {
              await f.delete();
            } catch (_) {}
          }
          rethrow;
        }
      },
    );
  }

  /// 打包下载私有文件/目录 ZIP（POST /api/fs/zip 流式下载并落盘到系统下载目录）。
  static Future<String?> downloadFsZip({
    required BuildContext context,
    required YukiApiClient api,
    required List<String> paths,
    required String zipName,
  }) async {
    final raw = zipName.toLowerCase().endsWith('.zip') ? zipName : '$zipName.zip';
    final safeName = sanitizeDownloadFilename(raw);
    return _runDownloadWithDialog(
      context: context,
      label: safeName,
      task: (cancelToken, onProgress) async {
        final tempDir = await getTemporaryDirectory();
        final tmpPath = p.join(
          tempDir.path,
          'zip_${DateTime.now().microsecondsSinceEpoch}_$safeName',
        );
        try {
          await api.downloadFsZipToFile(
            paths: paths,
            savePath: tmpPath,
            name: safeName,
            cancelToken: cancelToken,
            onProgress: onProgress,
          );
          return await _commitDownloadedFile(
            tmpPath: tmpPath,
            safeName: safeName,
            saveToGallery: false,
          );
        } catch (_) {
          final f = File(tmpPath);
          if (await f.exists()) {
            try {
              await f.delete();
            } catch (_) {}
          }
          rethrow;
        }
      },
    );
  }

  /// 下载文件到应用缓存后调用系统默认应用打开（适合 PDF / MP4 / WebM / Office 文档）。
  static Future<bool> downloadAndOpenNative({
    required BuildContext context,
    required YukiApiClient api,
    required String url,
    required String filename,
  }) async {
    final safeName = sanitizeDownloadFilename(filename);
    final localPath = await _runDownloadWithDialog(
      context: context,
      label: '正在准备打开 $safeName',
      task: (cancelToken, onProgress) async {
        final tempDir = await getTemporaryDirectory();
        final previewDir = Directory(p.join(tempDir.path, 'yukipan_preview'));
        if (!await previewDir.exists()) {
          await previewDir.create(recursive: true);
        }
        final outPath = p.join(previewDir.path, safeName);
        await api.downloadUrlToFile(
          url,
          outPath,
          cancelToken: cancelToken,
          onProgress: onProgress,
        );
        return outPath;
      },
    );
    if (localPath == null) return false;
    await openLocalFile(localPath, mime: guessMimeType(safeName));
    return true;
  }

  static Future<void> openLocalFile(String path, {String? mime}) async {
    if (Platform.isAndroid) {
      await _channel.invokeMethod<bool>('openLocalFile', {
        'path': path,
        'mime': mime ?? guessMimeType(path),
      });
    } else if (Platform.isLinux) {
      await Process.start('xdg-open', [path], mode: ProcessStartMode.detached);
    } else if (Platform.isMacOS) {
      await Process.start('open', [path], mode: ProcessStartMode.detached);
    } else if (Platform.isWindows) {
      await Process.start('cmd', ['/c', 'start', '', path],
          mode: ProcessStartMode.detached);
    }
  }

  static Future<String> _commitDownloadedFile({
    required String tmpPath,
    required String safeName,
    required bool saveToGallery,
  }) async {
    if (Platform.isAndroid) {
      final method = saveToGallery ? 'saveToGallery' : 'saveToDownloads';
      final saved = await _channel.invokeMethod<String>(method, {
        'srcPath': tmpPath,
        'filename': safeName,
        'mime': guessMimeType(safeName),
      });
      final f = File(tmpPath);
      if (await f.exists()) {
        try {
          await f.delete();
        } catch (_) {}
      }
      return saved ?? (saveToGallery ? 'Pictures/YukiPan/$safeName' : 'Download/YukiPan/$safeName');
    }

    Directory? base;
    try {
      base = await getDownloadsDirectory();
    } catch (_) {}
    base ??= await getApplicationDocumentsDirectory();
    final targetDir = Directory(p.join(base.path, 'YukiPan'));
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }
    var dest = File(p.join(targetDir.path, safeName));
    var n = 1;
    while (await dest.exists()) {
      final dot = safeName.lastIndexOf('.');
      final candidate = dot > 0
          ? '${safeName.substring(0, dot)} ($n)${safeName.substring(dot)}'
          : '$safeName ($n)';
      dest = File(p.join(targetDir.path, candidate));
      n++;
    }
    await File(tmpPath).copy(dest.path);
    try {
      await File(tmpPath).delete();
    } catch (_) {}
    return dest.path;
  }

  static Future<String?> _runDownloadWithDialog({
    required BuildContext context,
    required String label,
    required Future<String> Function(
      CancelToken cancelToken,
      void Function(int received, int total) onProgress,
    ) task,
  }) async {
    final cancelToken = CancelToken();
    final progress = ValueNotifier<(int received, int total)>((0, 0));
    var dialogOpen = true;

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: const Text('下载中', style: TextStyle(fontSize: 16)),
          content: ValueListenableBuilder<(int, int)>(
            valueListenable: progress,
            builder: (bCtx, pair, child) {
              final rec = pair.$1;
              final tot = pair.$2;
              final ratio = tot > 0 ? (rec / tot).clamp(0.0, 1.0) : null;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13.5),
                  ),
                  const SizedBox(height: 12),
                  LinearProgressIndicator(
                    value: ratio,
                    minHeight: 5,
                    backgroundColor: YukiColors.soft,
                    valueColor: const AlwaysStoppedAnimation(YukiColors.red),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    tot > 0
                        ? '${fmtBytes(rec)} / ${fmtBytes(tot)} (${(ratio! * 100).round()}%)'
                        : rec > 0
                            ? '已下载 ${fmtBytes(rec)}…'
                            : '正在连接…',
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      color: YukiColors.muted,
                    ),
                  ),
                ],
              );
            },
          ),
          actions: [
            TextButton(
              onPressed: () {
                if (!cancelToken.isCancelled) {
                  cancelToken.cancel('用户取消');
                }
              },
              child: const Text('取消'),
            ),
          ],
        ),
      ),
    );

    try {
      final saved = await task(cancelToken, (rec, tot) {
        progress.value = (rec, tot);
      });
      return saved;
    } on ApiException catch (e) {
      if (e.message == '已取消') return null;
      rethrow;
    } finally {
      if (dialogOpen) {
        dialogOpen = false;
        if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
      }
      progress.dispose();
    }
  }
}
