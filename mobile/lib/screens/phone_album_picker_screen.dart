import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart';

import '../models/models.dart';
import '../services/upload_planner.dart';
import '../theme.dart';

class PickedMediaResult {
  final List<LocalUploadItem> items;
  final String? folderName;
  final bool asWholeFolder;

  const PickedMediaResult({
    required this.items,
    this.folderName,
    this.asWholeFolder = false,
  });
}

/// 打开原生手机相册浏览器（支持按相册文件夹多选图片或整本相册上传；Linux 桌面自动回退目录/文件选择器）。
Future<PickedMediaResult?> pickFromPhoneGallery(
  BuildContext context, {
  bool imagesOnly = true,
}) async {
  if (!Platform.isAndroid && !Platform.isIOS) {
    final res = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      type: imagesOnly ? FileType.image : FileType.any,
    );
    if (res == null || res.files.isEmpty) return null;
    final items = <LocalUploadItem>[];
    for (final f in res.files) {
      if (f.path == null) continue;
      items.add(LocalUploadItem(
        localPath: f.path!,
        name: f.name,
        size: f.size,
      ));
    }
    return PickedMediaResult(items: items);
  }

  return Navigator.of(context).push<PickedMediaResult>(
    MaterialPageRoute(
      builder: (_) => PhoneAlbumPickerScreen(imagesOnly: imagesOnly),
    ),
  );
}

/// 选择本地文件夹（Android 上从手机相册文件夹列表选，或直接用系统目录选择器）。
Future<PickedMediaResult?> pickLocalFolderForUpload(
  BuildContext context, {
  bool imagesOnly = false,
}) async {
  final dirPath = await FilePicker.platform.getDirectoryPath(
    dialogTitle: '选择要上传的本地文件夹',
  );
  if (dirPath == null || dirPath.isEmpty) return null;
  final items = await scanLocalDirectory(dirPath);
  if (items.isEmpty) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('所选文件夹为空')),
      );
    }
    return null;
  }
  return PickedMediaResult(
    items: items,
    folderName: p.basename(dirPath),
    asWholeFolder: true,
  );
}

class PhoneAlbumPickerScreen extends StatefulWidget {
  final bool imagesOnly;
  final bool embedded;
  final void Function(PickedMediaResult result)? onPicked;

  const PhoneAlbumPickerScreen({
    super.key,
    this.imagesOnly = true,
    this.embedded = false,
    this.onPicked,
  });

  @override
  State<PhoneAlbumPickerScreen> createState() => _PhoneAlbumPickerScreenState();
}

class _PhoneAlbumPickerScreenState extends State<PhoneAlbumPickerScreen> {
  bool _loading = true;
  bool _permissionDenied = false;
  List<AssetPathEntity> _albums = [];
  final Map<String, int> _counts = {};
  final Map<String, Uint8List?> _covers = {};

  AssetPathEntity? _activeAlbum;
  List<AssetEntity> _assets = [];
  bool _loadingAssets = false;
  bool _hasMore = false;
  int _page = 0;
  final Set<String> _selectedIds = {};
  bool _exporting = false;

  @override
  void initState() {
    super.initState();
    _loadAlbums();
  }

