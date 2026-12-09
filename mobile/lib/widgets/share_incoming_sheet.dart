import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/models.dart';
import '../services/api_client.dart';
import '../services/app_state.dart';
import '../services/format.dart';
import '../services/upload_planner.dart';
import '../theme.dart';
import 'cloud_dir_picker_dialog.dart';

const int _kMaxGuestFileBytes = 50 * 1024 * 1024;

/// Android 系统「分享到 YukiPan」接收弹窗：
/// 支持一键上传到私有存储（可视化选择云端目录）、公开图床（可选/新建相册与标签）或访客空间（已登录可绑定/新建命名密钥，未登录使用 8 位访客密钥）。
Future<void> showIncomingShareSheet(
  BuildContext context, {
  required AppState appState,
  required List<LocalUploadItem> items,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: YukiColors.paperRaised,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (ctx) => _IncomingShareSheet(appState: appState, items: items),
  );
}

enum _ShareDest { gallery, privateSpace, guest }

enum _AdminGuestKeyMode { none, existing, createNew }

class _IncomingShareSheet extends StatefulWidget {
  final AppState appState;
  final List<LocalUploadItem> items;

  const _IncomingShareSheet({
    required this.appState,
    required this.items,
  });

  @override
  State<_IncomingShareSheet> createState() => _IncomingShareSheetState();
}

class _IncomingShareSheetState extends State<_IncomingShareSheet> {
  late _ShareDest _dest;
  List<AlbumView> _albums = [];
  List<GuestKeyView> _activeKeys = [];
  String _selectedAlbumId = '';
  bool _createNewAlbum = false;
  final _newAlbumCtrl = TextEditingController();
  final _tagsCtrl = TextEditingController();

  String _privateDir = '';

  // 已登录用户上传到访客空间时的密钥绑定选项
  _AdminGuestKeyMode _adminKeyMode = _AdminGuestKeyMode.none;
  String? _selectedGuestKeyId;
  String _newKeyTtl = '1h';
  final _newKeyNoteCtrl = TextEditingController();

