import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/models.dart';
import '../services/app_state.dart';
import '../services/download_service.dart';
import '../services/format.dart';
import '../services/upload_planner.dart';
import '../theme.dart';
import '../widgets/cloud_dir_picker_dialog.dart';
import '../widgets/countdown_text.dart';
import '../widgets/share_to_album_dialog.dart';
import '../widgets/upload_queue_sheet.dart';
import 'login_screen.dart';
import 'phone_album_picker_screen.dart';

const int _kMaxTextPreviewBytes = 2 * 1024 * 1024;

const _kGuestTtlOptions = <(String, String)>[
  ('30m', '30 分钟'),
  ('1h', '1 小时'),
  ('6h', '6 小时'),
  ('24h', '24 小时'),
  ('3d', '3 天'),
  ('7d', '7 天'),
];

const _kFsSortOptions = <(String, String)>[
  ('name', '按名称'),
  ('modified', '按修改时间'),
  ('size', '按文件大小'),
  ('type', '按文件类型'),
];

class FilesScreen extends StatefulWidget {
  final AppState appState;
  final void Function(bool selecting)? onSelectionModeChanged;

  const FilesScreen({
    super.key,
    required this.appState,
    this.onSelectionModeChanged,
  });

  @override
  State<FilesScreen> createState() => _FilesScreenState();
}

class _FilesScreenState extends State<FilesScreen> {
  String _currentPath = '';
  List<FsEntry> _entries = [];
  bool _loading = false;
  String? _error;
  int _refreshSeq = 0;

  final Set<String> _selected = {};
  bool _lastSelectionMode = false;

  // 搜索与排序状态
  final _searchCtrl = TextEditingController();
  Timer? _searchTimer;
  String _searchQuery = '';
  bool _searching = false;
  int _searchSeq = 0;
  List<FsSearchHit> _searchHits = [];
  String _sortBy = 'name';
  bool _sortAsc = true;

  String? _lastUserId;
  String _lastBaseUrl = '';
  int _lastFilesRev = 0;

  bool get _selectionMode => _selected.isNotEmpty;

