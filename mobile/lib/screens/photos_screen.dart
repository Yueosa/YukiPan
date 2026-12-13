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
import '../widgets/upload_queue_sheet.dart';
import 'login_screen.dart';
import 'phone_album_picker_screen.dart';
import 'settings_screen.dart';

enum _PhotosTopMode { albums, timeline }

const _kSortOptions = <(String, String)>[
  ('newest', '最新上传'),
  ('oldest', '最早上传'),
  ('taken', '拍摄时间'),
  ('title', '标题 A-Z'),
  ('size', '文件大小'),
];

const _kOrientationLabels = <String, String>{
  'landscape': '横图',
  'portrait': '竖图',
  'square': '方图',
};

class PhotosScreen extends StatefulWidget {
  final AppState appState;
  final void Function(bool selecting)? onSelectionModeChanged;

  const PhotosScreen({
    super.key,
    required this.appState,
    this.onSelectionModeChanged,
  });

  @override
  State<PhotosScreen> createState() => _PhotosScreenState();
}

class _PhotosScreenState extends State<PhotosScreen> {
  _PhotosTopMode _topMode = _PhotosTopMode.albums;
  List<AlbumView> _albums = [];
  List<TagView> _tags = [];
  List<MonthBucket> _months = [];
  AlbumView? _activeAlbum;

  // 检索 / 排序 / 多维筛选状态
  final _searchCtrl = TextEditingController();
  Timer? _searchTimer;
  String _query = '';
  final List<String> _filterTags = [];
  bool _onlyFavorite = false;
  String _orientation = '';
  String _month = '';
  String _sort = 'newest';

  // 图片流状态
  final List<ImageView> _images = [];
  int _total = 0;
  int _page = 0;
  int _wallReqSeq = 0;
  bool _loadingAlbums = false;
  bool _loadingWall = false;
  String? _error;

  // 多选批量编辑状态
  bool _selectMode = false;
  final Set<String> _selectedIds = {};
  bool _lastNotifiedSelect = false;
  bool _batchBusy = false;

  String? _lastUserId;
  String _lastBaseUrl = '';
  int _lastPhotosRev = 0;

  int get _activeFilterCount =>
      (_onlyFavorite ? 1 : 0) +
      (_orientation.isNotEmpty ? 1 : 0) +
      (_month.isNotEmpty ? 1 : 0) +
      _filterTags.length;

  bool get _hasActiveFilter => _query.isNotEmpty || _activeFilterCount > 0;

  bool get _showWall =>
      _activeAlbum != null ||
      _topMode == _PhotosTopMode.timeline ||
      _hasActiveFilter;

  bool get _showTimelineGroups =>
      _topMode == _PhotosTopMode.timeline &&
      _activeAlbum == null &&
      (_sort == 'taken' || _sort == 'newest' || _sort == 'oldest');

  @override
  void initState() {
    super.initState();
    _lastUserId = widget.appState.user?.id;
    _lastBaseUrl = widget.appState.api.baseUrl;
    _lastPhotosRev = widget.appState.photosRevision;
    widget.appState.addListener(_onAppStateChanged);
    if (widget.appState.hasServerUrl) {
      final base = widget.appState.api.baseUrl;
      final cachedAlbums = widget.appState.cache.getAlbums(base);
      final cachedTags = widget.appState.cache.getTags(base);
      if (cachedAlbums != null) _albums = cachedAlbums;
      if (cachedTags != null) _tags = cachedTags;
      _refreshMeta(silent: cachedAlbums != null);
    }
  }

  @override
  void dispose() {
    _searchTimer?.cancel();
    _searchCtrl.dispose();
    widget.appState.removeListener(_onAppStateChanged);
    super.dispose();
  }

  void _syncSelectionCallback() {
    final active = _selectMode;
    if (active != _lastNotifiedSelect) {
      _lastNotifiedSelect = active;
      widget.onSelectionModeChanged?.call(active);
    }
  }

  void _clearSelection() {
    if (!_selectMode && _selectedIds.isEmpty) return;
    setState(() {
      _selectMode = false;
      _selectedIds.clear();
    });
    _syncSelectionCallback();
  }

  void _toggleSelectImage(String id) {
    setState(() {
      _selectMode = true;
      if (_selectedIds.contains(id)) {
        _selectedIds.remove(id);
      } else {
        _selectedIds.add(id);
      }
    });
    _syncSelectionCallback();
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
      _clearSelection();
      final cachedAlbums =
          baseUrl.isNotEmpty ? widget.appState.cache.getAlbums(baseUrl) : null;
      final cachedTags =
          baseUrl.isNotEmpty ? widget.appState.cache.getTags(baseUrl) : null;
      setState(() {
        _activeAlbum = null;
        _topMode = _PhotosTopMode.albums;
        _query = '';
        _searchCtrl.clear();
        _filterTags.clear();
        _onlyFavorite = false;
        _orientation = '';
        _month = '';
        _images.clear();
        _albums = cachedAlbums ?? [];
        _tags = cachedTags ?? [];
        _months = [];
        _error = null;
      });
      if (widget.appState.hasServerUrl) {
        _refreshMeta(silent: cachedAlbums != null);
      }
      return;
    }

    if (!widget.appState.isLoggedIn && _selectMode) {
      _clearSelection();
    }