  Future<void> _loadAlbums() async {
    if (!Platform.isAndroid && !Platform.isIOS) {
      setState(() => _loading = false);
      return;
    }
    setState(() {
      _loading = true;
      _permissionDenied = false;
    });
    final ps = await PhotoManager.requestPermissionExtend();
    if (!ps.isAuth && !ps.hasAccess) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _permissionDenied = true;
      });
      return;
    }

    final paths = await PhotoManager.getAssetPathList(
      type: widget.imagesOnly ? RequestType.image : RequestType.common,
    );
    final counts = <String, int>{};
    final covers = <String, Uint8List?>{};
    for (final album in paths) {
      final count = await album.assetCountAsync;
      counts[album.id] = count;
      if (count > 0) {
        final first = await album.getAssetListRange(start: 0, end: 1);
        if (first.isNotEmpty) {
          covers[album.id] = await first.first.thumbnailDataWithSize(
            const ThumbnailSize.square(240),
          );
        }
      }
    }
    if (!mounted) return;
    setState(() {
      _albums = paths.where((a) => (counts[a.id] ?? 0) > 0).toList();
      _counts
        ..clear()
        ..addAll(counts);
      _covers
        ..clear()
        ..addAll(covers);
      _loading = false;
    });
  }

  Future<void> _openAlbum(AssetPathEntity album) async {
    setState(() {
      _activeAlbum = album;
      _assets = [];
      _selectedIds.clear();
      _page = 0;
      _hasMore = true;
    });
    await _loadMoreAssets();
  }

  Future<void> _loadMoreAssets() async {
    final album = _activeAlbum;
    if (album == null || _loadingAssets || !_hasMore) return;
    setState(() => _loadingAssets = true);
    const pageSize = 60;
    final list = await album.getAssetListPaged(page: _page, size: pageSize);
    if (!mounted) return;
    setState(() {
      _assets.addAll(list);
      _page++;
      _hasMore = list.length == pageSize;
      _loadingAssets = false;
    });
  }

  Future<void> _uploadWholeAlbum(AssetPathEntity album) async {
    setState(() => _exporting = true);
    try {
      final total = await album.assetCountAsync;
      final allAssets = await album.getAssetListRange(start: 0, end: total);
      final items = await _exportAssets(allAssets, folderName: album.name);
      if (!mounted) return;
      _finish(PickedMediaResult(
        items: items,
        folderName: album.name,
        asWholeFolder: true,
      ));
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _confirmSelection({required bool keepAlbumFolder}) async {
    if (_selectedIds.isEmpty) return;
    setState(() => _exporting = true);
    try {
      final chosen = _assets.where((a) => _selectedIds.contains(a.id)).toList();
      final folder = keepAlbumFolder ? _activeAlbum?.name : null;
      final items = await _exportAssets(chosen, folderName: folder);
      if (!mounted) return;
      _finish(PickedMediaResult(
        items: items,
        folderName: folder,
        asWholeFolder: keepAlbumFolder,
      ));
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<List<LocalUploadItem>> _exportAssets(
    List<AssetEntity> assets, {
    String? folderName,
  }) async {
    final out = <LocalUploadItem>[];
    final safeFolder = folderName?.replaceAll('/', '_').replaceAll('\\', '_').trim() ?? '';
    for (final a in assets) {
      final file = await a.originFile;
      if (file == null || !await file.exists()) continue;
      final stat = await file.stat();
      final rawTitle = (a.title ?? '').trim();
      final diskExt = p.extension(file.path);
      String name;
      if (rawTitle.isNotEmpty) {
        name = (rawTitle.contains('.') || diskExt.isEmpty) ? rawTitle : '$rawTitle$diskExt';
      } else {
        name = p.basename(file.path);
      }
      out.add(LocalUploadItem(
        localPath: file.path,
        name: name,
        relDir: safeFolder,
        rootFolder: safeFolder,
        size: stat.size,
      ));
    }
    return out;
  }

  void _finish(PickedMediaResult res) {
    if (widget.onPicked != null) {
      widget.onPicked!(res);
      setState(() => _selectedIds.clear());
    } else {
      Navigator.of(context).pop(res);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isAndroid && !Platform.isIOS) {
      return _buildDesktopFallback();
    }

    if (_activeAlbum != null) {
      return _buildAssetGrid(_activeAlbum!);
    }
    return _buildAlbumList();
  }

  Widget _buildDesktopFallback() {
    final content = Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.photo_library_outlined, size: 48, color: YukiColors.muted),
            const SizedBox(height: 12),
            const Text(
              '当前在桌面环境运行，可直接选择本地图片或整个文件夹上传',
              textAlign: TextAlign.center,
              style: TextStyle(color: YukiColors.muted),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: () async {
                    final res = await FilePicker.platform.pickFiles(
                      allowMultiple: true,
                      type: widget.imagesOnly ? FileType.image : FileType.any,
                    );
                    if (res == null || res.files.isEmpty) return;
                    final items = res.files
                        .where((f) => f.path != null)
                        .map((f) => LocalUploadItem(
                              localPath: f.path!,
                              name: f.name,
                              size: f.size,
                            ))
                        .toList();
                    if (items.isNotEmpty) {
                      _finish(PickedMediaResult(items: items));
                    }
                  },
                  icon: const Icon(Icons.photo_outlined),
                  label: const Text('选择图片'),
                ),
                OutlinedButton.icon(
                  onPressed: () async {
                    final picked = await pickLocalFolderForUpload(context);
                    if (picked != null) _finish(picked);
                  },
                  icon: const Icon(Icons.drive_folder_upload_outlined),
                  label: const Text('选择文件夹'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    if (widget.embedded) return content;
    return Scaffold(
      appBar: AppBar(title: const Text('选择图片或文件夹')),
      body: content,
    );
  }

  Widget _buildAlbumList() {
    Widget body;
    if (_loading) {
      body = const Center(child: CircularProgressIndicator(color: YukiColors.red));
    } else if (_permissionDenied) {
      body = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.lock_outline, size: 44, color: YukiColors.muted),
              const SizedBox(height: 12),
              const Text('需要相册权限以浏览并批量上传手机图片', textAlign: TextAlign.center),
              const SizedBox(height: 14),
              FilledButton(
                onPressed: PhotoManager.openSetting,
                child: const Text('前往系统设置授权'),
              ),
              TextButton(
                onPressed: _loadAlbums,
                child: const Text('重新检查'),
              ),
            ],
          ),
        ),
      );
    } else if (_albums.isEmpty) {
      body = const Center(
        child: Text('未在手机中找到图片相册', style: TextStyle(color: YukiColors.muted)),
      );
    } else {
      body = RefreshIndicator(
        onRefresh: _loadAlbums,
        child: ListView.separated(
          padding: const EdgeInsets.all(12),
          itemCount: _albums.length,
          separatorBuilder: (ctx, idx) => const SizedBox(height: 10),
          itemBuilder: (_, i) {
            final album = _albums[i];
            final cover = _covers[album.id];
            final count = _counts[album.id] ?? 0;
            return Card(
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: _exporting ? null : () => _openAlbum(album),
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: Container(
                          width: 60,
                          height: 60,
                          color: YukiColors.softer,
                          child: cover != null
                              ? Image.memory(cover, fit: BoxFit.cover)
                              : const Icon(Icons.photo, color: YukiColors.muted),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              album.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '$count 张',
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                                color: YukiColors.muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      OutlinedButton.icon(
                        onPressed: _exporting ? null : () => _uploadWholeAlbum(album),
                        icon: const Icon(Icons.drive_folder_upload_outlined, size: 16),
                        label: const Text('整册传'),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      );
    }

    if (widget.embedded) {
      return Stack(
        children: [
          body,
          if (_exporting) _buildExportingOverlay(),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('选择手机相册')),
      body: Stack(
        children: [
          body,
          if (_exporting) _buildExportingOverlay(),
        ],
      ),
    );
  }

  Widget _buildAssetGrid(AssetPathEntity album) {
    final allLoadedSelected =
        _assets.isNotEmpty && _selectedIds.length == _assets.length;
    final gridAndFooter = Column(
      children: [
        if (widget.embedded)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: const BoxDecoration(
              color: YukiColors.paperRaised,
              border: Border(bottom: BorderSide(color: YukiColors.soft)),
            ),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: () => setState(() {
                    _activeAlbum = null;
                    _selectedIds.clear();
                  }),
                ),
                Expanded(
                  child: Text(
                    '${album.name}（已选 ${_selectedIds.length}）',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                  ),
                ),
                TextButton(
                  onPressed: () {
                    setState(() {
                      if (allLoadedSelected) {
                        _selectedIds.clear();
                      } else {
                        _selectedIds.addAll(_assets.map((e) => e.id));
                      }
                    });
                  },
                  child: Text(allLoadedSelected ? '取消全选' : '全选'),
                ),
              ],
            ),
          ),
        Expanded(
          child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n.metrics.pixels >= n.metrics.maxScrollExtent - 300) {
                _loadMoreAssets();
              }
              return false;
            },
            child: GridView.builder(
              padding: const EdgeInsets.all(6),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                mainAxisSpacing: 4,
                crossAxisSpacing: 4,
              ),
              itemCount: _assets.length,
              itemBuilder: (ctx, i) {
                final asset = _assets[i];
                final selected = _selectedIds.contains(asset.id);
                return _AssetThumbTile(
                  key: ValueKey(asset.id),
                  asset: asset,
                  selected: selected,
                  onTap: () {
                    setState(() {
                      if (selected) {
                        _selectedIds.remove(asset.id);
                      } else {
                        _selectedIds.add(asset.id);
                      }
                    });
                  },
                );
              },
            ),
          ),
        ),
        if (_selectedIds.isNotEmpty)
          SafeArea(
            top: false,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: const BoxDecoration(
                color: YukiColors.paperRaised,
                border: Border(top: BorderSide(color: YukiColors.soft)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _exporting
                          ? null
                          : () => _confirmSelection(keepAlbumFolder: false),
                      child: Text(
                        '直接上传 (${_selectedIds.length})',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      onPressed: _exporting
                          ? null
                          : () => _confirmSelection(keepAlbumFolder: true),
                      child: Text(
                        '建「${album.name}」上传',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );

    final wrapped = PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _activeAlbum != null) {
          setState(() {
            _activeAlbum = null;
            _selectedIds.clear();
          });
        }
      },
      child: widget.embedded
          ? Stack(
              children: [
                gridAndFooter,
                if (_exporting) _buildExportingOverlay(),
              ],
            )
          : Scaffold(
              appBar: AppBar(
                leading: IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: () => setState(() {
                    _activeAlbum = null;
                    _selectedIds.clear();
                  }),
                ),
                title: Text(
                  '${album.name}（${_selectedIds.length}）',
                  overflow: TextOverflow.ellipsis,
                ),
                actions: [
                  TextButton(
                    onPressed: () {
                      setState(() {
                        if (allLoadedSelected) {
                          _selectedIds.clear();
                        } else {
                          _selectedIds.addAll(_assets.map((e) => e.id));
                        }
                      });
                    },
                    child: Text(allLoadedSelected ? '取消全选' : '全选'),
                  ),
                ],
              ),
              body: Stack(
                children: [
                  gridAndFooter,
                  if (_exporting) _buildExportingOverlay(),
                ],
              ),
            ),
    );
    return wrapped;
  }

  Widget _buildExportingOverlay() => Container(
        color: Colors.black38,
        child: const Center(
          child: Card(
            child: Padding(
              padding: EdgeInsets.all(20),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(color: YukiColors.red),
                  SizedBox(width: 14),
                  Text('正在读取原图…'),
                ],
              ),
            ),
          ),
        ),
      );
}