  List<FsEntry> get _sortedEntries {
    final list = List<FsEntry>.from(_entries);
    list.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      int cmp;
      switch (_sortBy) {
        case 'modified':
          final ma = a.modified?.millisecondsSinceEpoch ?? 0;
          final mb = b.modified?.millisecondsSinceEpoch ?? 0;
          cmp = ma.compareTo(mb);
        case 'size':
          cmp = a.size.compareTo(b.size);
        case 'type':
          final ea = a.isDir ? '' : extOf(a.name);
          final eb = b.isDir ? '' : extOf(b.name);
          cmp = ea.compareTo(eb);
          if (cmp == 0) cmp = a.name.toLowerCase().compareTo(b.name.toLowerCase());
        default:
          cmp = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      }
      return _sortAsc ? cmp : -cmp;
    });
    return list;
  }

  @override
  void initState() {
    super.initState();
    _lastUserId = widget.appState.user?.id;
    _lastBaseUrl = widget.appState.api.baseUrl;
    _lastFilesRev = widget.appState.filesRevision;
    widget.appState.addListener(_onAuthChanged);
    if (widget.appState.isLoggedIn) {
      final cached = widget.appState.cache
          .getFsEntries(widget.appState.api.baseUrl, _currentPath);
      if (cached != null) {
        _entries = cached;
      }
      _refresh(silent: cached != null);
    }
  }

  @override
  void dispose() {
    _searchTimer?.cancel();
    _searchCtrl.dispose();
    widget.appState.removeListener(_onAuthChanged);
    super.dispose();
  }

  void _clearSearch() {
    _searchTimer?.cancel();
    _searchCtrl.clear();
    if (_searchQuery.isNotEmpty || _searchHits.isNotEmpty || _searching) {
      setState(() {
        _searchQuery = '';
        _searchHits = [];
        _searching = false;
      });
    }
  }

  void _onSearchChanged(String raw) {
    _searchTimer?.cancel();
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _searchQuery = '';
        _searchHits = [];
        _searching = false;
      });
      return;
    }
    _searchTimer = Timer(const Duration(milliseconds: 250), () async {
      if (!mounted) return;
      final seq = ++_searchSeq;
      setState(() {
        _searchQuery = trimmed;
        _searching = true;
      });
      try {
        final hits = await widget.appState.api.searchFs(
          trimmed,
          path: _currentPath.isEmpty ? null : _currentPath,
        );
        if (!mounted || seq != _searchSeq) return;
        setState(() {
          _searchHits = hits;
          _searching = false;
        });
      } catch (e) {
        if (!mounted || seq != _searchSeq) return;
        setState(() => _searching = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('搜索失败：$e')),
        );
      }
    });
  }

  Future<void> _openSortSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: YukiColors.paperRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setSheet) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 14, 8),
                child: Row(
                  children: [
                    const Icon(Icons.sort_rounded, size: 19, color: YukiColors.red),
                    const SizedBox(width: 8),
                    const Text('排序方式',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
                    const Spacer(),
                    ChoiceChip(
                      label: Text(_sortAsc ? '升序 ↑' : '降序 ↓'),
                      selected: true,
                      onSelected: (v) {
                        setState(() => _sortAsc = !_sortAsc);
                        setSheet(() {});
                      },
                    ),
                  ],
                ),
              ),
              const Divider(),
              for (final (key, label) in _kFsSortOptions)
                ListTile(
                  title: Text(label),
                  trailing: _sortBy == key
                      ? const Icon(Icons.check_rounded, color: YukiColors.red)
                      : null,
                  onTap: () {
                    setState(() {
                      if (_sortBy == key) {
                        _sortAsc = !_sortAsc;
                      } else {
                        _sortBy = key;
                        _sortAsc = key == 'name' || key == 'type';
                      }
                    });
                    Navigator.of(ctx).pop();
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _syncSelectionCallback() {
    final now = _selectionMode;
    if (now != _lastSelectionMode) {
      _lastSelectionMode = now;
      widget.onSelectionModeChanged?.call(now);
    }
  }

  void _clearSelection() {
    if (_selected.isEmpty) return;
    setState(() => _selected.clear());
    _syncSelectionCallback();
  }

  void _onAuthChanged() {
    final uid = widget.appState.user?.id;
    final baseUrl = widget.appState.api.baseUrl;
    final rev = widget.appState.filesRevision;
    final userChanged = uid != _lastUserId;
    final baseChanged = baseUrl != _lastBaseUrl;
    final revChanged = rev != _lastFilesRev;
    _lastUserId = uid;
    _lastBaseUrl = baseUrl;
    _lastFilesRev = rev;

    if (!widget.appState.isLoggedIn) {
      if (_entries.isNotEmpty || _currentPath.isNotEmpty || _selected.isNotEmpty) {
        setState(() {
          _entries = [];
          _currentPath = '';
          _selected.clear();
          _error = null;
        });
        _syncSelectionCallback();
      }
      return;
    }

    if (userChanged || baseChanged) {
      final cached = widget.appState.cache
          .getFsEntries(widget.appState.api.baseUrl, '');
      setState(() {
        _currentPath = '';
        _entries = cached ?? [];
        _selected.clear();
      });
      _syncSelectionCallback();
      _refresh(silent: cached != null);
    } else if (revChanged && !_loading) {
      _refresh(silent: true);
    }
  }

  Future<void> _refresh({bool silent = false}) async {
    if (!widget.appState.isLoggedIn) return;
    final seq = ++_refreshSeq;
    final pathSnapshot = _currentPath;
    final baseSnapshot = widget.appState.api.baseUrl;
    setState(() {
      _loading = true;
      if (!silent) _error = null;
    });
    try {
      final list = await widget.appState.api.listFs(pathSnapshot);
      if (!mounted || seq != _refreshSeq) return;
      await widget.appState.cache.setFsEntries(baseSnapshot, pathSnapshot, list);
      if (!mounted || seq != _refreshSeq) return;
      final names = list.map((e) => e.name).toSet();
      setState(() {
        _entries = list;
        _error = null;
        _selected.removeWhere((s) => !names.contains(s));
      });
      _syncSelectionCallback();
    } catch (e) {
      if (!mounted || seq != _refreshSeq) return;
      if (!silent || _entries.isEmpty) {
        setState(() => _error = e.toString());
      }
    } finally {
      if (mounted && seq == _refreshSeq) setState(() => _loading = false);
    }
  }

  void _go(String path) {
    _clearSearch();
    final cached =
        widget.appState.cache.getFsEntries(widget.appState.api.baseUrl, path);
    setState(() {
      _currentPath = path;
      _entries = cached ?? [];
      _error = null;
      _selected.clear();
    });
    _syncSelectionCallback();
    _refresh(silent: cached != null);
  }

  void _toggleSelect(String name) {
    setState(() {
      if (_selected.contains(name)) {
        _selected.remove(name);
      } else {
        _selected.add(name);
      }
    });
    _syncSelectionCallback();
  }

  /// 右下角统一操作弹窗（按平台自动精简，避免桌面端出现重复入口）：
  /// - 顶部始终支持可视化选择/新建目标云端目录
  /// - 桌面端：新建文件夹 / 上传文件 / 上传文件夹
  /// - 移动端：新建文件夹 / 手机相册选图（支持整本相册） / 上传任意文件 / 上传文件夹
  Future<void> _openActionMenu() async {
    var targetDir = _currentPath;
    final isMobile = Platform.isAndroid || Platform.isIOS;
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: YukiColors.paperRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.only(top: 10, bottom: 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 可视化目标云端目录选择卡片
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () async {
                      final pickedDir = await showCloudDirPicker(
                        innerCtx,
                        appState: widget.appState,
                        initialDir: targetDir,
                        title: '选择上传目标云端目录',
                        confirmLabel: '上传到此目录',
                      );
                      if (pickedDir != null) {
                        setSheet(() => targetDir = pickedDir);
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      decoration: BoxDecoration(
                        color: YukiColors.paper,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: YukiColors.soft),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.folder_rounded,
                              size: 19, color: YukiColors.red),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  '上传目标目录',
                                  style: TextStyle(
                                      fontSize: 11, color: YukiColors.muted),
                                ),
                                Text(
                                  targetDir.isEmpty ? '/ (根目录)' : '/$targetDir',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Text(
                            '更改目录',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: YukiColors.blue,
                            ),
                          ),
                          const Icon(Icons.chevron_right_rounded,
                              size: 18, color: YukiColors.blue),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                ListTile(
                  leading: const Icon(Icons.create_new_folder_outlined,
                      color: YukiColors.red),
                  title: const Text('新建文件夹'),
                  subtitle: Text(
                    '在 ${targetDir.isEmpty ? '根目录' : '/$targetDir'} 下创建新目录',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => Navigator.of(ctx).pop('mkdir'),
                ),
                const Divider(),
                if (isMobile)
                  ListTile(
                    leading: const Icon(Icons.photo_library_outlined, color: YukiColors.ink),
                    title: const Text('从手机相册选图 / 整本相册上传'),
                    subtitle: const Text('支持多选图片或按手机相册建同名云端目录'),
                    onTap: () => Navigator.of(ctx).pop('phone'),
                  ),
                ListTile(
                  leading: const Icon(Icons.upload_file_outlined, color: YukiColors.ink),
                  title: Text(isMobile ? '上传任意本地文件（文档 / 压缩包等）' : '上传文件（支持多选）'),
                  onTap: () => Navigator.of(ctx).pop('files'),
                ),
                ListTile(
                  leading: const Icon(Icons.drive_folder_upload_outlined,
                      color: YukiColors.ink),
                  title: const Text('上传文件夹'),
                  subtitle: const Text('保留目录结构，重名目录/文件与已存在内容均弹窗提醒'),
                  onTap: () => Navigator.of(ctx).pop('folder'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (!mounted || choice == null) return;

    if (choice == 'mkdir') {
      await _showMkdirDialog(baseDir: targetDir);
      return;
    }

    List<LocalUploadItem> items = [];
    if (choice == 'phone') {
      final picked = await pickFromPhoneGallery(context, imagesOnly: false);
      if (picked != null) items = picked.items;
    } else if (choice == 'files') {
      final res = await FilePicker.platform.pickFiles(allowMultiple: true);
      if (res != null) {
        items = res.files
            .where((f) => f.path != null)
            .map((f) => LocalUploadItem(
                  localPath: f.path!,
                  name: f.name,
                  size: f.size,
                ))
            .toList();
      }
    } else if (choice == 'folder') {
      final picked = await pickLocalFolderForUpload(context);
      if (picked != null) items = picked.items;
    }

    if (!mounted || items.isEmpty) return;

    try {
      final summary = await UploadPlanner.uploadToPrivate(
        context: context,
        appState: widget.appState,
        baseDir: targetDir,
        rawItems: items,
        onItemUploaded: () {
          if (mounted && targetDir == _currentPath) _refresh();
        },
      );
      if (!mounted || summary == null) return;
      if (targetDir != _currentPath) {
        _go(targetDir);
      } else {
        _refresh();
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '上传到 ${targetDir.isEmpty ? '根目录' : '/$targetDir'}：${summary.describe()}',
          ),
          action: summary.enqueued > 0
              ? SnackBarAction(
                  label: '查看队列',
                  textColor: YukiColors.red,
                  onPressed: () =>
                      showUploadQueueSheet(context, widget.appState),
                )
              : null,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('上传失败：$e')),
      );
    }
  }

  Future<void> _showMkdirDialog({String? baseDir}) async {
    final dir = baseDir ?? _currentPath;
    final ctrl = TextEditingController();
    String? inlineErr;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setDlg) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: const Row(
            children: [
              Icon(Icons.create_new_folder_outlined, color: YukiColors.red, size: 20),
              SizedBox(width: 8),
              Text('新建文件夹', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '目标位置：/${dir.isEmpty ? '' : dir}',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11.5,
                  color: YukiColors.muted,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: ctrl,
                autofocus: true,
                decoration: InputDecoration(
                  hintText: '输入文件夹名称',
                  errorText: inlineErr,
                ),
                onChanged: (_) {
                  if (inlineErr != null) setDlg(() => inlineErr = null);
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                final name = ctrl.text.trim();
                final err = validateFolderName(name);
                if (err != null) {
                  setDlg(() => inlineErr = err);
                  return;
                }
                try {
                  await widget.appState.api.mkdir(joinPath(dir, name));
                  if (ctx.mounted) Navigator.of(ctx).pop(true);
                } catch (e) {
                  setDlg(() => inlineErr = e.toString());
                }
              },
              child: const Text('创建'),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    if (ok == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('文件夹已创建')),
      );
      if (dir != _currentPath) {
        _go(dir);
      } else {
        _refresh();
      }
    }
  }

  Future<void> _renameEntry(FsEntry entry) async {
    final ctrl = TextEditingController(text: entry.name);
    String? inlineErr;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setDlg) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: const Text('重命名'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: InputDecoration(errorText: inlineErr),
            onChanged: (_) {
              if (inlineErr != null) setDlg(() => inlineErr = null);
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                final newName = ctrl.text.trim();
                final err = validateFolderName(newName);
                if (err != null) {
                  setDlg(() => inlineErr = err);
                  return;
                }
                if (newName == entry.name) {
                  Navigator.of(ctx).pop(false);
                  return;
                }
                try {
                  await widget.appState.api.moveFs(
                    joinPath(_currentPath, entry.name),
                    joinPath(_currentPath, newName),
                  );
                  if (ctx.mounted) Navigator.of(ctx).pop(true);
                } catch (e) {
                  setDlg(() => inlineErr = e.toString());
                }
              },
              child: const Text('确定'),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    if (ok == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已重命名')),
      );
      _refresh();
    }
  }

  Future<void> _moveEntries(List<FsEntry> targets) async {
    final singleDir = targets.length == 1 && targets.first.isDir
        ? joinPath(_currentPath, targets.first.name)
        : null;
    final targetDir = await showCloudDirPicker(
      context,
      appState: widget.appState,
      initialDir: _currentPath,
      title: targets.length > 1 ? '移动 ${targets.length} 项到' : '移动到',
      confirmLabel: '移动到此目录',
      excludeDir: singleDir,
    );
    if (targetDir == null || !mounted) return;

    var moved = 0;
    for (final e in targets) {
      final from = joinPath(_currentPath, e.name);
      final to = joinPath(targetDir, e.name);
      if (from == to ||
          (e.isDir && (targetDir == from || targetDir.startsWith('$from/')))) {
        continue;
      }
      try {
        await widget.appState.api.moveFs(from, to);
        moved++;
      } catch (err) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('移动「${e.name}」失败：$err')),
          );
        }
      }
    }
    if (mounted && moved > 0) {
      _clearSelection();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已移动 $moved 项')),
      );
      _refresh();
    }
  }

  Future<void> _deleteEntries(List<FsEntry> targets) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: YukiColors.paperRaised,
        title: const Text('删除确认'),
        content: Text(
          targets.length == 1
              ? '确定删除${targets.first.isDir ? '目录' : '文件'}「${targets.first.name}」吗？${targets.first.isDir ? '目录内所有文件也会被删除，' : ''}其他空间的分享不受影响。'
              : '确定删除选中的 ${targets.length} 项吗？（含目录内容，其他空间的分享不受影响。）',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: YukiColors.red),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    var deleted = 0;
    for (final e in targets) {
      try {
        await widget.appState.api.deleteFs(
          joinPath(_currentPath, e.name),
          recursive: e.isDir,
        );
        deleted++;
      } catch (err) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('删除「${e.name}」失败：$err')),
          );
        }
      }
    }
    if (mounted && deleted > 0) {
      _clearSelection();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已删除 $deleted 项')),
      );
      _refresh();
      widget.appState.refreshQuota();
    }
  }

  Future<void> _copyEntries(List<FsEntry> targets) async {
    final singleDir = targets.length == 1 && targets.first.isDir
        ? joinPath(_currentPath, targets.first.name)
        : null;
    final targetDir = await showCloudDirPicker(
      context,
      appState: widget.appState,
      initialDir: _currentPath,
      title: targets.length > 1 ? '复制 ${targets.length} 项到' : '复制到',
      confirmLabel: '复制到此目录',
      excludeDir: singleDir,
    );
    if (targetDir == null || !mounted) return;

    Set<String> targetNames = <String>{};
    if (targetDir == _currentPath) {
      targetNames = _entries.map((e) => e.name).toSet();
    } else {
      try {
        final existing = await widget.appState.api.listFs(targetDir);
        targetNames = existing.map((e) => e.name).toSet();
      } catch (_) {}
    }

    var copiedItems = 0;
    var copiedFiles = 0;
    for (final e in targets) {
      final from = joinPath(_currentPath, e.name);
      if (e.isDir && (targetDir == from || targetDir.startsWith('$from/'))) {
        continue;
      }
      var destName = e.name;
      if (targetDir == _currentPath || targetNames.contains(destName)) {
        final dot = e.isDir ? -1 : destName.lastIndexOf('.');
        final copySeed = dot > 0
            ? '${destName.substring(0, dot)} (副本)${destName.substring(dot)}'
            : '$destName (副本)';
        destName = makeUniqueName(copySeed, targetNames);
      } else {
        targetNames.add(destName);
      }
      final to = joinPath(targetDir, destName);
      try {
        final n = await widget.appState.api.copyFs(from, to);
        copiedItems++;
        copiedFiles += n;
      } catch (err) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('复制「${e.name}」失败：$err')),
          );
        }
      }
    }
    if (mounted && copiedItems > 0) {
      _clearSelection();
      widget.appState.refreshQuota();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已复制 $copiedItems 项（零字节秒级克隆 $copiedFiles 个文件）'),
        ),
      );
      if (targetDir == _currentPath) _refresh();
    }
  }

  Future<void> _downloadZipEntries(List<FsEntry> targets) async {
    if (targets.isEmpty) return;
    final paths = targets.map((e) => joinPath(_currentPath, e.name)).toList();
    final zipName = targets.length == 1
        ? '${targets.first.name}.zip'
        : '${_currentPath.isEmpty ? 'yukipan' : _currentPath.split('/').last}_${targets.length}项.zip';
    try {
      final saved = await DownloadService.downloadFsZip(
        context: context,
        api: widget.appState.api,
        paths: paths,
        zipName: zipName,
      );
      if (!mounted || saved == null) return;
      _clearSelection();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('压缩包已保存：$saved')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('打包下载失败：$e')),
      );
    }
  }

  Future<void> _showPropertiesSheet(FsEntry entry) async {
    final fullPath = joinPath(_currentPath, entry.name);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: YukiColors.paperRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => _FsInfoSheet(
        appState: widget.appState,
        logicalPath: fullPath,
      ),
    );
  }

  /// 分享私有文件到访客空间（支持单文件与多选批量）：支持「独立 24h 链接」「绑定已有命名密钥」「新建命名密钥并绑定」。
  Future<void> _shareToGuest(List<FsEntry> targets) async {
    final paths = targets.map((e) => joinPath(_currentPath, e.name)).toList();
    final titleLabel = targets.length == 1
        ? targets.first.name
        : '${targets.length} 项（目录将自动展开文件）';
    final shared = await showDialog<bool>(
      context: context,
      builder: (ctx) => _ShareToGuestDialog(
        appState: widget.appState,
        paths: paths,
        displayLabel: titleLabel,
      ),
    );
    if (shared == true && mounted && targets.length > 1) {
      _clearSelection();
    }
  }

  Future<void> _downloadEntryAt(String fullPath, String name) async {
    try {
      final url = widget.appState.api.fsFileUrl('download', fullPath);
      final saved = await DownloadService.downloadFile(
        context: context,
        api: widget.appState.api,
        url: url,
        filename: name,
        saveToGallery: isImageName(name),
      );
      if (!mounted || saved == null) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存：$saved')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('下载失败：$e')),
      );
    }
  }

  Future<void> _downloadEntry(FsEntry entry) =>
      _downloadEntryAt(joinPath(_currentPath, entry.name), entry.name);

  Future<void> _openPreviewAt(
    String fullPath,
    String name,
    int size, {
    List<({String fullPath, String name})>? siblingImages,
  }) async {
    if (isImageName(name)) {
      final items = siblingImages != null && siblingImages.isNotEmpty
          ? siblingImages
          : [(fullPath: fullPath, name: name)];
      final idx = items.indexWhere((e) => e.fullPath == fullPath);
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (ctx) => _PrivateImageLightboxScreen(
            appState: widget.appState,
            items: items,
            initialIndex: idx >= 0 ? idx : 0,
          ),
        ),
      );
    } else if (isPdfName(name) || isVideoName(name)) {
      try {
        await DownloadService.downloadAndOpenNative(
          context: context,
          api: widget.appState.api,
          url: widget.appState.api.fsFileUrl('preview', fullPath),
          filename: name,
        );
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('打开文件失败：$e')),
        );
      }
    } else if (isTextName(name)) {
      if (size > _kMaxTextPreviewBytes) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('文本文件超过 2MB，请点击菜单下载查看')),
        );
        return;
      }
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (ctx) => _TextPreviewScreen(
            appState: widget.appState,
            logicalPath: fullPath,
            title: name,
          ),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('该文件类型暂不支持页内预览'),
          action: SnackBarAction(
            label: '直接下载',
            textColor: YukiColors.red,
            onPressed: () => _downloadEntryAt(fullPath, name),
          ),
        ),
      );
    }
  }

  void _openPreview(FsEntry entry) {
    final fullPath = joinPath(_currentPath, entry.name);
    final images = _sortedEntries
        .where((e) => !e.isDir && isImageName(e.name))
        .map((e) => (fullPath: joinPath(_currentPath, e.name), name: e.name))
        .toList();
    _openPreviewAt(fullPath, entry.name, entry.size, siblingImages: images);
  }

  void _handleEntryMenuAction(FsEntry e, String action) async {
    final fullPath = joinPath(_currentPath, e.name);
    switch (action) {
      case 'select':
        _toggleSelect(e.name);
      case 'download':
        _downloadEntry(e);
      case 'zip':
        _downloadZipEntries([e]);
      case 'info':
        _showPropertiesSheet(e);
      case 'share_album':
        await showShareToAlbumDialog(
          context,
          appState: widget.appState,
          paths: [fullPath],
          isSingleFile: !e.isDir,
          suggestedAlbumName: e.isDir ? e.name : null,
        );
      case 'share_guest':
        _shareToGuest([e]);
      case 'copy':
        _copyEntries([e]);
      case 'rename':
        _renameEntry(e);
      case 'move':
        _moveEntries([e]);
      case 'delete':
        _deleteEntries([e]);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, child) {
        if (!widget.appState.isLoggedIn) {
          return Scaffold(
            appBar: AppBar(title: const Text('私有文件')),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 64,
                      height: 64,
                      decoration: BoxDecoration(
                        color: YukiColors.paperRaised,
                        shape: BoxShape.circle,
                        border: Border.all(color: YukiColors.soft),
                      ),
                      child: const Icon(Icons.lock_outline_rounded,
                          size: 30, color: YukiColors.muted),
                    ),
                    const SizedBox(height: 14),
                    const Text(
                      '私有存储需要登录后使用',
                      style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '支持文件夹上传、秒传查重、批量分享到图床与访客空间',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.5, color: YukiColors.muted),
                    ),
                    const SizedBox(height: 18),
                    FilledButton(
                      onPressed: () async {
                        await Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (ctx) => LoginScreen(appState: widget.appState),
                          ),
                        );
                        if (widget.appState.isLoggedIn) _refresh();
                      },
                      child: const Text('前往登录'),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        final quota = widget.appState.quota?.privateSpace;
        final segs = _currentPath.isEmpty ? const <String>[] : _currentPath.split('/');
        final selectedEntries =
            _entries.where((e) => _selected.contains(e.name)).toList();
        final cardMode = widget.appState.filesCardMode;

        return PopScope(
          canPop: !_selectionMode && _currentPath.isEmpty,
          onPopInvokedWithResult: (didPop, result) {
            if (didPop) return;
            if (_selectionMode) {
              _clearSelection();
            } else if (_currentPath.isNotEmpty) {
              _go(parentPath(_currentPath));
            }
          },
          child: Scaffold(
            appBar: AppBar(
              leading: _selectionMode
                  ? IconButton(
                      icon: const Icon(Icons.close_rounded),
                      onPressed: _clearSelection,
                    )
                  : _currentPath.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.arrow_back_rounded),
                          onPressed: () => _go(parentPath(_currentPath)),
                        )
                      : null,
              title: Text(
                _selectionMode
                    ? '已选 ${_selected.length} 项'
                    : _currentPath.isEmpty
                        ? '私有文件'
                        : segs.last,
                overflow: TextOverflow.ellipsis,
              ),
              actions: [
                if (_selectionMode) ...[
                  YukiHeaderAction(
                    icon: _selected.length == _entries.length
                        ? Icons.deselect_rounded
                        : Icons.select_all_rounded,
                    tooltip: _selected.length == _entries.length ? '取消全选' : '全选',
                    onPressed: () {
                      setState(() {
                        if (_selected.length == _entries.length) {
                          _selected.clear();
                        } else {
                          _selected.addAll(_entries.map((e) => e.name));
                        }
                      });
                      _syncSelectionCallback();
                    },
                  ),
                ] else ...[
                  YukiHeaderAction(
                    icon: cardMode
                        ? Icons.view_list_rounded
                        : Icons.grid_view_rounded,
                    tooltip: cardMode ? '切换列表模式' : '切换卡片模式',
                    onPressed: () => widget.appState.setFilesCardMode(!cardMode),
                  ),
                  ValueListenableBuilder<int>(
                    valueListenable: widget.appState.uploadTick,
                    builder: (ctx, tick, innerChild) {
                      if (widget.appState.uploads.isEmpty) {
                        return const SizedBox.shrink();
                      }
                      return YukiHeaderAction(
                        icon: Icons.cloud_upload_outlined,
                        tooltip: '上传队列',
                        badgeCount: widget.appState.activeUploadCount,
                        onPressed: () => showUploadQueueSheet(context, widget.appState),
                      );
                    },
                  ),
                  YukiHeaderAction(
                    icon: Icons.refresh_rounded,
                    tooltip: '刷新',
                    onPressed: _refresh,
                  ),
                ],
                const SizedBox(width: 4),
              ],
            ),
            floatingActionButton: _selectionMode
                ? null
                : FloatingActionButton.extended(
                    heroTag: 'files_action_fab',
                    onPressed: _openActionMenu,
                    backgroundColor: YukiColors.ink,
                    foregroundColor: YukiColors.paper,
                    icon: const Icon(Icons.add_rounded),
                    label: const Text('新建 / 上传'),
                  ),
            bottomNavigationBar: _selectionMode
                ? SafeArea(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 6),
                      decoration: const BoxDecoration(
                        color: YukiColors.paperRaised,
                        border: Border(top: BorderSide(color: YukiColors.soft)),
                      ),
                      child: Row(
                        children: [
                          _SelectionBarBtn(
                            icon: Icons.photo_library_outlined,
                            label: '图床',
                            onTap: () async {
                              final paths = selectedEntries
                                  .map((e) => joinPath(_currentPath, e.name))
                                  .toList();
                              final singleDir = selectedEntries.length == 1 &&
                                  selectedEntries.first.isDir;
                              final ok = await showShareToAlbumDialog(
                                context,
                                appState: widget.appState,
                                paths: paths,
                                isSingleFile: selectedEntries.length == 1 &&
                                    !selectedEntries.first.isDir,
                                suggestedAlbumName: singleDir
                                    ? selectedEntries.first.name
                                    : null,
                              );
                              if (ok == true && mounted) {
                                _clearSelection();
                              }
                            },
                          ),
                          _SelectionBarBtn(
                            icon: Icons.vpn_key_outlined,
                            label: '访客',
                            onTap: () => _shareToGuest(selectedEntries),
                          ),
                          _SelectionBarBtn(
                            icon: Icons.archive_outlined,
                            label: '打包',
                            onTap: () => _downloadZipEntries(selectedEntries),
                          ),
                          _SelectionBarBtn(
                            icon: Icons.content_copy_rounded,
                            label: '复制',
                            onTap: () => _copyEntries(selectedEntries),
                          ),
                          _SelectionBarBtn(
                            icon: Icons.drive_file_move_outlined,
                            label: '移动',
                            onTap: () => _moveEntries(selectedEntries),
                          ),
                          _SelectionBarBtn(
                            icon: Icons.delete_outline,
                            label: '删除',
                            color: YukiColors.red,
                            onTap: () => _deleteEntries(selectedEntries),
                          ),
                        ],
                      ),
                    ),
                  )
                : null,
            body: Column(
              children: [
                // 面包屑 + 配额细条
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                  decoration: const BoxDecoration(
                    color: YukiColors.paperRaised,
                    border: Border(bottom: BorderSide(color: YukiColors.softer)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            InkWell(
                              onTap: () => _go(''),
                              child: Text(
                                '根目录',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: _currentPath.isEmpty
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: _currentPath.isEmpty
                                      ? YukiColors.ink
                                      : YukiColors.blue,
                                ),
                              ),
                            ),
                            for (var i = 0; i < segs.length; i++) ...[
                              const Padding(
                                padding: EdgeInsets.symmetric(horizontal: 4),
                                child: Text('/', style: TextStyle(color: YukiColors.muted)),
                              ),
                              InkWell(
                                onTap: () => _go(segs.sublist(0, i + 1).join('/')),
                                child: Text(
                                  segs[i],
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: i == segs.length - 1
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: i == segs.length - 1
                                        ? YukiColors.ink
                                        : YukiColors.blue,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (quota != null) ...[
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(999),
                                child: LinearProgressIndicator(
                                  value: quota.ratio,
                                  minHeight: 3.5,
                                  backgroundColor: YukiColors.soft,
                                  valueColor:
                                      const AlwaysStoppedAnimation(YukiColors.red),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Text(
                              '${fmtBytes(quota.used)} / ${fmtBytes(quota.limit)}',
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11,
                                color: YukiColors.muted,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                // 搜索与排序栏
                Container(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                  decoration: const BoxDecoration(
                    color: YukiColors.paper,
                    border: Border(bottom: BorderSide(color: YukiColors.softer)),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: SizedBox(
                          height: 36,
                          child: TextField(
                            controller: _searchCtrl,
                            onChanged: _onSearchChanged,
                            style: const TextStyle(fontSize: 13),
                            decoration: InputDecoration(
                              hintText: _currentPath.isEmpty
                                  ? '递归搜索全部私有文件…'
                                  : '在当前目录及子目录中搜索…',
                              hintStyle: const TextStyle(
                                  fontSize: 12.5, color: YukiColors.muted),
                              prefixIcon: const Icon(Icons.search_rounded,
                                  size: 17, color: YukiColors.muted),
                              suffixIcon: _searchCtrl.text.isNotEmpty ||
                                      _searchQuery.isNotEmpty
                                  ? IconButton(
                                      icon: const Icon(Icons.close_rounded,
                                          size: 16),
                                      onPressed: _clearSearch,
                                    )
                                  : null,
                              filled: true,
                              fillColor: YukiColors.paperRaised,
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 0),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(9),
                                borderSide:
                                    const BorderSide(color: YukiColors.soft),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(9),
                                borderSide:
                                    const BorderSide(color: YukiColors.soft),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Tooltip(
                        message: '排序',
                        child: InkWell(
                          borderRadius: BorderRadius.circular(9),
                          onTap: _openSortSheet,
                          child: Container(
                            height: 36,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color: YukiColors.paperRaised,
                              borderRadius: BorderRadius.circular(9),
                              border: Border.all(color: YukiColors.soft),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.sort_rounded,
                                    size: 17, color: YukiColors.ink),
                                const SizedBox(width: 2),
                                Text(
                                  _sortAsc ? '↑' : '↓',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if ((_loading && _entries.isNotEmpty) || _searching)
                  const LinearProgressIndicator(
                    minHeight: 2,
                    backgroundColor: Colors.transparent,
                    valueColor: AlwaysStoppedAnimation(YukiColors.red),
                  ),
                Expanded(
                  child: _searchQuery.isNotEmpty
                      ? _buildSearchResults()
                      : _buildBody(cardMode),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildSearchResults() {
    if (_searching && _searchHits.isEmpty) {
      return const Center(
          child: CircularProgressIndicator(color: YukiColors.red));
    }
    if (_searchHits.isEmpty) {
      return Center(
        child: Text(
          '没有找到包含「$_searchQuery」的文件或目录',
          style: const TextStyle(color: YukiColors.muted),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
      itemCount: _searchHits.length,
      separatorBuilder: (ctx, idx) => const SizedBox(height: 8),
      itemBuilder: (ctx, i) {
        final hit = _searchHits[i];
        final dir = parentPath(hit.path);
        return Card(
          color: YukiColors.paperRaised,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () {
              if (hit.isDir) {
                _go(hit.path);
              } else {
                _openPreviewAt(hit.path, hit.name, hit.size);
              }
            },
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
              child: Row(
                children: [
                  Icon(
                    hit.isDir
                        ? Icons.folder_rounded
                        : isPdfName(hit.name)
                            ? Icons.picture_as_pdf_outlined
                            : isImageName(hit.name)
                                ? Icons.image_outlined
                                : Icons.insert_drive_file_outlined,
                    color: hit.isDir ? YukiColors.red : YukiColors.muted,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          hit.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontWeight: FontWeight.w700, fontSize: 13.5),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '/${dir.isEmpty ? '' : '$dir/'} · ${hit.isDir ? '目录' : fmtBytes(hit.size)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: YukiColors.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '定位所在目录',
                    icon: const Icon(Icons.folder_open_outlined,
                        size: 19, color: YukiColors.blue),
                    onPressed: () => _go(hit.isDir ? hit.path : dir),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildBody(bool cardMode) {
    final sorted = _sortedEntries;
    if (_loading && _entries.isEmpty) {
      return const Center(child: CircularProgressIndicator(color: YukiColors.red));
    }
    if (_error != null && _entries.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_error!, style: const TextStyle(color: YukiColors.red)),
              const SizedBox(height: 10),
              OutlinedButton(onPressed: _refresh, child: const Text('重试')),
            ],
          ),
        ),
      );
    }
    if (_entries.isEmpty) {
      return RefreshIndicator(
        onRefresh: _refresh,
        child: ListView(
          children: const [
            SizedBox(height: 120),
            Center(
              child: Text(
                '此目录为空\n点击右下角「新建 / 上传」添加文件夹或文件',
                textAlign: TextAlign.center,
                style: TextStyle(color: YukiColors.muted),
              ),
            ),
          ],
        ),
      );
    }

    if (cardMode) {
      return RefreshIndicator(
        onRefresh: _refresh,
        child: GridView.builder(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            mainAxisSpacing: 10,
            crossAxisSpacing: 10,
            childAspectRatio: 0.92,
          ),
          itemCount: sorted.length,
          itemBuilder: (ctx, i) => _buildCardTile(sorted[i]),
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView.separated(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
        itemCount: sorted.length,
        separatorBuilder: (ctx, idx) => const SizedBox(height: 8),
        itemBuilder: (ctx, i) => _buildListTile(sorted[i]),
      ),
    );
  }

  Widget _buildListTile(FsEntry e) {
    final fullPath = joinPath(_currentPath, e.name);
    final selected = _selected.contains(e.name);
    return Card(
      color: selected
          ? YukiColors.red.withValues(alpha: 0.08)
          : YukiColors.paperRaised,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected ? YukiColors.red : YukiColors.soft,
          width: selected ? 1.4 : 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () {
          if (_selectionMode) {
            _toggleSelect(e.name);
          } else if (e.isDir) {
            _go(fullPath);
          } else {
            _openPreview(e);
          }
        },
        onLongPress: () => _toggleSelect(e.name),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 9, 4, 9),
          child: Row(
            children: [
              if (_selectionMode)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Icon(
                    selected
                        ? Icons.check_circle_rounded
                        : Icons.radio_button_unchecked_rounded,
                    size: 21,
                    color: selected ? YukiColors.red : YukiColors.muted,
                  ),
                ),
              _buildThumbWidget(e, fullPath, size: 46, radius: 8),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      e.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      e.isDir
                          ? '文件夹 · ${fmtTime(e.modified)}'
                          : '${fmtBytes(e.size)} · ${fmtTime(e.modified)}',
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        color: YukiColors.muted,
                      ),
                    ),
                  ],
                ),
              ),
              if (!_selectionMode) _buildOverflowMenu(e),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCardTile(FsEntry e) {
    final fullPath = joinPath(_currentPath, e.name);
    final selected = _selected.contains(e.name);
    final isImg = !e.isDir && isImageName(e.name);

    return Card(
      color: selected
          ? YukiColors.red.withValues(alpha: 0.08)
          : YukiColors.paperRaised,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected ? YukiColors.red : YukiColors.soft,
          width: selected ? 1.5 : 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () {
          if (_selectionMode) {
            _toggleSelect(e.name);
          } else if (e.isDir) {
            _go(fullPath);
          } else {
            _openPreview(e);
          }
        },
        onLongPress: () => _toggleSelect(e.name),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Container(
                    color: YukiColors.softer,
                    child: isImg
                        ? CachedNetworkImage(
                            imageUrl: widget.appState.api.fsThumbUrl(fullPath),
                            httpHeaders: widget.appState.api.authHeaders,
                            memCacheWidth: 320,
                            fit: BoxFit.cover,
                            placeholder: (c, u) => Container(color: YukiColors.softer),
                            errorWidget: (c, u, err) => const Icon(
                              Icons.image_outlined,
                              size: 36,
                              color: YukiColors.muted,
                            ),
                          )
                        : Center(
                            child: Icon(
                              _iconFor(e),
                              size: 40,
                              color: e.isDir ? YukiColors.red : YukiColors.muted,
                            ),
                          ),
                  ),
                  if (_selectionMode)
                    Positioned(
                      top: 7,
                      left: 7,
                      child: Container(
                        width: 24,
                        height: 24,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: selected
                              ? YukiColors.red
                              : Colors.black.withValues(alpha: 0.36),
                          border: Border.all(color: Colors.white, width: 1.5),
                        ),
                        child: selected
                            ? const Icon(Icons.check, size: 15, color: Colors.white)
                            : null,
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 7, 2, 7),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          e.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          e.isDir ? '文件夹' : fmtBytes(e.size),
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: YukiColors.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!_selectionMode) _buildOverflowMenu(e, compact: true),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  IconData _iconFor(FsEntry e) {
    if (e.isDir) return Icons.folder_rounded;
    if (isImageName(e.name)) return Icons.image_outlined;
    if (isPdfName(e.name)) return Icons.picture_as_pdf_outlined;
    if (isVideoName(e.name)) return Icons.movie_outlined;
    if (isTextName(e.name)) return Icons.description_outlined;
    return Icons.insert_drive_file_outlined;
  }

  Widget _buildThumbWidget(
    FsEntry e,
    String fullPath, {
    required double size,
    required double radius,
  }) {
    if (e.isDir) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: YukiColors.red.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(radius),
        ),
        child: const Icon(Icons.folder_rounded, color: YukiColors.red, size: 24),
      );
    }
    if (isImageName(e.name)) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: Container(
          width: size,
          height: size,
          color: YukiColors.softer,
          child: CachedNetworkImage(
            imageUrl: widget.appState.api.fsThumbUrl(fullPath),
            httpHeaders: widget.appState.api.authHeaders,
            memCacheWidth: 160,
            fit: BoxFit.cover,
            placeholder: (c, u) => Container(color: YukiColors.softer),
            errorWidget: (c, u, err) => const Icon(
              Icons.image_outlined,
              size: 20,
              color: YukiColors.muted,
            ),
          ),
        ),
      );
    }
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: YukiColors.softer,
        borderRadius: BorderRadius.circular(radius),
      ),
      child: Icon(_iconFor(e), size: 22, color: YukiColors.muted),
    );
  }

  Widget _buildOverflowMenu(FsEntry e, {bool compact = false}) {
    return PopupMenuButton<String>(
      icon: Icon(
        Icons.more_vert_rounded,
        size: compact ? 18 : 20,
        color: YukiColors.muted,
      ),
      padding: EdgeInsets.zero,
      onSelected: (v) => _handleEntryMenuAction(e, v),
      itemBuilder: (ctx) => [
        const PopupMenuItem(value: 'select', child: Text('多选')),
        const PopupMenuItem(value: 'info', child: Text('属性与分享状态')),
        if (!e.isDir)
          const PopupMenuItem(value: 'download', child: Text('下载'))
        else
          const PopupMenuItem(value: 'zip', child: Text('打包下载 ZIP')),
        if (e.isDir)
          const PopupMenuItem(value: 'share_album', child: Text('整目录分享到图床相册'))
        else if (isImageName(e.name))
          const PopupMenuItem(value: 'share_album', child: Text('分享到图床相册')),
        const PopupMenuItem(value: 'share_guest', child: Text('分享到访客空间 / 绑定密钥')),
        const PopupMenuItem(value: 'copy', child: Text('复制到…')),
        const PopupMenuItem(value: 'rename', child: Text('重命名')),
        const PopupMenuItem(value: 'move', child: Text('移动到…')),
        const PopupMenuItem(
          value: 'delete',
          child: Text('删除', style: TextStyle(color: YukiColors.red)),
        ),
      ],
    );
  }
}

class _SelectionBarBtn extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color? color;

  const _SelectionBarBtn({
    required this.icon,
    required this.label,
    required this.onTap,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final c = color ?? YukiColors.ink;
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 19, color: c),
              const SizedBox(height: 2),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: c,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PrivateImageLightboxScreen extends StatefulWidget {
  final AppState appState;
  final List<({String fullPath, String name})> items;
  final int initialIndex;

  const _PrivateImageLightboxScreen({
    required this.appState,
    required this.items,
    required this.initialIndex,
  });

  @override
  State<_PrivateImageLightboxScreen> createState() =>
      _PrivateImageLightboxScreenState();
}

class _PrivateImageLightboxScreenState
    extends State<_PrivateImageLightboxScreen> {
  late final PageController _pageCtrl;
  late int _index;

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, widget.items.length - 1);
    _pageCtrl = PageController(initialPage: _index);
  }

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  Future<void> _downloadCurrent() async {
    final cur = widget.items[_index];
    try {
      final saved = await DownloadService.downloadFile(
        context: context,
        api: widget.appState.api,
        url: widget.appState.api.fsFileUrl('download', cur.fullPath),
        filename: cur.name,
        saveToGallery: true,
      );
      if (!mounted || saved == null) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存到相册：$saved')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('下载失败：$e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cur = widget.items[_index];
    return Scaffold(
      backgroundColor: const Color(0xFF0E0D0C),
      appBar: AppBar(
        backgroundColor: const Color(0xFF0E0D0C),
        foregroundColor: YukiColors.paper,
        shape: const Border(),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              cur.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: YukiColors.paper, fontSize: 15),
            ),
            if (widget.items.length > 1)
              Text(
                '${_index + 1} / ${widget.items.length}',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  color: Color(0xFFB5AEA3),
                ),
              ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '保存到相册',
            icon: const Icon(Icons.download_rounded),
            onPressed: _downloadCurrent,
          ),
        ],
      ),
      body: PageView.builder(
        controller: _pageCtrl,
        itemCount: widget.items.length,
        onPageChanged: (i) => setState(() => _index = i),
        itemBuilder: (ctx, i) {
          final it = widget.items[i];
          return InteractiveViewer(
            maxScale: 4.5,
            child: Center(
              child: CachedNetworkImage(
                imageUrl: widget.appState.api.fsFileUrl('preview', it.fullPath),
                httpHeaders: widget.appState.api.authHeaders,
                fit: BoxFit.contain,
                placeholder: (c, u) =>
                    const CircularProgressIndicator(color: YukiColors.red),
                errorWidget: (c, u, e) => const Icon(
                  Icons.broken_image_outlined,
                  color: YukiColors.muted,
                  size: 48,
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _FsInfoSheet extends StatefulWidget {
  final AppState appState;
  final String logicalPath;

  const _FsInfoSheet({required this.appState, required this.logicalPath});

  @override
  State<_FsInfoSheet> createState() => _FsInfoSheetState();
}

class _FsInfoSheetState extends State<_FsInfoSheet> {
  FsInfoView? _info;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final info = await widget.appState.api.fsInfo(widget.logicalPath);
      if (mounted) {
        setState(() {
          _info = info;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _revokeGallery(GalleryShareRef ref) async {
    try {
      await widget.appState.api.deleteImage(ref.id);
      widget.appState.bumpPhotosRevision();
      widget.appState.refreshQuota();
      await _load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已从图床撤销分享')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('撤销失败：$e')),
        );
      }
    }
  }

  Future<void> _revokeGuest(GuestShareRef ref) async {
    try {
      await widget.appState.api.deleteGuestFile(ref.id);
      widget.appState.bumpGuestRevision();
      widget.appState.refreshQuota();
      await _load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已撤销访客分享')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('撤销失败：$e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.8,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.info_outline_rounded,
                      size: 19, color: YukiColors.red),
                  const SizedBox(width: 8),
                  const Text('属性与分享状态',
                      style:
                          TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 19),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const Divider(),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(
                    child: CircularProgressIndicator(color: YukiColors.red),
                  ),
                )
              else if (_error != null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(_error!,
                      style: const TextStyle(color: YukiColors.red)),
                )
              else if (info != null)
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: YukiColors.paper,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: YukiColors.soft),
                          ),
                          child: Column(
                            children: [
                              _InfoRow(label: '路径', value: '/${info.path}'),
                              _InfoRow(
                                label: '类型',
                                value: info.isDir ? '目录' : '文件',
                              ),
                              _InfoRow(
                                label: info.isDir ? '递归大小' : '大小',
                                value: fmtBytes(info.size),
                              ),
                              if (info.isDir)
                                _InfoRow(
                                  label: '包含内容',
                                  value:
                                      '${info.fileCount} 个文件，${info.dirCount} 个子目录',
                                ),
                              if (info.modified != null)
                                _InfoRow(
                                  label: '修改时间',
                                  value: fmtTime(info.modified),
                                ),
                            ],
                          ),
                        ),
                        if (info.sha256 != null && info.sha256!.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              const Text('SHA-256',
                                  style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      color: YukiColors.muted)),
                              const Spacer(),
                              TextButton.icon(
                                style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact),
                                onPressed: () {
                                  Clipboard.setData(
                                      ClipboardData(text: info.sha256!));
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                        content: Text('SHA-256 已复制')),
                                  );
                                },
                                icon: const Icon(Icons.copy_rounded, size: 14),
                                label: const Text('复制'),
                              ),
                            ],
                          ),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: YukiColors.paper,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: YukiColors.softer),
                            ),
                            child: SelectableText(
                              info.sha256!,
                              style: const TextStyle(
                                  fontFamily: 'monospace', fontSize: 11),
                            ),
                          ),
                        ],
                        if (!info.isDir) ...[
                          const SizedBox(height: 14),
                          Text(
                            '图床公开分享 (${info.galleryShares.length})',
                            style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: YukiColors.muted),
                          ),
                          const SizedBox(height: 6),
                          if (info.galleryShares.isEmpty)
                            const Text('暂未分享到公开图床',
                                style: TextStyle(
                                    fontSize: 12, color: YukiColors.muted))
                          else
                            for (final g in info.galleryShares)
                              ListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                leading: const Icon(
                                    Icons.photo_library_outlined,
                                    size: 18),
                                title: Text('相册「${g.albumName}」'),
                                subtitle: Text(g.origName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis),
                                trailing: TextButton(
                                  style: TextButton.styleFrom(
                                      foregroundColor: YukiColors.red),
                                  onPressed: () => _revokeGallery(g),
                                  child: const Text('撤销'),
                                ),
                              ),
                          const SizedBox(height: 12),
                          Text(
                            '访客空间分享 (${info.guestShares.length})',
                            style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: YukiColors.muted),
                          ),
                          const SizedBox(height: 6),
                          if (info.guestShares.isEmpty)
                            const Text('暂未分享到访客空间',
                                style: TextStyle(
                                    fontSize: 12, color: YukiColors.muted))
                          else
                            for (final s in info.guestShares)
                              ListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                leading: const Icon(Icons.vpn_key_outlined,
                                    size: 18),
                                title: Text(
                                  s.keyCode != null
                                      ? '${(s.keyNote?.isNotEmpty ?? false) ? '${s.keyNote} · ' : ''}${groupGuestCode(s.keyCode!)}'
                                      : '独立免密直链',
                                ),
                                subtitle: CountdownText(expiresAt: s.expiresAt),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    IconButton(
                                      tooltip: '复制直链',
                                      icon: const Icon(Icons.copy_rounded,
                                          size: 17),
                                      onPressed: () {
                                        Clipboard.setData(ClipboardData(
                                          text: widget.appState.api
                                              .absoluteUrl(s.url),
                                        ));
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(const SnackBar(
                                                content: Text('直链已复制')));
                                      },
                                    ),
                                    TextButton(
                                      style: TextButton.styleFrom(
                                          foregroundColor: YukiColors.red),
                                      onPressed: () => _revokeGuest(s),
                                      child: const Text('撤销'),
                                    ),
                                  ],
                                ),
                              ),
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;

  const _InfoRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 70,
            child: Text(
              label,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: YukiColors.muted,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: YukiColors.ink,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum _GuestShareMode { standalone, existingKey, newKey }

class _ShareToGuestDialog extends StatefulWidget {
  final AppState appState;
  final List<String> paths;
  final String displayLabel;

  const _ShareToGuestDialog({
    required this.appState,
    required this.paths,
    required this.displayLabel,
  });

  @override
  State<_ShareToGuestDialog> createState() => _ShareToGuestDialogState();
}

class _ShareToGuestDialogState extends State<_ShareToGuestDialog> {
  List<GuestKeyView> _activeKeys = [];
  bool _loadingKeys = true;
  _GuestShareMode _mode = _GuestShareMode.standalone;
  String? _selectedKeyId;
  String _newKeyTtl = '24h';
  final _newKeyNoteCtrl = TextEditingController();
  bool _busy = false;
  String? _error;
  GuestShareBatchResp? _batchResult;

  @override
  void initState() {
    super.initState();
    _loadKeys();
  }

  @override
  void dispose() {
    _newKeyNoteCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadKeys() async {
    try {
      final list = await widget.appState.api.listGuestKeys();
      if (!mounted) return;
      final active = list.where((k) => k.status == 'active').toList();
      setState(() {
        _activeKeys = active;
        if (active.isNotEmpty) {
          _selectedKeyId = active.first.id;
        }
        _loadingKeys = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingKeys = false);
    }
  }

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await widget.appState.api.shareGuestBatch(
        paths: widget.paths,
        keyId: _mode == _GuestShareMode.existingKey ? _selectedKeyId : null,
        newKeyTtl: _mode == _GuestShareMode.newKey ? _newKeyTtl : null,
        newKeyNote:
            _mode == _GuestShareMode.newKey ? _newKeyNoteCtrl.text.trim() : null,
      );
      widget.appState.bumpGuestRevision();
      widget.appState.refreshQuota();
      if (!mounted) return;
      setState(() => _batchResult = res);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final res = _batchResult;
    return AlertDialog(
      backgroundColor: YukiColors.paperRaised,
      title: Text(
        res == null ? '分享到访客空间' : '已分享到访客空间',
        style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
      ),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: res == null ? _buildForm() : _buildResult(res),
        ),
      ),
      actions: [
        if (res == null) ...[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: Text(_busy ? '分享中…' : '创建分享'),
          ),
        ] else ...[
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('完成'),
          ),
        ],
      ],
    );
  }

  Widget _buildForm() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          widget.displayLabel,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
        ),
        const SizedBox(height: 6),
        const Text(
          '仅免密直链仅管理员列表可见，拿到 URL 即可免密下载（24h 失效）；绑定密钥后，访客输入 8 位短码或打开直达链接即可查看并下载。',
          style: TextStyle(fontSize: 12.5, color: YukiColors.muted),
        ),
        const SizedBox(height: 12),
        if (_loadingKeys)
          const LinearProgressIndicator(color: YukiColors.red)
        else ...[
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              ChoiceChip(
                label: const Text('仅免密直链 (24h)'),
                selected: _mode == _GuestShareMode.standalone,
                onSelected: (v) =>
                    setState(() => _mode = _GuestShareMode.standalone),
              ),
              if (_activeKeys.isNotEmpty)
                ChoiceChip(
                  label: const Text('绑定已有密钥'),
                  selected: _mode == _GuestShareMode.existingKey,
                  onSelected: (v) =>
                      setState(() => _mode = _GuestShareMode.existingKey),
                ),
              ChoiceChip(
                label: const Text('新建命名密钥'),
                selected: _mode == _GuestShareMode.newKey,
                onSelected: (v) =>
                    setState(() => _mode = _GuestShareMode.newKey),
              ),
            ],
          ),
          if (_mode == _GuestShareMode.existingKey && _activeKeys.isNotEmpty) ...[
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              initialValue: _selectedKeyId,
              decoration: const InputDecoration(labelText: '目标有效密钥'),
              items: _activeKeys
                  .map((k) => DropdownMenuItem(
                        value: k.id,
                        child: Text(
                          k.note.isNotEmpty
                              ? '${k.note} (${groupGuestCode(k.code)})'
                              : groupGuestCode(k.code),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ))
                  .toList(),
              onChanged: (v) => setState(() => _selectedKeyId = v),
            ),
          ],
          if (_mode == _GuestShareMode.newKey) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _newKeyNoteCtrl,
              decoration: const InputDecoration(
                labelText: '密钥名称',
                hintText: '例如：发给张三的合同',
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final pair in _kGuestTtlOptions)
                  ChoiceChip(
                    label: Text(pair.$2),
                    selected: _newKeyTtl == pair.$1,
                    onSelected: (v) => setState(() => _newKeyTtl = pair.$1),
                  ),
              ],
            ),
          ],
        ],
        if (_error != null) ...[
          const SizedBox(height: 10),
          Text(_error!,
              style: const TextStyle(color: YukiColors.red, fontSize: 12.5)),
        ],
      ],
    );
  }

  Widget _buildResult(GuestShareBatchResp res) {
    final allUrls = res.items
        .map((e) => widget.appState.api.absoluteUrl(e.url))
        .join('\n');
    final directGuestUrl = (res.keyCode != null && res.keyCode!.isNotEmpty)
        ? '${widget.appState.api.baseUrl}/guest?key=${groupGuestCode(res.keyCode!)}'
        : null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '成功分享 ${res.items.length} 个文件',
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
        if (res.skippedTooLarge.isNotEmpty || res.skippedUnsupported.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              [
                if (res.skippedTooLarge.isNotEmpty)
                  '跳过 ${res.skippedTooLarge.length} 个超 50MB 文件',
                if (res.skippedUnsupported.isNotEmpty)
                  '跳过 ${res.skippedUnsupported.length} 项不支持',
              ].join('；'),
              style: const TextStyle(fontSize: 12, color: YukiColors.red),
            ),
          ),
        if (res.items.isNotEmpty) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              const Text('剩余有效期：',
                  style: TextStyle(fontSize: 12.5, color: YukiColors.muted)),
              CountdownText(expiresAt: res.items.first.expiresAt),
            ],
          ),
        ],
        if (res.keyCode != null && res.keyCode!.isNotEmpty) ...[
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: YukiColors.red.withValues(alpha: 0.07),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: YukiColors.red.withValues(alpha: 0.3)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  res.keyNote != null && res.keyNote!.isNotEmpty
                      ? '已绑定密钥：${res.keyNote}'
                      : '已绑定临时密钥',
                  style:
                      const TextStyle(fontSize: 12, color: YukiColors.muted),
                ),
                const SizedBox(height: 4),
                SelectableText(
                  groupGuestCode(res.keyCode!),
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1.5,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () {
                        Clipboard.setData(
                          ClipboardData(text: groupGuestCode(res.keyCode!)),
                        );
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('访客密钥已复制')),
                        );
                      },
                      icon: const Icon(Icons.key_rounded, size: 15),
                      label: const Text('复制密钥'),
                    ),
                    if (directGuestUrl != null)
                      OutlinedButton.icon(
                        onPressed: () {
                          Clipboard.setData(ClipboardData(text: directGuestUrl));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('免输密直达链接已复制')),
                          );
                        },
                        icon: const Icon(Icons.link_rounded, size: 15),
                        label: const Text('复制直达链接'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
        if (allUrls.isNotEmpty) ...[
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: YukiColors.paper,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: YukiColors.softer),
            ),
            child: SelectableText(
              allUrls,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5),
            ),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: allUrls));
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('访客下载链接已复制')),
              );
            },
            icon: const Icon(Icons.copy_rounded, size: 15),
            label: Text(res.items.length > 1 ? '复制全部直链' : '复制直链'),
          ),
        ],
      ],
    );
  }
}

class _TextPreviewScreen extends StatefulWidget {
  final AppState appState;
  final String logicalPath;
  final String title;

  const _TextPreviewScreen({
    required this.appState,
    required this.logicalPath,
    required this.title,
  });

  @override
  State<_TextPreviewScreen> createState() => _TextPreviewScreenState();
}

class _TextPreviewScreenState extends State<_TextPreviewScreen> {
  String? _content;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final txt = await widget.appState.api.previewText(widget.logicalPath);
      if (mounted) setState(() => _content = txt);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: _error != null
          ? Center(child: Text(_error!, style: const TextStyle(color: YukiColors.red)))
          : _content == null
              ? const Center(child: CircularProgressIndicator(color: YukiColors.red))
              : SingleChildScrollView(
                  padding: const EdgeInsets.all(14),
                  child: SelectableText(
                    _content!,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12.5,
                      height: 1.5,
                    ),
                  ),
                ),
    );
  }
}