    if ((revChanged || userChanged) && widget.appState.hasServerUrl) {
      _refreshMeta(silent: true);
      if (_showWall) _resetWall(silent: true);
    }
  }

  Future<void> _refreshMeta({bool silent = false}) async {
    if (!widget.appState.hasServerUrl) return;
    final base = widget.appState.api.baseUrl;
    setState(() {
      _loadingAlbums = true;
      if (!silent) _error = null;
    });
    try {
      final results = await Future.wait<dynamic>([
        widget.appState.api.listAlbums(),
        widget.appState.api.listTags(),
        widget.appState.api
            .listImageMonths(albumId: _activeAlbum?.id)
            .catchError((Object e) => <MonthBucket>[]),
      ]);
      if (!mounted || widget.appState.api.baseUrl != base) return;
      final albums = results[0] as List<AlbumView>;
      final tags = results[1] as List<TagView>;
      final months = results[2] as List<MonthBucket>;
      await Future.wait([
        widget.appState.cache.setAlbums(base, albums),
        widget.appState.cache.setTags(base, tags),
      ]);
      if (!mounted) return;
      setState(() {
        _albums = albums;
        _tags = tags;
        _months = months;
        _error = null;
        if (_activeAlbum != null) {
          final updated = albums.where((a) => a.id == _activeAlbum!.id);
          if (updated.isNotEmpty) {
            _activeAlbum = updated.first;
          }
        }
      });
    } catch (e) {
      if (!mounted) return;
      if (!silent || _albums.isEmpty) {
        setState(() => _error = e.toString());
      }
    } finally {
      if (mounted) setState(() => _loadingAlbums = false);
    }
  }

  Future<void> _refreshMonths() async {
    if (!widget.appState.hasServerUrl) return;
    try {
      final months = await widget.appState.api
          .listImageMonths(albumId: _activeAlbum?.id);
      if (mounted) setState(() => _months = months);
    } catch (_) {}
  }

  Future<void> _resetWall({bool silent = false}) async {
    final seq = ++_wallReqSeq;
    if (!silent) {
      setState(() {
        _images.clear();
        _page = 0;
        _total = 0;
        _error = null;
        _loadingWall = false;
      });
    }
    await _loadMore(forceSeq: seq, silent: silent, replace: true);
  }

  Future<void> _loadMore({
    int? forceSeq,
    bool silent = false,
    bool replace = false,
  }) async {
    if (forceSeq == null && _loadingWall) return;
    final seq = forceSeq ?? ++_wallReqSeq;
    setState(() {
      _loadingWall = true;
      if (!silent) _error = null;
    });
    try {
      final targetPage = replace ? 1 : _page + 1;
      final data = await widget.appState.api.listImages(
        albumId: _activeAlbum?.id,
        q: _query.isEmpty ? null : _query,
        tags: _filterTags.isEmpty ? null : _filterTags,
        favorite: _onlyFavorite ? true : null,
        orientation: _orientation.isEmpty ? null : _orientation,
        month: _month.isEmpty ? null : _month,
        sort: _sort,
        page: targetPage,
        perPage: 45,
      );
      if (!mounted || seq != _wallReqSeq) return;
      setState(() {
        if (replace) {
          _images
            ..clear()
            ..addAll(data.items);
        } else {
          _images.addAll(data.items);
        }
        _total = data.total;
        _page = data.page;
        _error = null;
      });
    } catch (e) {
      if (!mounted || seq != _wallReqSeq) return;
      if (!silent || _images.isEmpty) {
        setState(() => _error = e.toString());
      }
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

  void _switchTopMode(_PhotosTopMode mode) {
    if (_topMode == mode && _activeAlbum == null) return;
    _clearSelection();
    setState(() {
      _activeAlbum = null;
      _topMode = mode;
      if (mode == _PhotosTopMode.timeline &&
          _sort == 'newest' &&
          !_hasActiveFilter) {
        _sort = 'taken';
      }
    });
    _refreshMonths();
    if (_showWall) {
      _resetWall();
    } else {
      _refreshMeta(silent: _albums.isNotEmpty);
    }
  }

  void _openAlbum(AlbumView album) {
    _clearSelection();
    setState(() => _activeAlbum = album);
    _refreshMonths();
    _resetWall();
  }

  void _backToAlbums() {
    _clearSelection();
    setState(() {
      _activeAlbum = null;
      if (_topMode == _PhotosTopMode.albums && _hasActiveFilter) {
        _clearFiltersInternal();
      }
    });
    _refreshMeta(silent: _albums.isNotEmpty);
    if (_showWall) {
      _resetWall();
    }
  }

  void _clearFiltersInternal() {
    _searchTimer?.cancel();
    _searchCtrl.clear();
    _query = '';
    _filterTags.clear();
    _onlyFavorite = false;
    _orientation = '';
    _month = '';
  }

  void _clearAllFilters() {
    setState(_clearFiltersInternal);
    if (_showWall) {
      _resetWall();
    }
  }

  void _onSearchChanged(String raw) {
    _searchTimer?.cancel();
    _searchTimer = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      final trimmed = raw.trim();
      if (_query == trimmed) return;
      setState(() => _query = trimmed);
      if (_showWall) _resetWall();
    });
  }

  String _sortLabel() {
    for (final (k, v) in _kSortOptions) {
      if (k == _sort) return v;
    }
    return '排序';
  }

  Future<void> _openSortSheet() async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: YukiColors.paperRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(18, 14, 18, 8),
              child: Row(
                children: [
                  Icon(Icons.sort_rounded, size: 19, color: YukiColors.red),
                  SizedBox(width: 8),
                  Text('排序方式',
                      style:
                          TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
                ],
              ),
            ),
            const Divider(),
            for (final (key, label) in _kSortOptions)
              ListTile(
                title: Text(label),
                trailing: _sort == key
                    ? const Icon(Icons.check_rounded, color: YukiColors.red)
                    : null,
                onTap: () => Navigator.of(ctx).pop(key),
              ),
          ],
        ),
      ),
    );
    if (picked == null || picked == _sort || !mounted) return;
    setState(() => _sort = picked);
    if (_showWall) _resetWall();
  }

  Future<void> _openFilterSheet() async {
    var fav = _onlyFavorite;
    var orient = _orientation;
    var month = _month;
    final tags = List<String>.from(_filterTags);
    final tagSearchCtrl = TextEditingController();

    final apply = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: YukiColors.paperRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setSheet) {
          final kw = tagSearchCtrl.text.trim().toLowerCase();
          final tagPool = (kw.isEmpty
                  ? _tags
                  : _tags.where((t) => t.name.toLowerCase().contains(kw)))
              .take(40)
              .toList();
          return SafeArea(
            child: Padding(
              padding: EdgeInsets.only(
                left: 16,
                right: 16,
                top: 12,
                bottom: MediaQuery.of(ctx).viewInsets.bottom + 14,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(ctx).size.height * 0.78,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.tune_rounded,
                            size: 19, color: YukiColors.red),
                        const SizedBox(width: 8),
                        const Text('结构化筛选',
                            style: TextStyle(
                                fontSize: 16, fontWeight: FontWeight.w800)),
                        const Spacer(),
                        TextButton(
                          onPressed: () => setSheet(() {
                            fav = false;
                            orient = '';
                            month = '';
                            tags.clear();
                          }),
                          child: const Text('重置'),
                        ),
                      ],
                    ),
                    const Divider(),
                    Flexible(
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('快捷条件',
                                style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: YukiColors.muted)),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                FilterChip(
                                  avatar: Icon(
                                    fav
                                        ? Icons.star_rounded
                                        : Icons.star_outline_rounded,
                                    size: 16,
                                    color: fav
                                        ? const Color(0xFFD99B1C)
                                        : YukiColors.muted,
                                  ),
                                  label: const Text('仅看星标'),
                                  selected: fav,
                                  onSelected: (v) => setSheet(() => fav = v),
                                ),
                                for (final entry in _kOrientationLabels.entries)
                                  ChoiceChip(
                                    label: Text(entry.value),
                                    selected: orient == entry.key,
                                    onSelected: (v) => setSheet(
                                        () => orient = v ? entry.key : ''),
                                  ),
                              ],
                            ),
                            if (_months.isNotEmpty) ...[
                              const SizedBox(height: 14),
                              const Text('按月份',
                                  style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      color: YukiColors.muted)),
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                children: [
                                  for (final m in _months.take(18))
                                    ChoiceChip(
                                      label: Text('${m.month} (${m.count})'),
                                      selected: month == m.month,
                                      onSelected: (v) => setSheet(
                                          () => month = v ? m.month : ''),
                                    ),
                                ],
                              ),
                            ],
                            if (_tags.isNotEmpty) ...[
                              const SizedBox(height: 14),
                              Row(
                                children: [
                                  const Text('标签（支持多选交集）',
                                      style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w700,
                                          color: YukiColors.muted)),
                                  const Spacer(),
                                  if (widget.appState.isLoggedIn)
                                    TextButton.icon(
                                      style: TextButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 6),
                                      ),
                                      onPressed: () async {
                                        await _openManageTagsDialog();
                                        setSheet(() {
                                          final existing =
                                              _tags.map((e) => e.name).toSet();
                                          tags.removeWhere(
                                              (t) => !existing.contains(t));
                                        });
                                      },
                                      icon: const Icon(Icons.edit_outlined,
                                          size: 14),
                                      label: const Text('管理标签',
                                          style: TextStyle(fontSize: 12)),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              TextField(
                                controller: tagSearchCtrl,
                                decoration: const InputDecoration(
                                  hintText: '过滤标签名…',
                                  prefixIcon: Icon(Icons.search_rounded, size: 18),
                                  isDense: true,
                                ),
                                onChanged: (val) => setSheet(() {}),
                              ),
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                children: [
                                  for (final t in tagPool)
                                    FilterChip(
                                      label: Text('#${t.name} · ${t.count}'),
                                      selected: tags.contains(t.name),
                                      onSelected: (v) => setSheet(() {
                                        if (v) {
                                          if (!tags.contains(t.name)) {
                                            tags.add(t.name);
                                          }
                                        } else {
                                          tags.remove(t.name);
                                        }
                                      }),
                                    ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed: () => Navigator.of(ctx).pop(true),
                        child: const Text('应用筛选'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
    tagSearchCtrl.dispose();
    if (apply != true || !mounted) return;
    setState(() {
      _onlyFavorite = fav;
      _orientation = orient;
      _month = month;
      _filterTags
        ..clear()
        ..addAll(tags);
    });
    if (_showWall) _resetWall();
  }

  Future<void> _openManageTagsDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setDlg) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: const Text('管理标签',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
          content: SizedBox(
            width: double.maxFinite,
            height: 360,
            child: _tags.isEmpty
                ? const Center(
                    child: Text('暂无标签',
                        style: TextStyle(color: YukiColors.muted)),
                  )
                : ListView.separated(
                    itemCount: _tags.length,
                    separatorBuilder: (c, idx) => const Divider(height: 1),
                    itemBuilder: (c, i) {
                      final t = _tags[i];
                      return ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text('#${t.name}',
                            style: const TextStyle(fontWeight: FontWeight.w600)),
                        subtitle: Text('${t.count} 张图片',
                            style: const TextStyle(
                                fontFamily: 'monospace', fontSize: 11)),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: '重命名',
                              icon: const Icon(Icons.edit_outlined, size: 18),
                              onPressed: () async {
                                final ctrl =
                                    TextEditingController(text: t.name);
                                final ok = await showDialog<bool>(
                                  context: innerCtx,
                                  builder: (rCtx) => AlertDialog(
                                    backgroundColor: YukiColors.paperRaised,
                                    title: const Text('重命名标签'),
                                    content: TextField(
                                      controller: ctrl,
                                      autofocus: true,
                                      decoration: const InputDecoration(
                                        hintText: '输入新标签名（同名将自动合并）',
                                      ),
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.of(rCtx).pop(false),
                                        child: const Text('取消'),
                                      ),
                                      FilledButton(
                                        onPressed: () =>
                                            Navigator.of(rCtx).pop(true),
                                        child: const Text('保存'),
                                      ),
                                    ],
                                  ),
                                );
                                final nextName = ctrl.text.trim();
                                ctrl.dispose();
                                if (ok != true ||
                                    nextName.isEmpty ||
                                    nextName == t.name) {
                                  return;
                                }
                                try {
                                  await widget.appState.api
                                      .renameTag(t.id, nextName);
                                  await _refreshMeta(silent: true);
                                  if (_showWall) {
                                    await _resetWall(silent: true);
                                  }
                                  if (innerCtx.mounted) setDlg(() {});
                                } catch (e) {
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(content: Text('重命名失败：$e')),
                                    );
                                  }
                                }
                              },
                            ),
                            IconButton(
                              tooltip: '删除标签',
                              icon: const Icon(Icons.delete_outline,
                                  size: 18, color: YukiColors.red),
                              onPressed: () async {
                                final ok = await showDialog<bool>(
                                  context: innerCtx,
                                  builder: (dCtx) => AlertDialog(
                                    backgroundColor: YukiColors.paperRaised,
                                    title: const Text('删除标签'),
                                    content: Text(
                                        '确定删除标签 #${t.name} 吗？仅解除与图片的关联，不会删除图片。'),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.of(dCtx).pop(false),
                                        child: const Text('取消'),
                                      ),
                                      FilledButton(
                                        style: FilledButton.styleFrom(
                                            backgroundColor: YukiColors.red),
                                        onPressed: () =>
                                            Navigator.of(dCtx).pop(true),
                                        child: const Text('删除'),
                                      ),
                                    ],
                                  ),
                                );
                                if (ok != true) return;
                                try {
                                  await widget.appState.api.deleteTag(t.id);
                                  _filterTags.remove(t.name);
                                  await _refreshMeta(silent: true);
                                  if (_showWall) {
                                    await _resetWall(silent: true);
                                  }
                                  if (innerCtx.mounted) setDlg(() {});
                                } catch (e) {
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(content: Text('删除标签失败：$e')),
                                    );
                                  }
                                }
                              },
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('完成'),
            ),
          ],
        ),
      ),
    );
  }

  // ---------- 批量编辑与删除 ----------

  Future<void> _batchCopySelected({required bool markdown}) async {
    final chosen = _images.where((e) => _selectedIds.contains(e.id)).toList();
    if (chosen.isEmpty) return;
    final lines = chosen.map((img) {
      final full = widget.appState.api.absoluteUrl(img.url);
      if (!markdown) return full;
      final safeTitle = img.displayTitle.replaceAll(RegExp(r'[\[\]]'), '');
      return '![$safeTitle]($full)';
    }).join('\n');
    await Clipboard.setData(ClipboardData(text: lines));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          markdown
              ? '已复制 ${chosen.length} 条 Markdown 引用'
              : '已复制 ${chosen.length} 条公开直链',
        ),
      ),
    );
  }

  Future<void> _batchFavorite(bool flag) async {
    if (_selectedIds.isEmpty || _batchBusy) return;
    setState(() => _batchBusy = true);
    try {
      final ids = _selectedIds.toList();
      final updated = await widget.appState.api.batchUpdateImages(
        ids: ids,
        isFavorite: flag,
      );
      if (!mounted) return;
      setState(() {
        for (var i = 0; i < _images.length; i++) {
          if (_selectedIds.contains(_images[i].id)) {
            _images[i] = _images[i].copyWith(isFavorite: flag);
          }
        }
      });
      _clearSelection();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(flag ? '已标星 $updated 张图片' : '已取消 $updated 张星标'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('操作失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _batchBusy = false);
    }
  }

  Future<void> _openBatchEditDialog() async {
    if (_selectedIds.isEmpty || _batchBusy) return;
    var albumId = '';
    var favMode = 'keep'; // 'keep' | 'yes' | 'no'
    final addTagsCtrl = TextEditingController();
    final removeTagsCtrl = TextEditingController();
    final prefixCtrl = TextEditingController();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setDlg) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: Text(
            '批量编辑 (${_selectedIds.length} 张)',
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<String>(
                  initialValue: albumId,
                  decoration: const InputDecoration(labelText: '移动到相册'),
                  items: [
                    const DropdownMenuItem(value: '', child: Text('保持原相册不变')),
                    for (final a in _albums)
                      DropdownMenuItem(
                        value: a.id,
                        child: Text(a.name, overflow: TextOverflow.ellipsis),
                      ),
                  ],
                  onChanged: (v) => setDlg(() => albumId = v ?? ''),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: favMode,
                  decoration: const InputDecoration(labelText: '星标状态'),
                  items: const [
                    DropdownMenuItem(value: 'keep', child: Text('保持不变')),
                    DropdownMenuItem(value: 'yes', child: Text('全部设为星标')),
                    DropdownMenuItem(value: 'no', child: Text('全部取消星标')),
                  ],
                  onChanged: (v) => setDlg(() => favMode = v ?? 'keep'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: addTagsCtrl,
                  decoration: const InputDecoration(
                    labelText: '追加标签（逗号分隔）',
                    hintText: '2025, 精选',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: removeTagsCtrl,
                  decoration: const InputDecoration(
                    labelText: '移除标签（逗号分隔）',
                    hintText: '待整理, 临时',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: prefixCtrl,
                  decoration: const InputDecoration(
                    labelText: '添加标题前缀（留空不改）',
                    hintText: '如：2025国际ACM - ',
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
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('应用'),
            ),
          ],
        ),
      ),
    );
    final rawTags = addTagsCtrl.text;
    final rawRemoveTags = removeTagsCtrl.text;
    final prefix = prefixCtrl.text;
    addTagsCtrl.dispose();
    removeTagsCtrl.dispose();
    prefixCtrl.dispose();
    if (ok != true || !mounted) return;

    final addTags = rawTags
        .split(RegExp(r'[,，]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    final removeTags = rawRemoveTags
        .split(RegExp(r'[,，]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    final bool? favVal = favMode == 'yes'
        ? true
        : favMode == 'no'
            ? false
            : null;
    if (albumId.isEmpty &&
        favVal == null &&
        addTags.isEmpty &&
        removeTags.isEmpty &&
        prefix.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请至少选择一项要批量修改的属性')),
      );
      return;
    }

    setState(() => _batchBusy = true);
    try {
      final updated = await widget.appState.api.batchUpdateImages(
        ids: _selectedIds.toList(),
        albumId: albumId.isEmpty ? null : albumId,
        isFavorite: favVal,
        addTags: addTags.isEmpty ? null : addTags,
        removeTags: removeTags.isEmpty ? null : removeTags,
        titlePrefix: prefix.trim().isEmpty ? null : prefix,
      );
      if (!mounted) return;
      _clearSelection();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已批量更新 $updated 张图片')),
      );
      _refreshMeta(silent: true);
      _resetWall(silent: true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('批量更新失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _batchBusy = false);
    }
  }

  Future<void> _batchDeleteSelected() async {
    if (_selectedIds.isEmpty || _batchBusy) return;
    final count = _selectedIds.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: YukiColors.paperRaised,
        title: const Text('批量从图床拿掉'),
        content: Text('确定从图床删除已选的 $count 张图片吗？私有存储文件不受影响。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: YukiColors.red),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _batchBusy = true);
    try {
      final deleted = await widget.appState.api
          .batchDeleteImages(_selectedIds.toList());
      if (!mounted) return;
      _clearSelection();
      widget.appState.refreshQuota();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已批量删除 $deleted 张图片')),
      );
      _refreshMeta(silent: true);
      _resetWall(silent: true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('批量删除失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _batchBusy = false);
    }
  }

  // ---------- 相册管理 & 上传 ----------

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
              Icon(Icons.create_new_folder_outlined,
                  color: YukiColors.red, size: 21),
              SizedBox(width: 8),
              Text('新建相册',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            ],
          ),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: InputDecoration(
              hintText: '输入相册名称（如：2026 旅行）',
              errorText: inlineErr,
            ),
            onChanged: (val) {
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
    await _refreshMeta(silent: true);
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

  Future<void> _editAlbumDialog(AlbumView album) async {
    final nameCtrl = TextEditingController(text: album.name);
    final descCtrl = TextEditingController(text: album.description);
    final sortCtrl = TextEditingController(text: '${album.sortOrder}');
    var setDefault = album.isDefault;
    var clearCover = false;
    var saving = false;
    String? inlineErr;

    final updated = await showDialog<AlbumView>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setDlg) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: const Row(
            children: [
              Icon(Icons.edit_outlined, color: YukiColors.red, size: 20),
              SizedBox(width: 8),
              Text('编辑相册',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: InputDecoration(
                    labelText: '相册名称',
                    errorText: inlineErr,
                  ),
                  onChanged: (v) {
                    if (inlineErr != null) setDlg(() => inlineErr = null);
                  },
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: descCtrl,
                  maxLines: 3,
                  maxLength: 500,
                  decoration: const InputDecoration(
                    labelText: '相册简介（可空）',
                    hintText: '介绍这本相册的主题或时间地点…',
                  ),
                ),
                const SizedBox(height: 6),
                TextField(
                  controller: sortCtrl,
                  keyboardType: const TextInputType.numberWithOptions(
                      signed: true),
                  decoration: const InputDecoration(
                    labelText: '排序权重（整数，越小越靠前）',
                    hintText: '0',
                  ),
                ),
                const SizedBox(height: 6),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('设为默认相册'),
                  subtitle: Text(
                    album.isDefault ? '当前已是默认相册' : '未指定相册上传时将落入此相册',
                    style: const TextStyle(fontSize: 12),
                  ),
                  value: setDefault,
                  activeTrackColor: YukiColors.red,
                  onChanged: album.isDefault
                      ? null
                      : (v) => setDlg(() => setDefault = v),
                ),
                if (album.coverImageId != null)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('恢复自动封面'),
                    subtitle: const Text('清除自定义封面，改为显示最新一张图',
                        style: TextStyle(fontSize: 12)),
                    value: clearCover,
                    activeTrackColor: YukiColors.red,
                    onChanged: (v) => setDlg(() => clearCover = v),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.of(ctx).pop(null),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: saving
                  ? null
                  : () async {
                      final name = nameCtrl.text.trim();
                      final err = validateFolderName(name);
                      if (err != null) {
                        setDlg(() => inlineErr = err);
                        return;
                      }
                      final sortOrder =
                          int.tryParse(sortCtrl.text.trim()) ?? album.sortOrder;
                      setDlg(() => saving = true);
                      try {
                        final res = await widget.appState.api.updateAlbum(
                          id: album.id,
                          name: name,
                          description: descCtrl.text.trim(),
                          clearCover: clearCover,
                          sortOrder: sortOrder,
                          setDefault: !album.isDefault && setDefault
                              ? true
                              : null,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop(res);
                      } catch (e) {
                        setDlg(() {
                          saving = false;
                          inlineErr = e.toString();
                        });
                      }
                    },
              child: Text(saving ? '保存中…' : '保存'),
            ),
          ],
        ),
      ),
    );
    nameCtrl.dispose();
    descCtrl.dispose();
    sortCtrl.dispose();
    if (updated == null || !mounted) return;
    if (_activeAlbum?.id == updated.id) {
      setState(() => _activeAlbum = updated);
    }
    await _refreshMeta(silent: true);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已更新相册「${updated.name}」')),
    );
  }

  Future<void> _downloadAlbumZip(AlbumView album) async {
    try {
      final saved = await DownloadService.downloadFile(
        context: context,
        api: widget.appState.api,
        url: widget.appState.api.albumZipUrl(album.id),
        filename: '${album.name}.zip',
        saveToGallery: false,
      );
      if (!mounted || saved == null) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('相册打包已保存：$saved')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('打包下载失败：$e')),
      );
    }
  }

  Future<void> _deleteAlbum(AlbumView album) async {
    if (album.imageCount == 0) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: const Text('删除空相册'),
          content: Text(
            album.isDefault
                ? '确定删除空默认相册「${album.name}」吗？删除后系统会自动将其他相册（或下次上传时）设为默认相册。'
                : '确定删除空相册「${album.name}」吗？',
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
      try {
        await widget.appState.api.deleteAlbum(album.id);
        if (!mounted) return;
        if (_activeAlbum?.id == album.id) {
          setState(() => _activeAlbum = null);
        }
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('相册已删除')),
        );
        _refreshMeta(silent: true);
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('删除失败：$e')),
        );
      }
      return;
    }

    // 非空相册：支持迁移图片到其他相册，或一并从图床移除
    final otherAlbums = _albums.where((a) => a.id != album.id).toList();
    var mode = otherAlbums.isNotEmpty ? 'move_to_album' : 'delete_images';
    var targetAlbumId = otherAlbums.isNotEmpty ? otherAlbums.first.id : '';

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setDlg) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: Text('删除相册「${album.name}」',
              style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800)),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '该相册内还有 ${album.imageCount} 张图片，请选择处理方式：',
                  style: const TextStyle(fontSize: 13),
                ),
                const SizedBox(height: 10),
                if (otherAlbums.isNotEmpty) ...[
                  RadioListTile<String>(
                    contentPadding: EdgeInsets.zero,
                    value: 'move_to_album',
                    groupValue: mode,
                    activeColor: YukiColors.red,
                    title: const Text('迁移图片到其他相册后再删'),
                    subtitle: const Text('公开链接保持不变，最安全'),
                    onChanged: (v) {
                      if (v != null) setDlg(() => mode = v);
                    },
                  ),
                  if (mode == 'move_to_album')
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: DropdownButtonFormField<String>(
                        initialValue: targetAlbumId,
                        decoration: const InputDecoration(labelText: '目标相册'),
                        items: [
                          for (final a in otherAlbums)
                            DropdownMenuItem(
                              value: a.id,
                              child: Text(a.name,
                                  overflow: TextOverflow.ellipsis),
                            ),
                        ],
                        onChanged: (v) {
                          if (v != null) setDlg(() => targetAlbumId = v);
                        },
                      ),
                    ),
                ],
                RadioListTile<String>(
                  contentPadding: EdgeInsets.zero,
                  value: 'delete_images',
                  groupValue: mode,
                  activeColor: YukiColors.red,
                  title: const Text('连同相册内全部图片一起删除',
                      style: TextStyle(color: YukiColors.red)),
                  subtitle: const Text('公开链接会立即失效；私有存储文件不受影响'),
                  onChanged: (v) {
                    if (v != null) setDlg(() => mode = v);
                  },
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
              style: FilledButton.styleFrom(backgroundColor: YukiColors.red),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(mode == 'move_to_album' ? '迁移并删除' : '确认彻底删除'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    try {
      final delCount = await widget.appState.api.deleteAlbum(
        album.id,
        mode: mode,
        targetAlbumId: mode == 'move_to_album' ? targetAlbumId : null,
      );
      if (!mounted) return;
      if (_activeAlbum?.id == album.id) {
        setState(() => _activeAlbum = null);
      }
      if (mode == 'delete_images') {
        widget.appState.refreshQuota();
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            mode == 'move_to_album'
                ? '已迁移图片并删除相册'
                : '已删除相册及 $delCount 张图片',
          ),
        ),
      );
      _refreshMeta(silent: true);
      if (_showWall) _resetWall(silent: true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('删除失败：$e')),
      );
    }
  }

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
                  leading: const Icon(Icons.photo_library_outlined,
                      color: YukiColors.red),
                  title: const Text('从手机相册选图 / 整本相册'),
                  subtitle: const Text('可多选图片，或按手机相册新建同名云端相册'),
                  onTap: () => Navigator.of(ctx).pop('phone'),
                )
              else
                ListTile(
                  leading:
                      const Icon(Icons.image_outlined, color: YukiColors.red),
                  title: const Text('选择图片文件（支持多选）'),
                  subtitle: const Text('支持 jpg / png / gif / webp / avif'),
                  onTap: () => Navigator.of(ctx).pop('files'),
                ),
              ListTile(
                leading: const Icon(Icons.drive_folder_upload_outlined,
                    color: YukiColors.ink),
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
    var selectedAlbumId =
        (_activeAlbum != null && !_activeAlbum!.isDefault) ? _activeAlbum!.id : '';
    final newAlbumCtrl = TextEditingController();
    final tagsCtrl = TextEditingController(
      text: _filterTags.join(', '),
    );
    final singleTitleCtrl = TextEditingController();
    final singleDescCtrl = TextEditingController();
    final isSingle = picked.items.length == 1;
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
                      onSelected: (v) => setDlg(() {
                        mode = 'existing';
                        inlineErr = null;
                      }),
                    ),
                    if (hasFolder)
                      ChoiceChip(
                        label: Text('建同名相册「${picked.folderName}」'),
                        selected: mode == 'folder',
                        onSelected: (v) => setDlg(() {
                          mode = 'folder';
                          inlineErr = null;
                        }),
                      ),
                    ChoiceChip(
                      label: const Text('新建其他相册'),
                      selected: mode == 'new',
                      onSelected: (v) => setDlg(() {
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
                    onChanged: (val) {
                      if (inlineErr != null) setDlg(() => inlineErr = null);
                    },
                  )
                else
                  Text(
                    '将自动创建同名相册「${picked.folderName}」（如云端已存在会弹窗要求手动改名）',
                    style: const TextStyle(
                        fontSize: 12.5, color: YukiColors.muted),
                  ),
                const SizedBox(height: 12),
                TextField(
                  controller: tagsCtrl,
                  decoration: const InputDecoration(
                    labelText: '标签（逗号分隔，可空）',
                    hintText: '风景, 旅行',
                  ),
                ),
                if (isSingle) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: singleTitleCtrl,
                    maxLength: 160,
                    decoration: const InputDecoration(
                      labelText: '自定义标题（可空）',
                      hintText: '例如：2025国际ACM比赛',
                      counterText: '',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: singleDescCtrl,
                    maxLines: 2,
                    maxLength: 2000,
                    decoration: const InputDecoration(
                      labelText: '备注 / 描述（可空）',
                      hintText: '记录拍摄背景或地点…',
                      counterText: '',
                    ),
                  ),
                ],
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
    final singleTitle = isSingle ? singleTitleCtrl.text.trim() : '';
    final singleDesc = isSingle ? singleDescCtrl.text.trim() : '';
    newAlbumCtrl.dispose();
    tagsCtrl.dispose();
    singleTitleCtrl.dispose();
    singleDescCtrl.dispose();

    if (ok != true || !mounted) return;
    try {
      final summary = await UploadPlanner.uploadToGallery(
        context: context,
        appState: widget.appState,
        rawItems: picked.items,
        createAlbumFromFolder: mode == 'folder',
        existingAlbumId: mode == 'existing' && selectedAlbumId.isNotEmpty
            ? selectedAlbumId
            : null,
        newAlbumName: mode == 'new' ? newName : null,
        tags: tags,
        title: singleTitle.isNotEmpty ? singleTitle : null,
        description: singleDesc.isNotEmpty ? singleDesc : null,
      );
      if (!mounted || summary == null) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(summary.describe()),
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
        SnackBar(content: Text('传图失败：$e')),
      );
    }
  }

  void _openLightbox(int index) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (ctx) => _PhotoLightboxScreen(
          appState: widget.appState,
          albums: _albums,
          images: List<ImageView>.from(_images),
          total: _total,
          initialIndex: index,
          onLoadMore: _loadMoreForLightbox,
          onChanged: () {
            _refreshMeta(silent: true);
            if (_showWall) _resetWall(silent: true);
          },
        ),
      ),
    );
  }

  String _monthHeaderOf(ImageView img) {
    final dt = (_sort == 'taken' ? img.effectiveDate : img.createdAt).toLocal();
    final m = dt.month.toString().padLeft(2, '0');
    return '${dt.year}年$m月';
  }

  List<(String, List<(ImageView, int)>)> _groupByMonth() {
    final map = <String, List<(ImageView, int)>>{};
    for (var i = 0; i < _images.length; i++) {
      final img = _images[i];
      final key = _monthHeaderOf(img);
      map.putIfAbsent(key, () => []).add((img, i));
    }
    return map.entries.map((e) => (e.key, e.value)).toList();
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
          canPop: !_selectMode && _activeAlbum == null,
          onPopInvokedWithResult: (didPop, result) {
            if (didPop) return;
            if (_selectMode) {
              _clearSelection();
            } else if (_activeAlbum != null) {
              _backToAlbums();
            }
          },
          child: Scaffold(
            appBar: _selectMode
                ? AppBar(
                    leading: IconButton(
                      icon: const Icon(Icons.close_rounded),
                      onPressed: _clearSelection,
                    ),
                    title: Text('已选 ${_selectedIds.length} 张'),
                    actions: [
                      TextButton(
                        onPressed: () {
                          setState(() {
                            if (_selectedIds.length == _images.length) {
                              _selectedIds.clear();
                            } else {
                              _selectedIds
                                ..clear()
                                ..addAll(_images.map((e) => e.id));
                            }
                          });
                        },
                        child: Text(
                          _selectedIds.length == _images.length &&
                                  _images.isNotEmpty
                              ? '取消全选'
                              : '全选',
                        ),
                      ),
                    ],
                  )
                : AppBar(
                    leading: _activeAlbum != null
                        ? IconButton(
                            icon: const Icon(Icons.arrow_back_rounded),
                            onPressed: _backToAlbums,
                          )
                        : null,
                    title: _activeAlbum != null
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _activeAlbum!.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 17, fontWeight: FontWeight.w800),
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
                      if (loggedIn && _showWall && _images.isNotEmpty)
                        YukiHeaderAction(
                          icon: Icons.checklist_rounded,
                          tooltip: '多选批量编辑',
                          onPressed: () {
                            setState(() => _selectMode = true);
                            _syncSelectionCallback();
                          },
                        ),
                      if (_showWall)
                        YukiHeaderAction(
                          icon: isWallListMode
                              ? Icons.grid_view_rounded
                              : Icons.view_list_rounded,
                          tooltip: isWallListMode ? '切换画廊网格' : '切换列表模式',
                          onPressed: () =>
                              widget.appState.setWallListMode(!isWallListMode),
                        )
                      else
                        YukiHeaderAction(
                          icon: isAlbumListMode
                              ? Icons.grid_view_rounded
                              : Icons.view_list_rounded,
                          tooltip: isAlbumListMode ? '切换卡片模式' : '切换列表模式',
                          onPressed: () =>
                              widget.appState.setAlbumsCardMode(isAlbumListMode),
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
                            onPressed: () =>
                                showUploadQueueSheet(context, widget.appState),
                          );
                        },
                      ),
                      YukiHeaderAction(
                        icon: Icons.refresh_rounded,
                        tooltip: '刷新',
                        onPressed: () {
                          _refreshMeta(silent: true);
                          if (_showWall) _resetWall(silent: true);
                        },
                      ),
                      if (_activeAlbum != null &&
                          (loggedIn || _total > 0 || _activeAlbum!.imageCount > 0))
                        PopupMenuButton<String>(
                          icon: const Icon(Icons.more_vert_rounded, size: 20),
                          tooltip: '相册操作',
                          onSelected: (v) {
                            final alb = _activeAlbum;
                            if (alb == null) return;
                            if (v == 'edit') {
                              _editAlbumDialog(alb);
                            } else if (v == 'zip') {
                              _downloadAlbumZip(alb);
                            } else if (v == 'delete') {
                              _deleteAlbum(alb);
                            }
                          },
                          itemBuilder: (ctx) => [
                            if (_total > 0 || _activeAlbum!.imageCount > 0)
                              const PopupMenuItem(
                                value: 'zip',
                                child: Text('打包下载相册 ZIP'),
                              ),
                            if (loggedIn)
                              const PopupMenuItem(
                                value: 'edit',
                                child: Text('编辑相册信息'),
                              ),
                            if (loggedIn)
                              const PopupMenuItem(
                                value: 'delete',
                                child: Text('删除相册',
                                    style: TextStyle(color: YukiColors.red)),
                              ),
                          ],
                        ),
                      const SizedBox(width: 4),
                    ],
                  ),
            floatingActionButton: loggedIn && !_selectMode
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
            bottomNavigationBar: _selectMode
                ? SafeArea(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      decoration: const BoxDecoration(
                        color: YukiColors.paperRaised,
                        border: Border(top: BorderSide(color: YukiColors.soft)),
                      ),
                      child: Row(
                        children: [
                          IconButton(
                            tooltip: '批量复制直链',
                            onPressed: _selectedIds.isEmpty || _batchBusy
                                ? null
                                : () => _batchCopySelected(markdown: false),
                            icon: const Icon(Icons.link_rounded, size: 20),
                          ),
                          IconButton(
                            tooltip: '批量复制 Markdown',
                            onPressed: _selectedIds.isEmpty || _batchBusy
                                ? null
                                : () => _batchCopySelected(markdown: true),
                            icon: const Icon(Icons.code_rounded, size: 20),
                          ),
                          IconButton(
                            tooltip: '批量标星',
                            onPressed: _selectedIds.isEmpty || _batchBusy
                                ? null
                                : () => _batchFavorite(true),
                            icon: const Icon(Icons.star_rounded,
                                size: 20, color: Color(0xFFD99B1C)),
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: FilledButton.icon(
                              onPressed: _selectedIds.isEmpty || _batchBusy
                                  ? null
                                  : _openBatchEditDialog,
                              icon: const Icon(Icons.edit_outlined, size: 16),
                              label: const Text('批量编辑'),
                            ),
                          ),
                          const SizedBox(width: 6),
                          IconButton.filledTonal(
                            tooltip: '批量删除',
                            style: IconButton.styleFrom(
                              foregroundColor: YukiColors.red,
                            ),
                            onPressed: _selectedIds.isEmpty || _batchBusy
                                ? null
                                : _batchDeleteSelected,
                            icon: const Icon(Icons.delete_outline_rounded),
                          ),
                        ],
                      ),
                    ),
                  )
                : null,
            body: Column(
              children: [
                if (widget.appState.hasServerUrl) ...[
                  _buildTopControls(),
                  if (_hasActiveFilter) _buildActiveFilterStrip(),
                ],
                if ((_loadingAlbums && _albums.isNotEmpty) ||
                    (_loadingWall && _images.isNotEmpty))
                  const LinearProgressIndicator(
                    minHeight: 2,
                    backgroundColor: Colors.transparent,
                    valueColor: AlwaysStoppedAnimation(YukiColors.red),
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

  /// 顶部控制区：顶层「相册 | 时间线」切换 + 干净的搜索/排序/筛选栏（取代杂乱平铺标签条）。
  Widget _buildTopControls() {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      decoration: const BoxDecoration(
        color: YukiColors.paper,
        border: Border(bottom: BorderSide(color: YukiColors.softer)),
      ),
      child: Column(
        children: [
          if (_activeAlbum != null &&
              _activeAlbum!.description.trim().isNotEmpty) ...[
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: YukiColors.paperRaised,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: YukiColors.soft),
              ),
              child: Text(
                _activeAlbum!.description.trim(),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12.5, color: YukiColors.muted),
              ),
            ),
          ],
          if (_activeAlbum == null) ...[
            Row(
              children: [
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(
                      color: YukiColors.paperRaised,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: YukiColors.soft),
                    ),
                    child: Row(
                      children: [
                        _SegBtn(
                          label: '相册 (${_albums.length})',
                          selected: _topMode == _PhotosTopMode.albums,
                          onTap: () => _switchTopMode(_PhotosTopMode.albums),
                        ),
                        _SegBtn(
                          label: '时间线',
                          selected: _topMode == _PhotosTopMode.timeline,
                          onTap: () => _switchTopMode(_PhotosTopMode.timeline),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
          ],
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 38,
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: _onSearchChanged,
                    style: const TextStyle(fontSize: 13.5),
                    decoration: InputDecoration(
                      hintText: '搜标题、文件名、备注、标签…',
                      hintStyle:
                          const TextStyle(fontSize: 13, color: YukiColors.muted),
                      prefixIcon: const Icon(Icons.search_rounded,
                          size: 18, color: YukiColors.muted),
                      suffixIcon: _searchCtrl.text.isNotEmpty || _query.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.close_rounded, size: 16),
                              onPressed: () {
                                _searchCtrl.clear();
                                _searchTimer?.cancel();
                                setState(() => _query = '');
                                if (_showWall) _resetWall();
                              },
                            )
                          : null,
                      filled: true,
                      fillColor: YukiColors.paperRaised,
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 0),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: const BorderSide(color: YukiColors.soft),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: const BorderSide(color: YukiColors.soft),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Tooltip(
                message: '排序：${_sortLabel()}',
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: _openSortSheet,
                  child: Container(
                    height: 38,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: YukiColors.paperRaised,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: YukiColors.soft),
                    ),
                    child: const Icon(Icons.sort_rounded,
                        size: 18, color: YukiColors.ink),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: _openFilterSheet,
                child: Container(
                  height: 38,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: _activeFilterCount > 0
                        ? YukiColors.ink
                        : YukiColors.paperRaised,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: _activeFilterCount > 0
                          ? YukiColors.ink
                          : YukiColors.soft,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.tune_rounded,
                        size: 17,
                        color: _activeFilterCount > 0
                            ? YukiColors.paper
                            : YukiColors.ink,
                      ),
                      if (_activeFilterCount > 0) ...[
                        const SizedBox(width: 4),
                        Text(
                          '$_activeFilterCount',
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: YukiColors.paper,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildActiveFilterStrip() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
      decoration: const BoxDecoration(
        color: YukiColors.paper,
        border: Border(bottom: BorderSide(color: YukiColors.softer)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            if (_query.isNotEmpty)
              _ActivePill(
                label: '搜: $_query',
                onRemove: () {
                  _searchCtrl.clear();
                  setState(() => _query = '');
                  if (_showWall) _resetWall();
                },
              ),
            if (_onlyFavorite)
              _ActivePill(
                label: '★ 星标',
                onRemove: () {
                  setState(() => _onlyFavorite = false);
                  if (_showWall) _resetWall();
                },
              ),
            if (_orientation.isNotEmpty)
              _ActivePill(
                label: _kOrientationLabels[_orientation] ?? _orientation,
                onRemove: () {
                  setState(() => _orientation = '');
                  if (_showWall) _resetWall();
                },
              ),
            if (_month.isNotEmpty)
              _ActivePill(
                label: _month,
                onRemove: () {
                  setState(() => _month = '');
                  if (_showWall) _resetWall();
                },
              ),
            for (final t in _filterTags)
              _ActivePill(
                label: '#$t',
                onRemove: () {
                  setState(() => _filterTags.remove(t));
                  if (_showWall) _resetWall();
                },
              ),
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: YukiColors.red,
              ),
              onPressed: _clearAllFilters,
              child: const Text('清空', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
      ),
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
                      style:
                          TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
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
      return const Center(
          child: CircularProgressIndicator(color: YukiColors.red));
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
              OutlinedButton(
                  onPressed: () => _refreshMeta(), child: const Text('重试')),
            ],
          ),
        ),
      );
    }
    if (_albums.isEmpty) {
      return RefreshIndicator(
        onRefresh: () => _refreshMeta(silent: true),
        child: ListView(
          children: const [
            SizedBox(height: 120),
            Center(
              child: Text('还没有相册，点击右下角新建一个吧',
                  style: TextStyle(color: YukiColors.muted)),
            ),
          ],
        ),
      );
    }

    if (!cardMode) {
      return RefreshIndicator(
        onRefresh: () => _refreshMeta(silent: true),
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
                                  imageUrl: widget.appState.api
                                      .absoluteUrl(a.coverUrl!),
                                  memCacheWidth: 160,
                                  fit: BoxFit.cover,
                                  placeholder: (c, u) =>
                                      Container(color: YukiColors.softer),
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
                            if (a.description.trim().isNotEmpty) ...[
                              const SizedBox(height: 2),
                              Text(
                                a.description.trim(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: YukiColors.muted,
                                ),
                              ),
                            ],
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
                      if (loggedIn)
                        PopupMenuButton<String>(
                          icon: const Icon(Icons.more_vert_rounded,
                              size: 19, color: YukiColors.muted),
                          tooltip: '相册操作',
                          onSelected: (v) {
                            if (v == 'edit') {
                              _editAlbumDialog(a);
                            } else if (v == 'zip') {
                              _downloadAlbumZip(a);
                            } else if (v == 'delete') {
                              _deleteAlbum(a);
                            }
                          },
                          itemBuilder: (mCtx) => [
                            const PopupMenuItem(
                                value: 'edit', child: Text('编辑相册')),
                            if (a.imageCount > 0)
                              const PopupMenuItem(
                                  value: 'zip', child: Text('打包下载 ZIP')),
                            const PopupMenuItem(
                              value: 'delete',
                              child: Text('删除相册',
                                  style: TextStyle(color: YukiColors.red)),
                            ),
                          ],
                        )
                      else
                        const Icon(Icons.chevron_right_rounded,
                            color: YukiColors.muted),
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
      onRefresh: () => _refreshMeta(silent: true),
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
                                  imageUrl: widget.appState.api
                                      .absoluteUrl(a.coverUrl!),
                                  memCacheWidth: 480,
                                  fit: BoxFit.cover,
                                  placeholder: (c, u) =>
                                      Container(color: YukiColors.softer),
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
                        Positioned(
                          right: 8,
                          bottom: 8,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 3),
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
                        if (loggedIn)
                          Positioned(
                            top: 6,
                            right: 6,
                            child: Material(
                              color:
                                  YukiColors.paperRaised.withValues(alpha: 0.92),
                              shape: const CircleBorder(),
                              child: PopupMenuButton<String>(
                                padding: EdgeInsets.zero,
                                iconSize: 18,
                                icon: const Icon(Icons.more_horiz_rounded,
                                    size: 18, color: YukiColors.ink),
                                tooltip: '相册操作',
                                onSelected: (v) {
                                  if (v == 'edit') {
                                    _editAlbumDialog(a);
                                  } else if (v == 'zip') {
                                    _downloadAlbumZip(a);
                                  } else if (v == 'delete') {
                                    _deleteAlbum(a);
                                  }
                                },
                                itemBuilder: (mCtx) => [
                                  const PopupMenuItem(
                                      value: 'edit', child: Text('编辑相册')),
                                  if (a.imageCount > 0)
                                    const PopupMenuItem(
                                        value: 'zip', child: Text('打包下载 ZIP')),
                                  const PopupMenuItem(
                                    value: 'delete',
                                    child: Text('删除相册',
                                        style: TextStyle(color: YukiColors.red)),
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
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
                        if (a.description.trim().isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            a.description.trim(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: YukiColors.muted,
                            ),
                          ),
                        ],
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
      return const Center(
          child: CircularProgressIndicator(color: YukiColors.red));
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
        onRefresh: () => _resetWall(silent: true),
        child: ListView(
          children: [
            const SizedBox(height: 120),
            Center(
              child: Text(
                _hasActiveFilter
                    ? '没有符合当前搜索或筛选条件的图片'
                    : '这里还是空的\n点击右下角「上传图片」添加',
                textAlign: TextAlign.center,
                style: const TextStyle(color: YukiColors.muted),
              ),
            ),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: () => _resetWall(silent: true),
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n.metrics.pixels >= n.metrics.maxScrollExtent - 350 &&
              _images.length < _total &&
              !_loadingWall) {
            _loadMore();
          }
          return false;
        },
        child: _showTimelineGroups
            ? _buildTimelineSlivers(listMode)
            : (listMode ? _buildPhotoList() : _buildPhotoGrid()),
      ),
    );
  }

  Widget _buildTimelineSlivers(bool listMode) {
    final groups = _groupByMonth();
    return CustomScrollView(
      slivers: [
        for (final (label, items) in groups) ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 8),
              child: Row(
                children: [
                  Text(
                    label,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${items.length} 张',
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      color: YukiColors.muted,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (listMode)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              sliver: SliverList.separated(
                itemCount: items.length,
                separatorBuilder: (ctx, idx) => const SizedBox(height: 8),
                itemBuilder: (ctx, j) =>
                    _buildPhotoListCard(items[j].$1, items[j].$2),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              sliver: SliverGrid.builder(
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  mainAxisSpacing: 6,
                  crossAxisSpacing: 6,
                ),
                itemCount: items.length,
                itemBuilder: (ctx, j) =>
                    _buildPhotoGridTile(items[j].$1, items[j].$2),
              ),
            ),
        ],
        if (_images.length < _total)
          const SliverToBoxAdapter(
            child: Center(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: YukiColors.red),
              ),
            ),
          ),
        const SliverToBoxAdapter(child: SizedBox(height: 96)),
      ],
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
              child: CircularProgressIndicator(
                  strokeWidth: 2, color: YukiColors.red),
            ),
          );
        }
        return _buildPhotoGridTile(_images[i], i);
      },
    );
  }

  Widget _buildPhotoGridTile(ImageView img, int index) {
    final thumb = img.thumbUrl ?? img.url;
    final full = widget.appState.api.absoluteUrl(img.url);
    final selected = _selectedIds.contains(img.id);
    final loggedIn = widget.appState.isLoggedIn;

    return GestureDetector(
      onTap: () =>
          _selectMode ? _toggleSelectImage(img.id) : _openLightbox(index),
      onLongPress: loggedIn ? () => _toggleSelectImage(img.id) : null,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Stack(
          fit: StackFit.expand,
          children: [
            Container(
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
            if (img.isFavorite)
              Positioned(
                top: 5,
                right: 5,
                child: Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: YukiColors.ink.withValues(alpha: 0.62),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.star_rounded,
                      size: 13, color: Color(0xFFFFCA3A)),
                ),
              ),
            if (img.title.trim().isNotEmpty)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(6, 12, 6, 4),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0x0011100F), Color(0xB811100F)],
                    ),
                  ),
                  child: Text(
                    img.displayTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFFF6F2EA),
                    ),
                  ),
                ),
              ),
            if (_selectMode)
              Positioned.fill(
                child: Container(
                  decoration: BoxDecoration(
                    color: selected
                        ? YukiColors.red.withValues(alpha: 0.22)
                        : Colors.transparent,
                    border: selected
                        ? Border.all(color: YukiColors.red, width: 2.5)
                        : null,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  alignment: Alignment.topLeft,
                  padding: const EdgeInsets.all(6),
                  child: Icon(
                    selected
                        ? Icons.check_circle_rounded
                        : Icons.radio_button_unchecked_rounded,
                    size: 20,
                    color: selected ? YukiColors.red : Colors.white,
                  ),
                ),
              ),
          ],
        ),
      ),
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
              child: CircularProgressIndicator(
                  strokeWidth: 2, color: YukiColors.red),
            ),
          );
        }
        return _buildPhotoListCard(_images[i], i);
      },
    );
  }

  Widget _buildPhotoListCard(ImageView img, int index) {
    final thumb = img.thumbUrl ?? img.url;
    final selected = _selectedIds.contains(img.id);
    final loggedIn = widget.appState.isLoggedIn;
    final dims =
        (img.width != null && img.height != null) ? ' · ${img.width}×${img.height}' : '';

    return Card(
      color: selected
          ? YukiColors.red.withValues(alpha: 0.08)
          : YukiColors.paperRaised,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () =>
            _selectMode ? _toggleSelectImage(img.id) : _openLightbox(index),
        onLongPress: loggedIn ? () => _toggleSelectImage(img.id) : null,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: [
              if (_selectMode)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Icon(
                    selected
                        ? Icons.check_circle_rounded
                        : Icons.radio_button_unchecked_rounded,
                    size: 21,
                    color: selected ? YukiColors.red : YukiColors.muted,
                  ),
                ),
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
                    Row(
                      children: [
                        if (img.isFavorite)
                          const Padding(
                            padding: EdgeInsets.only(right: 4),
                            child: Icon(Icons.star_rounded,
                                size: 15, color: Color(0xFFD99B1C)),
                          ),
                        Expanded(
                          child: Text(
                            img.displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontWeight: FontWeight.w700, fontSize: 13.5),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${fmtBytes(img.size)}$dims · ${fmtTime(img.effectiveDate)}',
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
              if (!_selectMode)
                PopupMenuButton<String>(
                  icon: const Icon(Icons.copy_rounded,
                      size: 18, color: YukiColors.muted),
                  tooltip: '复制链接 / Markdown',
                  onSelected: (v) {
                    final full = widget.appState.api.absoluteUrl(img.url);
                    if (v == 'md') {
                      final safeTitle =
                          img.displayTitle.replaceAll(RegExp(r'[\[\]]'), '');
                      Clipboard.setData(
                          ClipboardData(text: '![$safeTitle]($full)'));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Markdown 引用已复制')),
                      );
                    } else {
                      Clipboard.setData(ClipboardData(text: full));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('公开图片链接已复制')),
                      );
                    }
                  },
                  itemBuilder: (ctx) => const [
                    PopupMenuItem(value: 'url', child: Text('复制直链')),
                    PopupMenuItem(value: 'md', child: Text('复制 Markdown')),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SegBtn extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _SegBtn({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 7),
          decoration: BoxDecoration(
            color: selected ? YukiColors.ink : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: selected ? YukiColors.paper : YukiColors.muted,
            ),
          ),
        ),
      ),
    );
  }
}

