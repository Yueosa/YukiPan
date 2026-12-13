import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../models/models.dart';
import '../theme.dart';
import '../widgets/conflict_dialog.dart';
import 'api_client.dart';
import 'app_state.dart';
import 'format.dart';
import 'hash_service.dart';

const int kMaxGalleryImageBytes = 20 * 1024 * 1024;
const _ignoredFileNames = {'.DS_Store', 'Thumbs.db', 'desktop.ini'};

/// 递归扫描本地目录，生成保留相对子路径的 LocalUploadItem 列表。
Future<List<LocalUploadItem>> scanLocalDirectory(String dirPath) async {
  final rootDir = Directory(dirPath);
  if (!await rootDir.exists()) return const [];
  final rootName = p.basename(dirPath);
  final out = <LocalUploadItem>[];

  await for (final entity in rootDir.list(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    final name = p.basename(entity.path);
    if (_ignoredFileNames.contains(name)) continue;
    final relFromRoot = p.relative(entity.path, from: dirPath).replaceAll('\\', '/');
    final relParent = p.dirname(relFromRoot);
    final relDir = (relParent == '.' || relParent.isEmpty)
        ? rootName
        : '$rootName/$relParent';
    final stat = await entity.stat();
    out.add(LocalUploadItem(
      localPath: entity.path,
      name: name,
      relDir: relDir,
      rootFolder: rootName,
      size: stat.size,
    ));
  }
  return out;
}

class UploadSummary {
  final int uploaded;
  final int instant;
  final int skipped;
  final int failed;
  final int enqueued;

  const UploadSummary({
    this.uploaded = 0,
    this.instant = 0,
    this.skipped = 0,
    this.failed = 0,
    this.enqueued = 0,
  });

  String describe() {
    if (enqueued > 0) {
      final skipNote = skipped > 0 ? '，跳过 $skipped 个' : '';
      return '已加入后台上传队列 $enqueued 个$skipNote（3 路并发）';
    }
    final parts = <String>['成功 $uploaded 个'];
    if (instant > 0) parts.add('其中秒传 $instant 个');
    if (skipped > 0) parts.add('跳过 $skipped 个');
    if (failed > 0) parts.add('失败 $failed 个');
    return parts.join('，');
  }
}

/// 统一预检与上传执行器（私有存储 + 公开图床共用同一套同名目录/同名文件/SHA-256已存在检测逻辑）。
class UploadPlanner {
  static Future<UploadSummary?> uploadToPrivate({
    required BuildContext context,
    required AppState appState,
    required String baseDir,
    required List<LocalUploadItem> rawItems,
    VoidCallback? onItemUploaded,
  }) async {
    if (rawItems.isEmpty) return null;
    final progressNotifier = ValueNotifier<String>('正在检查目录与文件 (${rawItems.length} 个)…');
    var cancelled = false;
    var dialogOpen = true;
    _showPrecheckDialog(context, progressNotifier, () {
      cancelled = true;
    });

    final api = appState.api;
    final dirCache = <String, Set<String>>{};
    final existingByDir = <String, Set<String>>{};
    final dirConflicts = <DirConflictItem>[];
    final nameConflicts = <NameConflictItem>[];
    final nameConflictKeys = <String>{};
    final contentDuplicates = <ContentDuplicateItem>[];
    final contentDupKeys = <String>{};

    try {
      Future<Set<String>> getDirNames(String path) async {
        if (dirCache.containsKey(path)) return dirCache[path]!;
        try {
          final entries = await api.listFs(path);
          final set = entries.map((e) => e.name).toSet();
          dirCache[path] = set;
          return set;
        } on ApiException catch (e) {
          if (e.status == 401) rethrow;
          final set = <String>{};
          dirCache[path] = set;
          return set;
        } catch (_) {
          final set = <String>{};
          dirCache[path] = set;
          return set;
        }
      }

      final baseExisting = await getDirNames(baseDir);
      if (cancelled) return null;
      final rootFolders = rawItems
          .map((e) => e.rootFolder)
          .where((e) => e.isNotEmpty)
          .toSet();

      // 1. 同名顶层目录检测（强制手动改名，且不可与同批其余目录重名）
      final conflictedRoots = <String>{};
      final reservedNames = <String>{...baseExisting, ...rootFolders};
      for (final rootName in rootFolders) {
        if (baseExisting.contains(rootName)) {
          conflictedRoots.add(rootName);
          dirConflicts.add(DirConflictItem(
            original: rootName,
            existingNames: Set<String>.from(reservedNames),
          ));
        }
      }

      // 2. 同名文件检测
      final previewByDir = <String, Set<String>>{};

      for (var i = 0; i < rawItems.length; i++) {
        if (cancelled) return null;
        final item = rawItems[i];
        final key = '$i:${item.relPath}';
        if (item.rootFolder.isNotEmpty && conflictedRoots.contains(item.rootFolder)) {
          continue;
        }
        final targetDir = item.relDir.isEmpty ? baseDir : joinPath(baseDir, item.relDir);
        if (!existingByDir.containsKey(targetDir)) {
          final names = await getDirNames(targetDir);
          existingByDir[targetDir] = Set<String>.from(names);
          previewByDir[targetDir] = Set<String>.from(names);
        }
        final previewSet = previewByDir[targetDir]!;
        if (previewSet.contains(item.name)) {
          final renamed = makeUniqueName(item.name, previewSet);
          nameConflictKeys.add(key);
          nameConflicts.add(NameConflictItem(
            key: key,
            relPath: item.relPath,
            name: item.name,
            renamedPreview: renamed,
          ));
        } else {
          previewSet.add(item.name);
        }
      }

      // 3. 流式计算 SHA-256 并向后端查重（供提醒 + 秒传复用）
      final hashes = <String>[];
      for (var i = 0; i < rawItems.length; i++) {
        if (cancelled) return null;
        final item = rawItems[i];
        progressNotifier.value = '正在计算校验和并查重 (${i + 1} / ${rawItems.length})…';
        if (item.size > 0 && item.sha256.isEmpty) {
          item.sha256 = await computeFileSha256(item.localPath);
        }
        if (item.sha256.isNotEmpty) hashes.add(item.sha256);
      }
      if (cancelled) return null;

      final matches = hashes.isNotEmpty ? await api.checkBlobs(hashes) : const <String, ExistingBlobInfo>{};
      if (cancelled) return null;
      for (var i = 0; i < rawItems.length; i++) {
        final item = rawItems[i];
        final key = '$i:${item.relPath}';
        final info = item.sha256.isNotEmpty ? matches[item.sha256] : null;
        if (info != null && info.isNotEmpty) {
          contentDupKeys.add(key);
          contentDuplicates.add(ContentDuplicateItem(
            key: key,
            relPath: item.relPath,
            name: item.name,
            locations: formatExistingLocations(info),
          ));
        }
      }
    } finally {
      if (dialogOpen) {
        dialogOpen = false;
        if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
      }
      progressNotifier.dispose();
    }

    ConflictDecision decision = const ConflictDecision(
      dirRenames: {},
      namePolicy: NameConflictPolicy.rename,
      contentPolicy: ContentDuplicatePolicy.upload,
    );

    if (dirConflicts.isNotEmpty ||
        nameConflicts.isNotEmpty ||
        contentDuplicates.isNotEmpty) {
      if (!context.mounted) return null;
      final chosen = await showUploadConflictDialog(
        context,
        kindLabel: '目录',
        totalFiles: rawItems.length,
        dirConflicts: dirConflicts,
        nameConflicts: nameConflicts,
        contentDuplicates: contentDuplicates,
      );
      if (chosen == null) return null;
      decision = chosen;
    }

    // 构建执行计划
    final workingByDir = existingByDir.map((k, v) => MapEntry(k, Set<String>.from(v)));
    final dirsToCreate = <String>{};
    final planned = <({LocalUploadItem item, String targetDir, String finalName})>[];
    var skipped = 0;

    for (var i = 0; i < rawItems.length; i++) {
      final key = '$i:${rawItems[i].relPath}';
      final item = rawItems[i].withRemappedRoot(decision.dirRenames);
      if (contentDupKeys.contains(key) &&
          decision.contentPolicy == ContentDuplicatePolicy.skip) {
        skipped++;
        continue;
      }
      if (nameConflictKeys.contains(key) &&
          decision.namePolicy == NameConflictPolicy.skip) {
        skipped++;
        continue;
      }
      final targetDir = item.relDir.isEmpty ? baseDir : joinPath(baseDir, item.relDir);
      if (item.relDir.isNotEmpty) dirsToCreate.add(targetDir);
      final names = workingByDir.putIfAbsent(targetDir, () => <String>{});
      final finalName = makeUniqueName(item.name, names);
      planned.add((item: item, targetDir: targetDir, finalName: finalName));
    }

    if (planned.isEmpty) {
      return UploadSummary(uploaded: 0, instant: 0, skipped: skipped, failed: 0);
    }

    final sortedDirs = dirsToCreate.toList()
      ..sort((a, b) => a.split('/').length.compareTo(b.split('/').length));
    for (final d in sortedDirs) {
      await api.mkdir(d, existOk: true);
    }
    if (sortedDirs.isNotEmpty) onItemUploaded?.call();

    final queueItems = planned.map((pItem) {
      final display = pItem.item.relDir.isEmpty
          ? pItem.finalName
          : '${pItem.item.relDir}/${pItem.finalName}';
      return (
        displayName: display,
        size: pItem.item.size,
        run: (UploadTask task) async {
          if (appState.instantTry &&
              pItem.item.size > 0 &&
              pItem.item.sha256.isNotEmpty) {
            try {
              await api.instantFs(
                dirPath: pItem.targetDir,
                name: pItem.finalName,
                sha256: pItem.item.sha256,
                size: pItem.item.size,
              );
              task.phase = UploadTaskPhase.done;
              task.progress = 1.0;
              task.note = '秒传';
              appState.notifyUploadUpdate();
              onItemUploaded?.call();
              return;
            } on ApiException catch (e) {
              if (e.status != 404) rethrow;
            }
          }
          if (task.cancelled) return;
          await api.uploadFs(
            dirPath: pItem.targetDir,
            localPath: pItem.item.localPath,
            filename: pItem.finalName,
            sha256: pItem.item.sha256.isNotEmpty ? pItem.item.sha256 : null,
            cancelToken: task.cancelToken,
            onProgress: (sent, total) {
              if (total > 0) {
                task.progress = sent / total;
                appState.notifyUploadUpdate();
              }
            },
          );
          if (pItem.finalName != pItem.item.name) {
            task.note = '改名为 ${pItem.finalName}';
          }
          onItemUploaded?.call();
        },
      );
    }).toList();

    appState.enqueueUploadTasks(
      spaceLabel: '私有',
      items: queueItems,
      onBatchDone: () {
        appState.bumpFilesRevision();
        unawaited(appState.refreshQuota());
      },
    );

    return UploadSummary(
      skipped: skipped,
      enqueued: queueItems.length,
    );
  }

  /// 上传图片（单选/多选/本地相册文件夹）到公开图床（非阻塞入队 3 路并发）：
  /// - [createAlbumFromFolder]: true 时按文件夹名建新相册（若同名强制手动改名）
  /// - [newAlbumName]: 手动指定新建相册名（若同名强制手动改名）
  /// - [existingAlbumId]: 传到已有相册（null 表示默认相册）
  static Future<UploadSummary?> uploadToGallery({
    required BuildContext context,
    required AppState appState,
    required List<LocalUploadItem> rawItems,
    bool createAlbumFromFolder = false,
    String? existingAlbumId,
    String? newAlbumName,
    List<String> tags = const [],
    String? title,
    String? description,
    VoidCallback? onItemUploaded,
  }) async {
    final validItems = <LocalUploadItem>[];
    var skippedNonImages = 0;
    var skippedTooLarge = 0;

    for (final it in rawItems) {
      if (!isImageName(it.name)) {
        skippedNonImages++;
        continue;
      }
      if (it.size > kMaxGalleryImageBytes) {
        skippedTooLarge++;
        continue;
      }
      validItems.add(it);
    }

    if ((skippedNonImages > 0 || skippedTooLarge > 0) && context.mounted) {
      final notes = <String>[];
      if (skippedNonImages > 0) notes.add('过滤 $skippedNonImages 个非图片');
      if (skippedTooLarge > 0) notes.add('跳过 $skippedTooLarge 张超 20MB 图片');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(notes.join('，'))),
      );
    }
    if (validItems.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('没有可上传的图片（仅支持 jpg/jpeg/png/gif/webp/avif 且 ≤ 20MB）')),
        );
      }
      return null;
    }

    final progressNotifier = ValueNotifier<String>('正在预检相册与图片 (${validItems.length} 张)…');
    var cancelled = false;
    var dialogOpen = true;
    _showPrecheckDialog(context, progressNotifier, () {
      cancelled = true;
    });

    final api = appState.api;
    final dirConflicts = <DirConflictItem>[];
    final existingByGroup = <String, Set<String>>{};
    final nameConflicts = <NameConflictItem>[];
    final nameConflictKeys = <String>{};
    final contentDuplicates = <ContentDuplicateItem>[];
    final contentDupKeys = <String>{};
    var resolvedExistingAlbumId = '';

    try {
      final albums = await api.listAlbums();
      if (cancelled) return null;
      final albumNames = albums.map((a) => a.name).toSet();
      AlbumView? defaultAlbum;
      for (final a in albums) {
        if (a.isDefault) {
          defaultAlbum = a;
          break;
        }
      }

      // 1. 同名相册检测（强制手动改名）
      if (createAlbumFromFolder) {
        final folders = validItems
            .map((e) => e.rootFolder)
            .where((e) => e.isNotEmpty)
            .toSet();
        final reserved = <String>{...albumNames, ...folders};
        for (final f in folders) {
          if (albumNames.contains(f)) {
            dirConflicts.add(DirConflictItem(
              original: f,
              existingNames: Set<String>.from(reserved),
            ));
          }
        }
      } else if (newAlbumName != null && newAlbumName.trim().isNotEmpty) {
        final trimmed = newAlbumName.trim();
        if (albumNames.contains(trimmed)) {
          dirConflicts.add(DirConflictItem(
            original: trimmed,
            existingNames: Set<String>.from(albumNames),
          ));
        }
      }

      // 2. 同名图片检测
      resolvedExistingAlbumId = (!createAlbumFromFolder &&
              (newAlbumName == null || newAlbumName.trim().isEmpty))
          ? ((existingAlbumId != null && existingAlbumId.isNotEmpty)
              ? existingAlbumId
              : (defaultAlbum?.id ?? ''))
          : '';

      final previewByGroup = <String, Set<String>>{};

      for (var i = 0; i < validItems.length; i++) {
        if (cancelled) return null;
        final item = validItems[i];
        final key = '$i:${item.relPath}';
        final groupKey = (createAlbumFromFolder && item.rootFolder.isNotEmpty)
            ? 'folder:${item.rootFolder}'
            : (newAlbumName != null && newAlbumName.trim().isNotEmpty)
                ? 'new:${newAlbumName.trim()}'
                : 'album:$resolvedExistingAlbumId';

        if (!existingByGroup.containsKey(groupKey)) {
          final names = (resolvedExistingAlbumId.isNotEmpty &&
                  groupKey.startsWith('album:'))
              ? await api.listAlbumFilenames(resolvedExistingAlbumId)
              : <String>{};
          existingByGroup[groupKey] = Set<String>.from(names);
          previewByGroup[groupKey] = Set<String>.from(names);
        }
        final previewSet = previewByGroup[groupKey]!;
        if (previewSet.contains(item.name)) {
          final renamed = makeUniqueName(item.name, previewSet);
          nameConflictKeys.add(key);
          nameConflicts.add(NameConflictItem(
            key: key,
            relPath: item.relPath,
            name: item.name,
            renamedPreview: renamed,
          ));
        } else {
          previewSet.add(item.name);
        }
      }

      // 3. 批量计算 SHA-256 并向后端查重
      final hashes = <String>[];
      for (var i = 0; i < validItems.length; i++) {
        if (cancelled) return null;
        final item = validItems[i];
        progressNotifier.value = '正在计算图片校验和并查重 (${i + 1} / ${validItems.length})…';
        if (item.size > 0 && item.sha256.isEmpty) {
          item.sha256 = await computeFileSha256(item.localPath);
        }
        if (item.sha256.isNotEmpty) hashes.add(item.sha256);
      }
      if (cancelled) return null;

      final matches = hashes.isNotEmpty
          ? await api.checkBlobs(hashes)
          : const <String, ExistingBlobInfo>{};
      if (cancelled) return null;
      for (var i = 0; i < validItems.length; i++) {
        final item = validItems[i];
        final key = '$i:${item.relPath}';
        final info = item.sha256.isNotEmpty ? matches[item.sha256] : null;
        if (info != null && info.isNotEmpty) {
          contentDupKeys.add(key);
          contentDuplicates.add(ContentDuplicateItem(
            key: key,
            relPath: item.relPath,
            name: item.name,
            locations: formatExistingLocations(info),
          ));
        }
      }
    } finally {
      if (dialogOpen) {
        dialogOpen = false;
        if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
      }
      progressNotifier.dispose();
    }

    ConflictDecision decision = const ConflictDecision(
      dirRenames: {},
      namePolicy: NameConflictPolicy.rename,
      contentPolicy: ContentDuplicatePolicy.upload,
    );

    if (dirConflicts.isNotEmpty ||
        nameConflicts.isNotEmpty ||
        contentDuplicates.isNotEmpty) {
      if (!context.mounted) return null;
      final chosen = await showUploadConflictDialog(
        context,
        kindLabel: '相册',
        totalFiles: validItems.length,
        dirConflicts: dirConflicts,
        nameConflicts: nameConflicts,
        contentDuplicates: contentDuplicates,
      );
      if (chosen == null) return null;
      decision = chosen;
    }

    final workingNames = existingByGroup.map((k, v) => MapEntry(k, Set<String>.from(v)));
    final planned = <({LocalUploadItem item, String createAlbumName, String finalName})>[];
    var skipped = 0;

    for (var i = 0; i < validItems.length; i++) {
      final item = validItems[i];
      final key = '$i:${item.relPath}';
      if (contentDupKeys.contains(key) &&
          decision.contentPolicy == ContentDuplicatePolicy.skip) {
        skipped++;
        continue;
      }
      if (nameConflictKeys.contains(key) &&
          decision.namePolicy == NameConflictPolicy.skip) {
        skipped++;
        continue;
      }
      String groupKey;
      var createAlbumName = '';
      if (createAlbumFromFolder && item.rootFolder.isNotEmpty) {
        groupKey = 'folder:${item.rootFolder}';
        createAlbumName = decision.dirRenames[item.rootFolder] ?? item.rootFolder;
      } else if (newAlbumName != null && newAlbumName.trim().isNotEmpty) {
        final trimmed = newAlbumName.trim();
        groupKey = 'new:$trimmed';
        createAlbumName = decision.dirRenames[trimmed] ?? trimmed;
      } else {
        groupKey = 'album:$resolvedExistingAlbumId';
      }
      final set = workingNames.putIfAbsent(groupKey, () => <String>{});
      final finalName = makeUniqueName(item.name, set);
      planned.add((
        item: item,
        createAlbumName: createAlbumName,
        finalName: finalName,
      ));
    }

    if (planned.isEmpty) {
      return UploadSummary(skipped: skipped);
    }

    // 先建好需要的新相册，再把所有图片推入 3 路并发后台队列
    final createdAlbumIds = <String, String>{};
    for (final pItem in planned) {
      if (pItem.createAlbumName.isNotEmpty &&
          !createdAlbumIds.containsKey(pItem.createAlbumName)) {
        final created = await api.createAlbum(pItem.createAlbumName);
        createdAlbumIds[pItem.createAlbumName] = created.id;
      }
    }
    if (createdAlbumIds.isNotEmpty) appState.bumpPhotosRevision();

    final singleTitle = planned.length == 1 ? title : null;
    final singleDesc = planned.length == 1 ? description : null;

    final queueItems = planned.map((pItem) {
      final targetAlbumId = pItem.createAlbumName.isNotEmpty
          ? createdAlbumIds[pItem.createAlbumName]
          : (!createAlbumFromFolder &&
                  (newAlbumName == null || newAlbumName.trim().isEmpty))
              ? existingAlbumId
              : null;
      return (
        displayName: pItem.finalName,
        size: pItem.item.size,
        run: (UploadTask task) async {
          if (appState.instantTry && pItem.item.sha256.isNotEmpty) {
            try {
              await api.instantImage(
                name: pItem.finalName,
                sha256: pItem.item.sha256,
                size: pItem.item.size,
                albumId: targetAlbumId,
                tags: tags.isEmpty ? null : tags,
                title: singleTitle,
                description: singleDesc,
              );
              task.phase = UploadTaskPhase.done;
              task.progress = 1.0;
              task.note = '秒传';
              appState.notifyUploadUpdate();
              onItemUploaded?.call();
              return;
            } on ApiException catch (e) {
              if (e.status != 404) rethrow;
            }
          }
          if (task.cancelled) return;
          await api.uploadImage(
            localPath: pItem.item.localPath,
            filename: pItem.finalName,
            albumId: targetAlbumId,
            tags: tags.isEmpty ? null : tags,
            title: singleTitle,
            description: singleDesc,
            cancelToken: task.cancelToken,
            onProgress: (sent, total) {
              if (total > 0) {
                task.progress = sent / total;
                appState.notifyUploadUpdate();
              }
            },
          );
          if (pItem.finalName != pItem.item.name) {
            task.note = '改名为 ${pItem.finalName}';
          }
          onItemUploaded?.call();
        },
      );
    }).toList();

    appState.enqueueUploadTasks(
      spaceLabel: '图床',
      items: queueItems,
      onBatchDone: () {
        appState.bumpPhotosRevision();
        unawaited(appState.refreshQuota());
      },
    );

    return UploadSummary(
      skipped: skipped,
      enqueued: queueItems.length,
    );
  }

  static void _showPrecheckDialog(
    BuildContext context,
    ValueNotifier<String> message,
    VoidCallback onCancel,
  ) {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          content: ValueListenableBuilder<String>(
            valueListenable: message,
            builder: (ctx, text, child) => Row(
              children: [
                const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.4,
                    color: YukiColors.red,
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Text(text, style: const TextStyle(fontSize: 13.5)),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: onCancel,
              child: const Text('取消'),
            ),
          ],
        ),
      ),
    );
  }
}