class _AssetThumbTile extends StatefulWidget {
  final AssetEntity asset;
  final bool selected;
  final VoidCallback onTap;

  const _AssetThumbTile({
    super.key,
    required this.asset,
    required this.selected,
    required this.onTap,
  });

  @override
  State<_AssetThumbTile> createState() => _AssetThumbTileState();
}

class _AssetThumbTileState extends State<_AssetThumbTile> {
  Future<Uint8List?>? _thumbFuture;

  @override
  void initState() {
    super.initState();
    _thumbFuture = widget.asset.thumbnailDataWithSize(const ThumbnailSize.square(240));
  }

  @override
  void didUpdateWidget(covariant _AssetThumbTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.id != widget.asset.id) {
      _thumbFuture = widget.asset.thumbnailDataWithSize(const ThumbnailSize.square(240));
    }
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      child: Stack(
        fit: StackFit.expand,
        children: [
          FutureBuilder<Uint8List?>(
            future: _thumbFuture,
            builder: (_, snap) {
              final data = snap.data;
              if (data == null) {
                return Container(color: YukiColors.softer);
              }
              return Image.memory(data, fit: BoxFit.cover);
            },
          ),
          if (widget.selected)
            Container(
              decoration: BoxDecoration(
                color: YukiColors.red.withValues(alpha: 0.22),
                border: Border.all(color: YukiColors.red, width: 2.5),
              ),
            ),
          Positioned(
            top: 5,
            right: 5,
            child: Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: widget.selected ? YukiColors.red : Colors.black38,
                border: Border.all(color: Colors.white, width: 1.5),
              ),
              child: widget.selected
                  ? const Icon(Icons.check, size: 14, color: Colors.white)
                  : null,
            ),
          ),
        ],
      ),
    );
  }
}