class _ActivePill extends StatelessWidget {
  final String label;
  final VoidCallback onRemove;

  const _ActivePill({required this.label, required this.onRemove});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Container(
        padding: const EdgeInsets.fromLTRB(9, 4, 4, 4),
        decoration: BoxDecoration(
          color: YukiColors.paperRaised,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: YukiColors.soft),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label,
                style: const TextStyle(fontSize: 12, color: YukiColors.ink)),
            const SizedBox(width: 2),
            InkWell(
              borderRadius: BorderRadius.circular(999),
              onTap: onRemove,
              child: const Padding(
                padding: EdgeInsets.all(2),
                child: Icon(Icons.close_rounded,
                    size: 13, color: YukiColors.muted),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PhotoLightboxScreen extends StatefulWidget {
  final AppState appState;
  final List<AlbumView> albums;
  final List<ImageView> images;
  final int total;
  final int initialIndex;
  final Future<List<ImageView>> Function() onLoadMore;
  final VoidCallback onChanged;

  const _PhotoLightboxScreen({
    required this.appState,
    required this.albums,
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
      const SnackBar(content: Text('公开图片直链已复制')),
    );
  }

  Future<void> _copyMarkdown() async {
    final full = widget.appState.api.absoluteUrl(_current.url);
    final safeTitle = _current.displayTitle.replaceAll(RegExp(r'[\[\]]'), '');
    await Clipboard.setData(ClipboardData(text: '![$safeTitle]($full)'));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Markdown 引用已复制')),
    );
  }

  Future<void> _toggleFavorite() async {
    final target = _current;
    final targetIdx = _index;
    final next = !target.isFavorite;
    setState(() => _items[targetIdx] = target.copyWith(isFavorite: next));
    try {
      await widget.appState.api
          .updateImageMeta(id: target.id, isFavorite: next);
      widget.onChanged();
    } catch (e) {
      if (!mounted) return;
      setState(() => _items[targetIdx] = target);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('更新星标失败：$e')),
      );
    }
  }