  // 未登录用户临时密钥输入
  final _guestCodeCtrl = TextEditingController();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final allImages = widget.items.every((e) => isImageName(e.name));
    if (widget.appState.isLoggedIn) {
      _dest = allImages ? _ShareDest.gallery : _ShareDest.privateSpace;
      _loadRemoteOptions();
    } else {
      _dest = _ShareDest.guest;
    }
    if (widget.appState.guestKey != null) {
      _guestCodeCtrl.text = groupGuestCode(widget.appState.guestKey!);
    }
  }

  @override
  void dispose() {
    _newAlbumCtrl.dispose();
    _tagsCtrl.dispose();
    _newKeyNoteCtrl.dispose();
    _guestCodeCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadRemoteOptions() async {
    try {
      final results = await Future.wait([
        widget.appState.api.listAlbums(),
        widget.appState.api.listGuestKeys(),
      ]);
      if (!mounted) return;
      final albums = results[0] as List<AlbumView>;
      final keys = (results[1] as List<GuestKeyView>)
          .where((k) => k.status == 'active')
          .toList();
      setState(() {
        _albums = albums;
        _activeKeys = keys;
        if (keys.isNotEmpty) {
          _selectedGuestKeyId = keys.first.id;
        }
      });
    } catch (_) {}
  }

  Future<void> _pickPrivateDir() async {
    final chosen = await showCloudDirPicker(
      context,
      appState: widget.appState,
      initialDir: _privateDir,
      title: '选择私有存储目标目录',
      confirmLabel: '保存到此目录',
    );
    if (chosen != null && mounted) {
      setState(() => _privateDir = chosen);
    }
  }

  Future<void> _startUpload() async {
    setState(() => _busy = true);
    try {
      if (_dest == _ShareDest.privateSpace) {
        final summary = await UploadPlanner.uploadToPrivate(
          context: context,
          appState: widget.appState,
          baseDir: _privateDir,
          rawItems: widget.items,
        );
        if (mounted && summary != null) {
          Navigator.of(context).pop();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已上传到私有存储：${summary.describe()}')),
          );
        }
      } else if (_dest == _ShareDest.gallery) {
        if (_createNewAlbum && _newAlbumCtrl.text.trim().isEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('请输入新相册名称')),
          );
          return;
        }
        final tags = _tagsCtrl.text
            .split(RegExp(r'[,，]'))
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList();
        final summary = await UploadPlanner.uploadToGallery(
          context: context,
          appState: widget.appState,
          rawItems: widget.items,
          existingAlbumId:
              !_createNewAlbum && _selectedAlbumId.isNotEmpty ? _selectedAlbumId : null,
          newAlbumName: _createNewAlbum ? _newAlbumCtrl.text.trim() : null,
          tags: tags,
        );
        if (mounted && summary != null) {
          Navigator.of(context).pop();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已上传到图床：${summary.describe()}')),
          );
        }
      } else if (widget.appState.isLoggedIn) {
        await _uploadGuestAsAdmin();
      } else {
        await _uploadGuestWithKey();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('上传失败：$e')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _uploadGuestAsAdmin() async {
    String? bindKeyId;
    String? createdKeyCode;
    if (_adminKeyMode == _AdminGuestKeyMode.existing) {
      if (_selectedGuestKeyId == null || _selectedGuestKeyId!.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请选择要绑定的有效临时密钥')),
        );
        return;
      }
      bindKeyId = _selectedGuestKeyId;
    } else if (_adminKeyMode == _AdminGuestKeyMode.createNew) {
      final created = await widget.appState.api.createGuestKey(
        ttl: _newKeyTtl,
        note: _newKeyNoteCtrl.text.trim().isEmpty ? null : _newKeyNoteCtrl.text.trim(),
      );
      bindKeyId = created.id;
      createdKeyCode = created.code;
    }

    final uploadedUrls = <String>[];
    var skippedLarge = 0;
    var failed = 0;

    for (final item in widget.items) {
      if (item.size > _kMaxGuestFileBytes) {
        skippedLarge++;
        continue;
      }
      final task = widget.appState.addUploadTask(
        displayName: item.name,
        spaceLabel: '访客',
        size: item.size,
      );
      task.phase = UploadTaskPhase.uploading;
      task.cancelToken = CancelToken();
      widget.appState.notifyUploadUpdate();
      try {
        final res = await widget.appState.api.adminUploadGuest(
          localPath: item.localPath,
          filename: item.name,
          keyId: bindKeyId,
          cancelToken: task.cancelToken,
          onProgress: (s, t) {
            if (t > 0) {
              task.progress = s / t;
              widget.appState.notifyUploadUpdate();
            }
          },
        );
        task.phase = UploadTaskPhase.done;
        task.progress = 1.0;
        widget.appState.notifyUploadUpdate();
        uploadedUrls.add(widget.appState.api.absoluteUrl(res.url));
      } catch (e) {
        task.phase = UploadTaskPhase.error;
        task.error = e.toString();
        widget.appState.notifyUploadUpdate();
        failed++;
      }
    }

    widget.appState.bumpGuestRevision();
    await widget.appState.refreshQuota();

    if (!mounted) return;
    Navigator.of(context).pop();
    if (uploadedUrls.isNotEmpty) {
      final clipText = createdKeyCode != null
          ? '访客密钥：${groupGuestCode(createdKeyCode)}\n${uploadedUrls.join('\n')}'
          : uploadedUrls.join('\n');
      await Clipboard.setData(ClipboardData(text: clipText));
      if (!mounted) return;
      final extra = <String>[];
      if (createdKeyCode != null) extra.add('新密钥 ${groupGuestCode(createdKeyCode)}');
      if (skippedLarge > 0) extra.add('跳过 $skippedLarge 个超50MB文件');
      if (failed > 0) extra.add('失败 $failed 个');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已上传 ${uploadedUrls.length} 个到访客空间，链接已复制'
            '${extra.isEmpty ? '' : '（${extra.join('，')}）'}',
          ),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(skippedLarge > 0
              ? '文件超过访客 50MB 限制，未上传'
              : '上传失败 ($failed 个)'),
        ),
      );
    }
  }

  Future<void> _uploadGuestWithKey() async {
    final code = normalizeGuestCode(_guestCodeCtrl.text);
    if (code.length != 8) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请输入 8 位访客临时密钥')),
      );
      return;
    }
    final (exp, note) = await widget.appState.api.verifyGuestKey(code);
    await widget.appState.saveGuestKey(code, exp, note: note);

    final uploadedUrls = <String>[];
    var skippedLarge = 0;
    var failed = 0;
    var keyExpired = false;

    for (final item in widget.items) {
      if (item.size > _kMaxGuestFileBytes) {
        skippedLarge++;
        continue;
      }
      final task = widget.appState.addUploadTask(
        displayName: item.name,
        spaceLabel: '访客',
        size: item.size,
      );
      task.phase = UploadTaskPhase.uploading;
      task.cancelToken = CancelToken();
      widget.appState.notifyUploadUpdate();
      try {
        final res = await widget.appState.api.uploadGuest(
          keyCode: code,
          localPath: item.localPath,
          filename: item.name,
          cancelToken: task.cancelToken,
          onProgress: (s, t) {
            if (t > 0) {
              task.progress = s / t;
              widget.appState.notifyUploadUpdate();
            }
          },
        );
        task.phase = UploadTaskPhase.done;
        task.progress = 1.0;
        widget.appState.notifyUploadUpdate();
        uploadedUrls.add(widget.appState.api.absoluteUrl(res.url));
      } on ApiException catch (e) {
        task.phase = UploadTaskPhase.error;
        task.error = e.message;
        widget.appState.notifyUploadUpdate();
        failed++;
        if (e.status == 403) {
          keyExpired = true;
          await widget.appState.clearGuestKey();
          break;
        }
      } catch (e) {
        task.phase = UploadTaskPhase.error;
        task.error = e.toString();
        widget.appState.notifyUploadUpdate();
        failed++;
      }
    }

    widget.appState.bumpGuestRevision();
    if (!mounted) return;
    Navigator.of(context).pop();
    if (uploadedUrls.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: uploadedUrls.join('\n')));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已上传 ${uploadedUrls.length} 个到访客空间，链接已复制'
            '${failed > 0 ? '（失败 $failed 个）' : ''}',
          ),
        ),
      );
    } else if (keyExpired) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('访客密钥已失效或被吊销')),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(skippedLarge > 0
              ? '文件超过访客 50MB 限制，未上传'
              : '上传失败 ($failed 个)'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final totalSize = widget.items.fold<int>(0, (sum, e) => sum + e.size);
    final customAlbums = _albums.where((a) => !a.isDefault).toList();
    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        16,
        16,
        16 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.share_rounded, color: YukiColors.red, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '收到分享：${widget.items.length} 个文件 (${fmtBytes(totalSize)})',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              widget.items.take(3).map((e) => e.name).join('、') +
                  (widget.items.length > 3 ? ' 等' : ''),
              style: const TextStyle(fontSize: 12.5, color: YukiColors.muted),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<_ShareDest>(
                segments: [
                  if (widget.appState.isLoggedIn)
                    const ButtonSegment(
                      value: _ShareDest.gallery,
                      label: Text('图床'),
                      icon: Icon(Icons.photo_library_outlined, size: 16),
                    ),
                  if (widget.appState.isLoggedIn)
                    const ButtonSegment(
                      value: _ShareDest.privateSpace,
                      label: Text('私有'),
                      icon: Icon(Icons.folder_outlined, size: 16),
                    ),
                  const ButtonSegment(
                    value: _ShareDest.guest,
                    label: Text('访客'),
                    icon: Icon(Icons.vpn_key_outlined, size: 16),
                  ),
                ],
                selected: {_dest},
                onSelectionChanged: (s) => setState(() => _dest = s.first),
              ),
            ),
            const SizedBox(height: 14),
            if (_dest == _ShareDest.gallery) ...[
              Row(
                children: [
                  ChoiceChip(
                    label: const Text('已有相册'),
                    selected: !_createNewAlbum,
                    onSelected: (_) => setState(() => _createNewAlbum = false),
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: const Text('新建相册'),
                    selected: _createNewAlbum,
                    onSelected: (_) => setState(() => _createNewAlbum = true),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (!_createNewAlbum)
                DropdownButtonFormField<String>(
                  initialValue: _selectedAlbumId,
                  decoration: const InputDecoration(labelText: '目标相册'),
                  items: [
                    const DropdownMenuItem(value: '', child: Text('默认相册')),
                    ...customAlbums.map((a) => DropdownMenuItem(
                          value: a.id,
                          child: Text(a.name),
                        )),
                  ],
                  onChanged: (v) => setState(() => _selectedAlbumId = v ?? ''),
                )
              else
                TextField(
                  controller: _newAlbumCtrl,
                  decoration: const InputDecoration(
                    labelText: '新相册名称',
                    hintText: '输入相册名',
                  ),
                ),
              const SizedBox(height: 10),
              TextField(
                controller: _tagsCtrl,
                decoration: const InputDecoration(
                  labelText: '标签（逗号分隔，可空）',
                  hintText: '风景, 手机随拍',
                ),
              ),
            ] else if (_dest == _ShareDest.privateSpace) ...[
              const Text(
                '目标云端目录',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: YukiColors.muted),
              ),
              const SizedBox(height: 6),
              InkWell(
                onTap: _busy ? null : _pickPrivateDir,
                borderRadius: BorderRadius.circular(10),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                  decoration: BoxDecoration(
                    color: YukiColors.paper,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: YukiColors.soft),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.folder_rounded, color: YukiColors.red, size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _privateDir.isEmpty ? '/ (根目录)' : '/$_privateDir',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const Text(
                        '选择目录',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: YukiColors.blue,
                        ),
                      ),
                      const SizedBox(width: 2),
                      const Icon(Icons.chevron_right, size: 18, color: YukiColors.blue),
                    ],
                  ),
                ),
              ),
            ] else if (widget.appState.isLoggedIn) ...[
              const Text(
                '访客密钥绑定（单文件 ≤ 50 MB）',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: YukiColors.muted),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  ChoiceChip(
                    label: const Text('仅免密直链 (24h)'),
                    selected: _adminKeyMode == _AdminGuestKeyMode.none,
                    onSelected: (_) => setState(() => _adminKeyMode = _AdminGuestKeyMode.none),
                  ),
                  if (_activeKeys.isNotEmpty)
                    ChoiceChip(
                      label: const Text('绑定已有密钥'),
                      selected: _adminKeyMode == _AdminGuestKeyMode.existing,
                      onSelected: (_) => setState(() => _adminKeyMode = _AdminGuestKeyMode.existing),
                    ),
                  ChoiceChip(
                    label: const Text('新建密钥并绑定'),
                    selected: _adminKeyMode == _AdminGuestKeyMode.createNew,
                    onSelected: (_) => setState(() => _adminKeyMode = _AdminGuestKeyMode.createNew),
                  ),
                ],
              ),
              if (_adminKeyMode == _AdminGuestKeyMode.existing && _activeKeys.isNotEmpty) ...[
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  initialValue: _selectedGuestKeyId,
                  decoration: const InputDecoration(labelText: '选择有效临时密钥'),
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
                  onChanged: (v) => setState(() => _selectedGuestKeyId = v),
                ),
              ],
              if (_adminKeyMode == _AdminGuestKeyMode.createNew) ...[
                const SizedBox(height: 10),
                TextField(
                  controller: _newKeyNoteCtrl,
                  decoration: const InputDecoration(
                    labelText: '新密钥名称（如：给朋友发照片）',
                    hintText: '便于后续区分与管理',
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final pair in const [('30m', '30 分钟'), ('1h', '1 小时'), ('24h', '24 小时')])
                      ChoiceChip(
                        label: Text(pair.$2),
                        selected: _newKeyTtl == pair.$1,
                        onSelected: (_) => setState(() => _newKeyTtl = pair.$1),
                      ),
                  ],
                ),
              ],
            ] else ...[
              TextField(
                controller: _guestCodeCtrl,
                textCapitalization: TextCapitalization.characters,
                decoration: const InputDecoration(
                  labelText: '访客 8 位临时密钥',
                  hintText: 'XXXX-XXXX',
                ),
              ),
            ],
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _busy ? null : _startUpload,
                icon: const Icon(Icons.cloud_upload_outlined),
                label: Text(_busy ? '处理中…' : '开始检查并上传'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
