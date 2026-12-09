import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import '../services/app_state.dart';
import '../services/format.dart';
import '../services/upload_planner.dart';
import '../theme.dart';
import '../widgets/upload_queue_sheet.dart';
import 'login_screen.dart';
import 'phone_album_picker_screen.dart';
import 'settings_screen.dart';

class PhotosScreen extends StatefulWidget {
  final AppState appState;

  const PhotosScreen({super.key, required this.appState});

  @override
  State<PhotosScreen> createState() => _PhotosScreenState();
}

class _PhotosScreenState extends State<PhotosScreen> {
  List<AlbumView> _albums = [];
  List<TagView> _tags = [];
  String _activeTag = '';
  AlbumView? _activeAlbum;

  final List<ImageView> _images = [];
  int _total = 0;
  int _page = 0;
  int _wallReqSeq = 0;
  bool _loadingAlbums = false;
  bool _loadingWall = false;
  String? _error;

  String? _lastUserId;
  String _lastBaseUrl = '';
  int _lastPhotosRev = 0;

  bool get _showWall => _activeAlbum != null || _activeTag.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _lastUserId = widget.appState.user?.id;
    _lastBaseUrl = widget.appState.api.baseUrl;
    _lastPhotosRev = widget.appState.photosRevision;
    widget.appState.addListener(_onAppStateChanged);
    if (widget.appState.hasServerUrl) {
      _refreshMeta();
    }
  }

  @override
  void dispose() {
    widget.appState.removeListener(_onAppStateChanged);
    super.dispose();
  }

  void _onAppStateChanged() {
    final uid = widget.appState.user?.id;
    final baseUrl = widget.appState.api.baseUrl;
    final rev = widget.appState.photosRevision;
    final baseChanged = baseUrl != _lastBaseUrl;
    final revChanged = rev != _lastPhotosRev;
    final userChanged = uid != _lastUserId;
    _lastUserId = uid;
    _lastBaseUrl = baseUrl;
    _lastPhotosRev = rev;

    if (baseChanged) {
      setState(() {
        _activeAlbum = null;
        _activeTag = '';
        _images.clear();
        _albums = [];
        _tags = [];
        _error = null;
      });
      if (widget.appState.hasServerUrl) {
        _refreshMeta();
      }
      return;
    }
    if ((revChanged || userChanged) && widget.appState.hasServerUrl) {
      _refreshMeta();
      if (_showWall) _resetWall();
    }
  }

  Future<void> _refreshMeta() async {
    if (!widget.appState.hasServerUrl) return;
    setState(() {
      _loadingAlbums = true;
      _error = null;
    });
    try {
      final results = await Future.wait([
        widget.appState.api.listAlbums(),
        widget.appState.api.listTags(),
      ]);
      if (!mounted) return;
      final albums = results[0] as List<AlbumView>;
      final tags = results[1] as List<TagView>;
      setState(() {
        _albums = albums;
        _tags = tags;
        if (_activeAlbum != null) {
          final updated = albums.where((a) => a.id == _activeAlbum!.id);
          if (updated.isNotEmpty) {
            _activeAlbum = updated.first;
          }
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loadingAlbums = false);
    }
  }

  Future<void> _resetWall() async {
    _wallReqSeq++;
    setState(() {
      _images.clear();
      _page = 0;
      _total = 0;
      _error = null;
      _loadingWall = false;
    });
    await _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loadingWall) return;
    final seq = ++_wallReqSeq;
    setState(() {
      _loadingWall = true;
      _error = null;
    });
    try {
      final data = await widget.appState.api.listImages(
        albumId: _activeAlbum?.id,
        tag: _activeTag.isEmpty ? null : _activeTag,
        page: _page + 1,
        perPage: 45,
      );
      if (!mounted || seq != _wallReqSeq) return;
      setState(() {
        _images.addAll(data.items);
        _total = data.total;
        _page = data.page;
      });
    } catch (e) {
      if (!mounted || seq != _wallReqSeq) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted && seq == _wallReqSeq) {
        setState(() => _loadingWall = false);
      }
    }
  }

  Future<List<ImageView>> _loadMoreForLightbox() async {
    if (_images.length >= _total) return List<ImageView>.from(_images);
    await _loadMore();
    return List<ImageView>.from(_images);
  }

  void _openAlbum(AlbumView album) {
    setState(() => _activeAlbum = album);
    _resetWall();
  }

  void _backToAlbums() {
    setState(() {
      _activeAlbum = null;
      _activeTag = '';
    });
    _refreshMeta();
  }

  void _toggleTag(String name) {
    setState(() {
      _activeTag = _activeTag == name ? '' : name;
    });
    if (_showWall) {
      _resetWall();
    }
  }

  Future<void> _createAlbumDialog() async {
    final ctrl = TextEditingController();
    String? inlineErr;
    final created = await showDialog<AlbumView>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setDlg) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: const Row(
            children: [
              Icon(Icons.create_new_folder_outlined, color: YukiColors.red, size: 21),
              SizedBox(width: 8),
              Text('新建相册', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            ],
          ),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: InputDecoration(
              hintText: '输入相册名称（如：2026 旅行）',
              errorText: inlineErr,
            ),
            onChanged: (_) {
              if (inlineErr != null) setDlg(() => inlineErr = null);
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(null),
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
                  final album = await widget.appState.api.createAlbum(name);
                  if (ctx.mounted) Navigator.of(ctx).pop(album);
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
    if (created == null || !mounted) return;
    await _refreshMeta();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已创建相册「${created.name}」'),
        action: SnackBarAction(
          label: '进入上传',
          textColor: YukiColors.red,
          onPressed: () => _openAlbum(created),
        ),
      ),
    );
  }

  Future<void> _deleteAlbum(AlbumView album) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: YukiColors.paperRaised,
        title: const Text('删除空相册'),
        content: Text('确定删除相册「${album.name}」吗？'),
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
    try {
      await widget.appState.api.deleteAlbum(album.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('相册已删除')),
      );
      _refreshMeta();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('删除失败：$e')),
      );
    }
  }

  /// 在具体相册（或标签视图）内弹出上传菜单：
  /// - 移动端：手机相册选图/整本相册 + 上传本地文件夹（2 项，零重复）
  /// - 桌面端：选择图片文件 + 上传本地文件夹（2 项，零重复）
  Future<void> _openAlbumUploadMenu() async {
    final targetName = _activeAlbum != null ? '「${_activeAlbum!.name}」' : '图床';
    final isMobile = Platform.isAndroid || Platform.isIOS;
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: YukiColors.paperRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 8, 18, 6),
                child: Row(
                  children: [
                    const Icon(Icons.add_photo_alternate_outlined,
                        size: 19, color: YukiColors.red),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '上传图片到 $targetName',
                        style: const TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w800),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(),
              if (isMobile)
                ListTile(
                  leading: const Icon(Icons.photo_library_outlined, color: YukiColors.red),
                  title: const Text('从手机相册选图 / 整本相册'),
                  subtitle: const Text('可多选图片，或按手机相册新建同名云端相册'),
                  onTap: () => Navigator.of(ctx).pop('phone'),
                )
              else
                ListTile(
                  leading: const Icon(Icons.image_outlined, color: YukiColors.red),
                  title: const Text('选择图片文件（支持多选）'),
                  subtitle: const Text('支持 jpg / png / gif / webp / avif'),
                  onTap: () => Navigator.of(ctx).pop('files'),
                ),
              ListTile(
                leading: const Icon(Icons.drive_folder_upload_outlined, color: YukiColors.ink),
                title: const Text('上传本地文件夹'),
                subtitle: const Text('递归扫描文件夹内图片，重名或已存在自动提醒'),
                onTap: () => Navigator.of(ctx).pop('folder'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || choice == null) return;

    PickedMediaResult? picked;
    if (choice == 'phone') {
      picked = await pickFromPhoneGallery(context, imagesOnly: true);
    } else if (choice == 'folder') {
      picked = await pickLocalFolderForUpload(context, imagesOnly: true);
    } else if (choice == 'files') {
      final res = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        type: FileType.image,
      );
      if (res != null && res.files.isNotEmpty) {
        final items = res.files
            .where((f) => f.path != null)
            .map((f) => LocalUploadItem(
                  localPath: f.path!,
                  name: f.name,
                  size: f.size,
                ))
            .toList();
        if (items.isNotEmpty) {
          picked = PickedMediaResult(items: items);
        }
      }
    }
    if (!mounted || picked == null || picked.items.isEmpty) return;

    await _configureAndUpload(picked);
  }

  Future<void> _configureAndUpload(PickedMediaResult picked) async {
    final hasFolder = picked.asWholeFolder &&
        picked.folderName != null &&
        picked.folderName!.isNotEmpty;
    var mode = (_activeAlbum == null && hasFolder) ? 'folder' : 'existing';
    // 修复 P0-07：默认相册在 Dropdown 中以 '' 代表，绝不可把 defaultAlbum.id 赋给 initialValue
    var selectedAlbumId =
        (_activeAlbum != null && !_activeAlbum!.isDefault) ? _activeAlbum!.id : '';
    final newAlbumCtrl = TextEditingController();
    final tagsCtrl = TextEditingController(
      text: _activeTag.isNotEmpty ? _activeTag : '',
    );
    final customAlbums = _albums.where((a) => !a.isDefault).toList();
    if (selectedAlbumId.isNotEmpty &&
        !customAlbums.any((a) => a.id == selectedAlbumId)) {
      selectedAlbumId = '';
    }
    String? inlineErr;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setDlg) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: Text(
            '上传 ${picked.items.length} 张图片',
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ChoiceChip(
                      label: const Text('上传到当前/已有相册'),
                      selected: mode == 'existing',
                      onSelected: (_) => setDlg(() {
                        mode = 'existing';
                        inlineErr = null;
                      }),
                    ),
                    if (hasFolder)
                      ChoiceChip(
                        label: Text('建同名相册「${picked.folderName}」'),
                        selected: mode == 'folder',
                        onSelected: (_) => setDlg(() {
                          mode = 'folder';
                          inlineErr = null;
                        }),
                      ),
                    ChoiceChip(
                      label: const Text('新建其他相册'),
                      selected: mode == 'new',
                      onSelected: (_) => setDlg(() {
                        mode = 'new';
                        inlineErr = null;
                      }),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (mode == 'existing')
                  DropdownButtonFormField<String>(
                    initialValue: selectedAlbumId,
                    decoration: const InputDecoration(labelText: '目标相册'),
                    items: [
                      const DropdownMenuItem(value: '', child: Text('默认相册')),
                      ...customAlbums.map((a) => DropdownMenuItem(
                            value: a.id,
                            child: Text(a.name, overflow: TextOverflow.ellipsis),
                          )),
                    ],
                    onChanged: (v) => setDlg(() => selectedAlbumId = v ?? ''),
                  )
                else if (mode == 'new')
                  TextField(
                    controller: newAlbumCtrl,
                    decoration: InputDecoration(
                      labelText: '新相册名称',
                      hintText: '输入相册名',
                      errorText: inlineErr,
                    ),
                    onChanged: (_) {
                      if (inlineErr != null) setDlg(() => inlineErr = null);
                    },
                  )
                else
                  Text(
                    '将自动创建同名相册「${picked.folderName}」（如云端已存在会弹窗要求手动改名）',
                    style: const TextStyle(fontSize: 12.5, color: YukiColors.muted),
                  ),
                const SizedBox(height: 12),
                TextField(
                  controller: tagsCtrl,
                  decoration: const InputDecoration(
                    labelText: '标签（逗号分隔，可空）',
                    hintText: '风景, 旅行',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                if (mode == 'new') {
                  final err = validateFolderName(newAlbumCtrl.text.trim());
                  if (err != null) {
                    setDlg(() => inlineErr = err);
                    return;
                  }
                }
                Navigator.of(ctx).pop(true);
              },
              child: const Text('检查并上传'),
            ),
          ],
        ),
      ),
    );

    final newName = newAlbumCtrl.text.trim();
    final tags = tagsCtrl.text
        .split(RegExp(r'[,，]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    newAlbumCtrl.dispose();
    tagsCtrl.dispose();

    if (ok != true || !mounted) return;
    try {
      final summary = await UploadPlanner.uploadToGallery(
        context: context,
        appState: widget.appState,
        rawItems: picked.items,
        createAlbumFromFolder: mode == 'folder',
        existingAlbumId:
            mode == 'existing' && selectedAlbumId.isNotEmpty ? selectedAlbumId : null,
        newAlbumName: mode == 'new' ? newName : null,
        tags: tags,
      );
      if (!mounted || summary == null) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('传图完成：${summary.describe()}')),
      );
      await _refreshMeta();
      if (_showWall) await _resetWall();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('传图失败：$e')),
      );
    }
  }

  void _openLightbox(int index) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (ctx) => _PhotoLightboxScreen(
          appState: widget.appState,
          images: List<ImageView>.from(_images),
          total: _total,
          initialIndex: index,
          onLoadMore: _loadMoreForLightbox,
          onChanged: () {
            _refreshMeta();
            if (_showWall) _resetWall();
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, child) {
        final loggedIn = widget.appState.isLoggedIn;
        final isAlbumListMode = !widget.appState.albumsCardMode;
        final isWallListMode = widget.appState.wallListMode;

        return PopScope(
          canPop: !_showWall,
          onPopInvokedWithResult: (didPop, result) {
            if (!didPop && _showWall) {
              _backToAlbums();
            }
          },
          child: Scaffold(
            appBar: AppBar(
              leading: _showWall
                  ? IconButton(
                      icon: const Icon(Icons.arrow_back_rounded),
                      onPressed: _backToAlbums,
                    )
                  : null,
              title: _showWall
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _activeAlbum != null ? _activeAlbum!.name : '#$_activeTag',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                        ),
                        Text(
                          '共 $_total 张图片',
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            color: YukiColors.muted,
                          ),
                        ),
                      ],
                    )
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: Image.asset(
                            'assets/favicon.jpg',
                            width: 26,
                            height: 26,
                            fit: BoxFit.cover,
                          ),
                        ),
                        const SizedBox(width: 9),
                        const Text('公开图床'),
                      ],
                    ),
              actions: [
                // 布局切换（卡片 / 列表）
                if (_showWall)
                  YukiHeaderAction(
                    icon: isWallListMode
                        ? Icons.grid_view_rounded
                        : Icons.view_list_rounded,
                    tooltip: isWallListMode ? '切换画廊网格' : '切换列表模式',
                    onPressed: () => widget.appState.setWallListMode(!isWallListMode),
                  )
                else
                  YukiHeaderAction(
                    icon: isAlbumListMode
                        ? Icons.grid_view_rounded
                        : Icons.view_list_rounded,
                    tooltip: isAlbumListMode ? '切换卡片模式' : '切换列表模式',
                    onPressed: () => widget.appState.setAlbumsCardMode(isAlbumListMode),
                  ),
                // 上传队列（独立监听 uploadTick，不触发图床全页重建）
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
                  onPressed: () {
                    _refreshMeta();
                    if (_showWall) _resetWall();
                  },
                ),
                const SizedBox(width: 4),
              ],
            ),
            // 图床首页按钮 = 新建相册；进入具体相册后按钮 = 上传图片（支持文件夹）
            floatingActionButton: loggedIn
                ? (_showWall
                    ? FloatingActionButton.extended(
                        heroTag: 'photos_upload_fab',
                        onPressed: _openAlbumUploadMenu,
                        backgroundColor: YukiColors.ink,
                        foregroundColor: YukiColors.paper,
                        icon: const Icon(Icons.add_photo_alternate_outlined),
                        label: const Text('上传图片'),
                      )
                    : FloatingActionButton.extended(
                        heroTag: 'photos_new_album_fab',
                        onPressed: _createAlbumDialog,
                        backgroundColor: YukiColors.ink,
                        foregroundColor: YukiColors.paper,
                        icon: const Icon(Icons.create_new_folder_outlined),
                        label: const Text('新建相册'),
                      ))
                : null,
            body: Column(
              children: [
                if (_tags.isNotEmpty)
                  Container(
                    height: 48,
                    decoration: const BoxDecoration(
                      color: YukiColors.paper,
                      border: Border(bottom: BorderSide(color: YukiColors.softer)),
                    ),
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            label: const Text('全部'),
                            selected: _activeTag.isEmpty,
                            onSelected: (_) {
                              if (_activeTag.isEmpty) return;
                              setState(() => _activeTag = '');
                              if (_activeAlbum != null) _resetWall();
                            },
                          ),
                        ),
                        for (final t in _tags)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ChoiceChip(
                              label: Text('#${t.name} · ${t.count}'),
                              selected: _activeTag == t.name,
                              onSelected: (_) => _toggleTag(t.name),
                            ),
                          ),
                      ],
                    ),
                  ),
                Expanded(
                  child: _showWall
                      ? _buildPhotoWall(isWallListMode)
                      : _buildAlbumsView(loggedIn, widget.appState.albumsCardMode),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildAlbumsView(bool loggedIn, bool cardMode) {
    if (!widget.appState.hasServerUrl) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(22),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ClipOval(
                      child: Image.asset(
                        'assets/favicon.jpg',
                        width: 56,
                        height: 56,
                        fit: BoxFit.cover,
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      '欢迎使用 YukiPan',
                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '请先配置你的 YukiPan 服务器地址，即可浏览公开图床、私有文件与访客空间。',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.5, color: YukiColors.muted),
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        FilledButton(
                          onPressed: () {
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (ctx) =>
                                    LoginScreen(appState: widget.appState),
                              ),
                            );
                          },
                          child: const Text('配置并登录'),
                        ),
                        OutlinedButton(
                          onPressed: () {
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (ctx) =>
                                    SettingsScreen(appState: widget.appState),
                              ),
                            );
                          },
                          child: const Text('仅配置服务器'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    if (_loadingAlbums && _albums.isEmpty) {
      return const Center(child: CircularProgressIndicator(color: YukiColors.red));
    }
    if (_error != null && _albums.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_error!, style: const TextStyle(color: YukiColors.red)),
              const SizedBox(height: 10),
              OutlinedButton(onPressed: _refreshMeta, child: const Text('重试')),
            ],
          ),
        ),
      );
    }
    if (_albums.isEmpty) {
      return RefreshIndicator(
        onRefresh: _refreshMeta,
        child: ListView(
          children: const [
            SizedBox(height: 120),
            Center(
              child: Text('还没有相册，点击右下角新建一个吧', style: TextStyle(color: YukiColors.muted)),
            ),
          ],
        ),
      );
    }

    if (!cardMode) {
      return RefreshIndicator(
        onRefresh: _refreshMeta,
        child: ListView.separated(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 96),
          itemCount: _albums.length,
          separatorBuilder: (ctx, idx) => const SizedBox(height: 10),
          itemBuilder: (ctx, i) {
            final a = _albums[i];
            return Card(
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => _openAlbum(a),
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          width: 60,
                          height: 60,
                          color: YukiColors.softer,
                          child: a.coverUrl != null
                              ? CachedNetworkImage(
                                  imageUrl: widget.appState.api.absoluteUrl(a.coverUrl!),
                                  memCacheWidth: 160,
                                  fit: BoxFit.cover,
                                  placeholder: (c, u) => Container(color: YukiColors.softer),
                                  errorWidget: (c, u, e) => const Icon(
                                    Icons.broken_image_outlined,
                                    color: YukiColors.muted,
                                  ),
                                )
                              : const Icon(Icons.photo_library_outlined,
                                  color: YukiColors.muted),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    a.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                if (a.isDefault) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: YukiColors.softer,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: const Text(
                                      '默认',
                                      style: TextStyle(
                                        fontSize: 10,
                                        color: YukiColors.muted,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '${a.imageCount} 张图片',
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                                color: YukiColors.muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (loggedIn && !a.isDefault && a.imageCount == 0)
                        IconButton(
                          icon: const Icon(Icons.delete_outline,
                              size: 19, color: YukiColors.red),
                          tooltip: '删除空相册',
                          onPressed: () => _deleteAlbum(a),
                        )
                      else
                        const Icon(Icons.chevron_right_rounded, color: YukiColors.muted),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _refreshMeta,
      child: GridView.builder(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 96),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          childAspectRatio: 0.94,
        ),
        itemCount: _albums.length,
        itemBuilder: (ctx, i) {
          final a = _albums[i];
          return Card(
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => _openAlbum(a),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Container(
                          color: YukiColors.softer,
                          child: a.coverUrl != null
                              ? CachedNetworkImage(
                                  imageUrl: widget.appState.api.absoluteUrl(a.coverUrl!),
                                  memCacheWidth: 480,
                                  fit: BoxFit.cover,
                                  placeholder: (c, u) => Container(color: YukiColors.softer),
                                  errorWidget: (c, u, e) => const Icon(
                                    Icons.broken_image_outlined,
                                    color: YukiColors.muted,
                                  ),
                                )
                              : const Icon(
                                  Icons.photo_library_outlined,
                                  size: 36,
                                  color: YukiColors.muted,
                                ),
                        ),
                        // 右下角张数胶囊（所有卡片高度完全一致）
                        Positioned(
                          right: 8,
                          bottom: 8,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                            decoration: BoxDecoration(
                              color: YukiColors.ink.withValues(alpha: 0.72),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '${a.imageCount} 张',
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 10.5,
                                color: YukiColors.paper,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                        // 空自定义相册右上角浮动删除按钮
                        if (loggedIn && !a.isDefault && a.imageCount == 0)
                          Positioned(
                            top: 6,
                            right: 6,
                            child: Material(
                              color: YukiColors.paperRaised.withValues(alpha: 0.9),
                              shape: const CircleBorder(),
                              child: InkWell(
                                customBorder: const CircleBorder(),
                                onTap: () => _deleteAlbum(a),
                                child: const Padding(
                                  padding: EdgeInsets.all(6),
                                  child: Icon(Icons.delete_outline,
                                      size: 16, color: YukiColors.red),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            a.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 14,
                            ),
                          ),
                        ),
                        if (a.isDefault)
                          const Icon(Icons.push_pin_outlined,
                              size: 14, color: YukiColors.muted),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildPhotoWall(bool listMode) {
    if (_loadingWall && _images.isEmpty) {
      return const Center(child: CircularProgressIndicator(color: YukiColors.red));
    }
    if (_error != null && _images.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error!, style: const TextStyle(color: YukiColors.red)),
            const SizedBox(height: 10),
            OutlinedButton(onPressed: _resetWall, child: const Text('重试')),
          ],
        ),
      );
    }
    if (_images.isEmpty) {
      return RefreshIndicator(
        onRefresh: _resetWall,
        child: ListView(
          children: const [
            SizedBox(height: 120),
            Center(
              child: Text(
                '这个相册还没有图片\n点击右下角「上传图片」添加',
                textAlign: TextAlign.center,
                style: TextStyle(color: YukiColors.muted),
              ),
            ),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _resetWall,
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n.metrics.pixels >= n.metrics.maxScrollExtent - 350 &&
              _images.length < _total &&
              !_loadingWall) {
            _loadMore();
          }
          return false;
        },
        child: listMode ? _buildPhotoList() : _buildPhotoGrid(),
      ),
    );
  }

  Widget _buildPhotoGrid() {
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 96),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 6,
        crossAxisSpacing: 6,
      ),
      itemCount: _images.length + (_images.length < _total ? 1 : 0),
      itemBuilder: (ctx, i) {
        if (i >= _images.length) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(12),
              child: CircularProgressIndicator(strokeWidth: 2, color: YukiColors.red),
            ),
          );
        }
        final img = _images[i];
        final thumb = img.thumbUrl ?? img.url;
        final full = widget.appState.api.absoluteUrl(img.url);
        return GestureDetector(
          onTap: () => _openLightbox(i),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Container(
              color: YukiColors.softer,
              child: CachedNetworkImage(
                imageUrl: widget.appState.api.absoluteUrl(thumb),
                memCacheWidth: 360,
                fit: BoxFit.cover,
                placeholder: (c, u) => Container(color: YukiColors.softer),
                errorWidget: (c, u, e) => CachedNetworkImage(
                  imageUrl: full,
                  memCacheWidth: 360,
                  fit: BoxFit.cover,
                  errorWidget: (c2, u2, e2) => const Icon(
                    Icons.broken_image_outlined,
                    color: YukiColors.muted,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildPhotoList() {
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 96),
      itemCount: _images.length + (_images.length < _total ? 1 : 0),
      separatorBuilder: (ctx, idx) => const SizedBox(height: 8),
      itemBuilder: (ctx, i) {
        if (i >= _images.length) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(14),
              child: CircularProgressIndicator(strokeWidth: 2, color: YukiColors.red),
            ),
          );
        }
        final img = _images[i];
        final thumb = img.thumbUrl ?? img.url;
        return Card(
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => _openLightbox(i),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Container(
                      width: 60,
                      height: 60,
                      color: YukiColors.softer,
                      child: CachedNetworkImage(
                        imageUrl: widget.appState.api.absoluteUrl(thumb),
                        memCacheWidth: 180,
                        fit: BoxFit.cover,
                        placeholder: (c, u) => Container(color: YukiColors.softer),
                        errorWidget: (c, u, e) => const Icon(
                          Icons.broken_image_outlined,
                          color: YukiColors.muted,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          img.origName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          '${fmtBytes(img.size)} · ${fmtTime(img.createdAt)}',
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11.5,
                            color: YukiColors.muted,
                          ),
                        ),
                        if (img.tags.isNotEmpty) ...[
                          const SizedBox(height: 5),
                          Wrap(
                            spacing: 5,
                            runSpacing: 4,
                            children: img.tags.take(4).map((t) {
                              return Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: YukiColors.paper,
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(color: YukiColors.soft),
                                ),
                                child: Text(
                                  '#$t',
                                  style: const TextStyle(
                                      fontSize: 10.5, color: YukiColors.ink),
                                ),
                              );
                            }).toList(),
                          ),
                        ],
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '复制链接',
                    icon: const Icon(Icons.copy_rounded, size: 18, color: YukiColors.muted),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(
                        text: widget.appState.api.absoluteUrl(img.url),
                      ));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('公开图片链接已复制')),
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _PhotoLightboxScreen extends StatefulWidget {
  final AppState appState;
  final List<ImageView> images;
  final int total;
  final int initialIndex;
  final Future<List<ImageView>> Function() onLoadMore;
  final VoidCallback onChanged;

  const _PhotoLightboxScreen({
    required this.appState,
    required this.images,
    required this.total,
    required this.initialIndex,
    required this.onLoadMore,
    required this.onChanged,
  });

  @override
  State<_PhotoLightboxScreen> createState() => _PhotoLightboxScreenState();
}

class _PhotoLightboxScreenState extends State<_PhotoLightboxScreen> {
  late final PageController _pageCtrl;
  late int _index;
  late List<ImageView> _items;
  bool _saving = false;
  bool _showChrome = true;
  bool _fetchingMore = false;

  @override
  void initState() {
    super.initState();
    _items = List<ImageView>.from(widget.images);
    _index = widget.initialIndex.clamp(0, _items.length - 1);
    _pageCtrl = PageController(initialPage: _index);
  }

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  ImageView get _current => _items[_index];

  Future<void> _maybeLoadMore(int pageIdx) async {
    if (_fetchingMore || _items.length >= widget.total) return;
    if (pageIdx >= _items.length - 3) {
      _fetchingMore = true;
      try {
        final next = await widget.onLoadMore();
        if (mounted && next.length > _items.length) {
          setState(() => _items = next);
        }
      } finally {
        _fetchingMore = false;
      }
    }
  }

  Future<void> _copyLink() async {
    final full = widget.appState.api.absoluteUrl(_current.url);
    await Clipboard.setData(ClipboardData(text: full));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('公开图片链接已复制')),
    );
  }

  Future<void> _downloadImage() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final dir = await getApplicationDocumentsDirectory();
      final saveDir = Directory(p.join(dir.path, 'YukiPanDownloads'));
      if (!await saveDir.exists()) await saveDir.create(recursive: true);
      final savePath = p.join(saveDir.path, _current.origName);
      await widget.appState.api.downloadUrlToFile(
        widget.appState.api.absoluteUrl(_current.url),
        savePath,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存到：$savePath')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('下载失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _editTags() async {
    final target = _current;
    final targetIdx = _index;
    final ctrl = TextEditingController(text: target.tags.join(', '));
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: YukiColors.paperRaised,
        title: const Text('编辑标签'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '逗号分隔；清空即移除全部标签',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    final raw = ctrl.text;
    ctrl.dispose();
    if (ok != true) return;
    final tags = raw
        .split(RegExp(r'[,，]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    try {
      final updated = await widget.appState.api.setImageTags(target.id, tags);
      if (!mounted) return;
      if (targetIdx < _items.length && _items[targetIdx].id == target.id) {
        setState(() {
          _items[targetIdx] = ImageView(
            id: target.id,
            url: target.url,
            thumbUrl: target.thumbUrl,
            origName: target.origName,
            sha256: target.sha256,
            size: target.size,
            albumId: target.albumId,
            albumName: target.albumName,
            tags: updated,
            createdAt: target.createdAt,
          );
        });
      }
      widget.onChanged();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('标签已更新')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('更新失败：$e')),
      );
    }
  }

  Future<void> _deleteImage() async {
    final target = _current;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: YukiColors.paperRaised,
        title: const Text('删除图片'),
        content: Text('从图床删除「${target.origName}」？公开链接会立即失效，私有存储里的同名文件不受影响。'),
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
    try {
      await widget.appState.api.deleteImage(target.id);
      widget.appState.refreshQuota();
      widget.onChanged();
      if (!mounted) return;
      final idx = _items.indexWhere((e) => e.id == target.id);
      if (idx >= 0) {
        _items.removeAt(idx);
      }
      if (_items.isEmpty) {
        Navigator.of(context).pop();
        return;
      }
      final nextIdx = _index.clamp(0, _items.length - 1);
      setState(() => _index = nextIdx);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _pageCtrl.hasClients) {
          _pageCtrl.jumpToPage(_index);
        }
      });
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('删除失败：$e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final loggedIn = widget.appState.isLoggedIn;
    final img = _current;

    return Scaffold(
      backgroundColor: const Color(0xFF0E0D0C),
      body: Stack(
        children: [
          PageView.builder(
            controller: _pageCtrl,
            itemCount: _items.length,
            onPageChanged: (i) {
              setState(() => _index = i);
              _maybeLoadMore(i);
            },
            itemBuilder: (ctx, i) {
              final item = _items[i];
              return GestureDetector(
                onTap: () => setState(() => _showChrome = !_showChrome),
                child: InteractiveViewer(
                  minScale: 0.9,
                  maxScale: 4.5,
                  child: Center(
                    child: CachedNetworkImage(
                      imageUrl: widget.appState.api.absoluteUrl(item.url),
                      fit: BoxFit.contain,
                      placeholder: (c, u) => const CircularProgressIndicator(
                        color: YukiColors.red,
                      ),
                      errorWidget: (c, u, e) => const Icon(
                        Icons.broken_image_outlined,
                        color: YukiColors.muted,
                        size: 48,
                      ),
                    ),
                  ),
                ),
              );
            },
          ),

          // 顶部半透明渐变工具栏
          AnimatedPositioned(
            duration: const Duration(milliseconds: 200),
            top: _showChrome ? 0 : -110,
            left: 0,
            right: 0,
            child: Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xCC0E0D0C), Color(0x000E0D0C)],
                ),
              ),
              child: SafeArea(
                bottom: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back_rounded, color: YukiColors.paper),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                      Text(
                        '${_index + 1} / ${_items.length}',
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 13,
                          color: YukiColors.paper,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        tooltip: '复制公开链接',
                        icon: const Icon(Icons.copy_rounded, color: YukiColors.paper),
                        onPressed: _copyLink,
                      ),
                      IconButton(
                        tooltip: '下载原图',
                        icon: _saving
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: YukiColors.paper,
                                ),
                              )
                            : const Icon(Icons.download_rounded, color: YukiColors.paper),
                        onPressed: _saving ? null : _downloadImage,
                      ),
                      if (loggedIn) ...[
                        IconButton(
                          tooltip: '编辑标签',
                          icon: const Icon(Icons.label_outline_rounded,
                              color: YukiColors.paper),
                          onPressed: _editTags,
                        ),
                        IconButton(
                          tooltip: '删除图片',
                          icon: const Icon(Icons.delete_outline_rounded,
                              color: Color(0xFFFF7A85)),
                          onPressed: _deleteImage,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),

          // 底部精修信息与半透明胶囊标签栏
          AnimatedPositioned(
            duration: const Duration(milliseconds: 200),
            bottom: _showChrome ? 0 : -180,
            left: 0,
            right: 0,
            child: Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: [Color(0xE00E0D0C), Color(0x990E0D0C), Color(0x000E0D0C)],
                ),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 22, 18, 14),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        img.origName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: YukiColors.paper,
                          fontWeight: FontWeight.w700,
                          fontSize: 14.5,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '${fmtBytes(img.size)} · ${fmtTime(img.createdAt)} · ${img.albumName}',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          color: YukiColors.paper.withValues(alpha: 0.7),
                        ),
                      ),
                      if (img.tags.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: img.tags.map((t) {
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.13),
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.24),
                                  width: 0.9,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Text(
                                    '#',
                                    style: TextStyle(
                                      color: Color(0xFFFF7A85),
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  const SizedBox(width: 2),
                                  Text(
                                    t,
                                    style: const TextStyle(
                                      color: YukiColors.paper,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            );
                          }).toList(),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