  Future<void> _downloadImage() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final saved = await DownloadService.downloadFile(
        context: context,
        api: widget.appState.api,
        url: widget.appState.api.absoluteUrl(_current.url),
        filename: _current.origName,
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
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _setAsAlbumCover() async {
    final target = _current;
    try {
      await widget.appState.api.updateAlbum(
        id: target.albumId,
        coverImageId: target.id,
      );
      widget.onChanged();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已设为相册「${target.albumName}」封面')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('设置封面失败：$e')),
      );
    }
  }

  Future<void> _openInfoEditSheet() async {
    final target = _current;
    final targetIdx = _index;
    final loggedIn = widget.appState.isLoggedIn;

    final titleCtrl = TextEditingController(text: target.title);
    final descCtrl = TextEditingController(text: target.description);
    final tagsCtrl = TextEditingController(text: target.tags.join(', '));
    var selectedAlbumId = target.albumId;
    var isFav = target.isFavorite;
    var takenAt = target.takenAt;
    var clearTaken = false;
    var saving = false;

    final updated = await showModalBottomSheet<ImageView>(
      context: context,
      isScrollControlled: true,
      backgroundColor: YukiColors.paperRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setSheet) => SafeArea(
          child: Padding(
            padding: EdgeInsets.only(
              left: 16,
              right: 16,
              top: 12,
              bottom: MediaQuery.of(ctx).viewInsets.bottom + 14,
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(ctx).size.height * 0.82,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.info_outline_rounded,
                            size: 19, color: YukiColors.red),
                        const SizedBox(width: 8),
                        Text(
                          loggedIn ? '图片详情与编辑' : '图片详情',
                          style: const TextStyle(
                              fontSize: 16, fontWeight: FontWeight.w800),
                        ),
                        const Spacer(),
                        IconButton(
                          icon: const Icon(Icons.close_rounded, size: 19),
                          onPressed: () => Navigator.of(ctx).pop(),
                        ),
                      ],
                    ),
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
                          _SpecLine(label: '原文件名', value: target.origName),
                          if (target.width != null && target.height != null)
                            _SpecLine(
                                label: '分辨率',
                                value: '${target.width} × ${target.height}'),
                          _SpecLine(label: '大小', value: fmtBytes(target.size)),
                          _SpecLine(
                              label: '上传时间', value: fmtTime(target.createdAt)),
                          if (target.takenAt != null)
                            _SpecLine(
                                label: '拍摄时间', value: fmtTime(target.takenAt)),
                          _SpecLine(label: '所属相册', value: target.albumName),
                        ],
                      ),
                    ),
                    if (loggedIn) ...[
                      const SizedBox(height: 14),
                      TextField(
                        controller: titleCtrl,
                        maxLength: 160,
                        decoration: const InputDecoration(
                          labelText: '自定义名称（不改公开链接）',
                          hintText: '例如：2025国际ACM比赛',
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: descCtrl,
                        maxLines: 3,
                        maxLength: 2000,
                        decoration: const InputDecoration(
                          labelText: '备注 / 描述',
                          hintText: '记录拍摄背景、地点或人物…',
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () async {
                                final now = takenAt?.toLocal() ?? DateTime.now();
                                final date = await showDatePicker(
                                  context: innerCtx,
                                  initialDate: now,
                                  firstDate: DateTime(1990),
                                  lastDate: DateTime(2100),
                                );
                                if (date == null || !innerCtx.mounted) return;
                                final time = await showTimePicker(
                                  context: innerCtx,
                                  initialTime: TimeOfDay.fromDateTime(now),
                                );
                                final picked = DateTime(
                                  date.year,
                                  date.month,
                                  date.day,
                                  time?.hour ?? 0,
                                  time?.minute ?? 0,
                                );
                                setSheet(() {
                                  takenAt = picked.toUtc();
                                  clearTaken = false;
                                });
                              },
                              icon: const Icon(Icons.calendar_today_rounded,
                                  size: 15),
                              label: Text(
                                takenAt != null
                                    ? '拍摄：${fmtTime(takenAt)}'
                                    : '设置拍摄时间',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                          if (takenAt != null) ...[
                            const SizedBox(width: 6),
                            TextButton(
                              onPressed: () => setSheet(() {
                                takenAt = null;
                                clearTaken = true;
                              }),
                              child: const Text('清空'),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (widget.albums.any((a) => a.id == selectedAlbumId))
                        DropdownButtonFormField<String>(
                          initialValue: selectedAlbumId,
                          decoration: const InputDecoration(labelText: '所属相册'),
                          items: [
                            for (final a in widget.albums)
                              DropdownMenuItem(
                                value: a.id,
                                child: Text(a.name,
                                    overflow: TextOverflow.ellipsis),
                              ),
                          ],
                          onChanged: (v) {
                            if (v != null) setSheet(() => selectedAlbumId = v);
                          },
                        ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: tagsCtrl,
                        decoration: const InputDecoration(
                          labelText: '标签（逗号分隔）',
                          hintText: 'ACM, 获奖',
                        ),
                      ),
                      const SizedBox(height: 6),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('设为星标精选'),
                        value: isFav,
                        activeTrackColor: YukiColors.red,
                        onChanged: (v) => setSheet(() => isFav = v),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          onPressed: saving
                              ? null
                              : () async {
                                  setSheet(() => saving = true);
                                  try {
                                    final metaRes = await widget.appState.api
                                        .updateImageMeta(
                                      id: target.id,
                                      title: titleCtrl.text.trim(),
                                      description: descCtrl.text.trim(),
                                      takenAt: clearTaken ? null : takenAt,
                                      clearTakenAt: clearTaken,
                                      isFavorite: isFav,
                                      albumId: selectedAlbumId != target.albumId
                                          ? selectedAlbumId
                                          : null,
                                    );
                                    final tagList = tagsCtrl.text
                                        .split(RegExp(r'[,，]'))
                                        .map((s) => s.trim())
                                        .where((s) => s.isNotEmpty)
                                        .toList();
                                    final savedTags = await widget.appState.api
                                        .setImageTags(target.id, tagList);
                                    final merged =
                                        metaRes.copyWith(tags: savedTags);
                                    if (ctx.mounted) {
                                      Navigator.of(ctx).pop(merged);
                                    }
                                  } catch (e) {
                                    setSheet(() => saving = false);
                                    if (innerCtx.mounted) {
                                      ScaffoldMessenger.of(innerCtx)
                                          .showSnackBar(
                                        SnackBar(content: Text('保存失败：$e')),
                                      );
                                    }
                                  }
                                },
                          child: Text(saving ? '保存中…' : '保存修改'),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    titleCtrl.dispose();
    descCtrl.dispose();
    tagsCtrl.dispose();

    if (updated == null || !mounted) return;
    if (targetIdx < _items.length && _items[targetIdx].id == target.id) {
      setState(() => _items[targetIdx] = updated);
    }
    widget.onChanged();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('图片信息已更新')),
    );
  }

  Future<void> _deleteImage() async {
    final target = _current;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: YukiColors.paperRaised,
        title: const Text('删除图片'),
        content: Text(
            '从图床删除「${target.displayTitle}」？公开链接会立即失效，私有存储里的同名文件不受影响。'),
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
      if (idx >= 0) _items.removeAt(idx);
      if (_items.isEmpty) {
        Navigator.of(context).pop();
        return;
      }
      final nextIdx = _index.clamp(0, _items.length - 1);
      setState(() => _index = nextIdx);
      WidgetsBinding.instance.addPostFrameCallback((ts) {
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
    final dims = (img.width != null && img.height != null)
        ? ' · ${img.width}×${img.height}'
        : '';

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
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                  child: Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back_rounded,
                            color: YukiColors.paper),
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
                        tooltip: '复制直链',
                        icon: const Icon(Icons.copy_rounded,
                            color: YukiColors.paper, size: 20),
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
                            : const Icon(Icons.download_rounded,
                                color: YukiColors.paper, size: 21),
                        onPressed: _saving ? null : _downloadImage,
                      ),
                      if (loggedIn)
                        IconButton(
                          tooltip: img.isFavorite ? '取消星标' : '加星标',
                          icon: Icon(
                            img.isFavorite
                                ? Icons.star_rounded
                                : Icons.star_outline_rounded,
                            color: img.isFavorite
                                ? const Color(0xFFFFCA3A)
                                : YukiColors.paper,
                            size: 21,
                          ),
                          onPressed: _toggleFavorite,
                        ),
                      IconButton(
                        tooltip: loggedIn ? '详情与编辑' : '图片信息',
                        icon: const Icon(Icons.info_outline_rounded,
                            color: YukiColors.paper, size: 20),
                        onPressed: _openInfoEditSheet,
                      ),
                      PopupMenuButton<String>(
                        tooltip: '更多操作',
                        icon: const Icon(Icons.more_vert_rounded,
                            color: YukiColors.paper, size: 20),
                        onSelected: (v) {
                          if (v == 'md') {
                            _copyMarkdown();
                          } else if (v == 'cover') {
                            _setAsAlbumCover();
                          } else if (v == 'delete') {
                            _deleteImage();
                          }
                        },
                        itemBuilder: (mCtx) => [
                          const PopupMenuItem(
                              value: 'md', child: Text('复制 Markdown 引用')),
                          if (loggedIn)
                            const PopupMenuItem(
                                value: 'cover', child: Text('设为所属相册封面')),
                          if (loggedIn)
                            const PopupMenuItem(
                              value: 'delete',
                              child: Text('删除图片',
                                  style: TextStyle(color: YukiColors.red)),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),

          // 底部标题、描述、元数据与标签
          AnimatedPositioned(
            duration: const Duration(milliseconds: 200),
            bottom: _showChrome ? 0 : -200,
            left: 0,
            right: 0,
            child: Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: [Color(0xDD0E0D0C), Color(0x000E0D0C)],
                ),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 20, 16, 14),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        img.displayTitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: YukiColors.paper,
                          fontWeight: FontWeight.w700,
                          fontSize: 15,
                        ),
                      ),
                      if (img.title.trim().isNotEmpty &&
                          img.title.trim() != img.origName) ...[
                        const SizedBox(height: 2),
                        Text(
                          img.origName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: Color(0xFF8F897F),
                          ),
                        ),
                      ],
                      if (img.description.trim().isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          img.description,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12.5,
                            color: Color(0xFFD2C9BA),
                          ),
                        ),
                      ],
                      const SizedBox(height: 4),
                      Text(
                        '${fmtBytes(img.size)}$dims · ${fmtTime(img.effectiveDate)} · ${img.albumName}',
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          color: Color(0xFFB5AEA3),
                        ),
                      ),
                      if (img.tags.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: img.tags.map((t) {
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 9, vertical: 3),
                              decoration: BoxDecoration(
                                color: YukiColors.paper.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color:
                                      YukiColors.paper.withValues(alpha: 0.28),
                                ),
                              ),
                              child: Text(
                                '#$t',
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  color: YukiColors.paper,
                                ),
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

class _SpecLine extends StatelessWidget {
  final String label;
  final String value;

  const _SpecLine({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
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
