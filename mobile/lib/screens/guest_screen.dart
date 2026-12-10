import 'dart:io';

import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import '../services/api_client.dart';
import '../services/app_state.dart';
import '../services/format.dart';
import '../theme.dart';
import '../widgets/countdown_text.dart';
import 'login_screen.dart';
import 'phone_album_picker_screen.dart';
import 'settings_screen.dart';

const int _kGuestMaxFileBytes = 50 * 1024 * 1024;

enum _ManageSubTab { files, keys }

enum _AdminKeyChoice { none, existing, createNew }

/// 访客空间：
/// - 已登录用户默认直达管理视图（「访客文件」|「临时密钥」双栏切换），可随时从右上角菜单切换「访客门禁视角」体验访客端。
/// - 支持命名与重命名临时密钥、为访客文件绑定/换绑/解绑密钥、管理员直传文件到访客空间。
/// - 未登录访客输入 8 位密钥后可见该密钥名称、倒计时、名下全部绑定文件（含私有分享）并直接上传。
class GuestScreen extends StatefulWidget {
  final AppState appState;

  const GuestScreen({super.key, required this.appState});

  @override
  State<GuestScreen> createState() => _GuestScreenState();
}

class _GuestScreenState extends State<GuestScreen> {
  bool _guestPreviewMode = false;
  _ManageSubTab _subTab = _ManageSubTab.files;

  String? _lastUserId;
  String _lastBaseUrl = '';
  int _lastGuestRev = 0;

  // 访客端状态
  final _codeCtrl = TextEditingController();
  bool _verifying = false;
  String? _gateError;
  bool _loadingKeyFiles = false;
  List<GuestKeyFileView> _keyFiles = [];
  final List<_GuestUpTask> _activeUploads = [];

  // 管理端状态
  List<GuestKeyView> _keys = [];
  bool _loadingKeys = false;
  String _issueTtl = '1h';
  final _noteCtrl = TextEditingController();
  bool _issuingKey = false;
  GuestKeyView? _justCreatedKey;

  List<GuestView> _manageItems = [];
  int _manageTotal = 0;
  int _managePage = 1;
  bool _loadingList = false;

  @override
  void initState() {
    super.initState();
    _lastUserId = widget.appState.user?.id;
    _lastBaseUrl = widget.appState.api.baseUrl;
    _lastGuestRev = widget.appState.guestRevision;
    widget.appState.addListener(_onAppStateChange);
    if (widget.appState.isLoggedIn) {
      _loadManageData(page: 1);
    } else if (widget.appState.guestKey != null &&
        widget.appState.guestKey!.isNotEmpty) {
      _loadKeyFiles();
    }
  }

  @override
  void dispose() {
    widget.appState.removeListener(_onAppStateChange);
    _codeCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  void _onAppStateChange() {
    final uid = widget.appState.user?.id;
    final baseUrl = widget.appState.api.baseUrl;
    final rev = widget.appState.guestRevision;
    final userChanged = uid != _lastUserId;
    final baseChanged = baseUrl != _lastBaseUrl;
    final revChanged = rev != _lastGuestRev;
    _lastUserId = uid;
    _lastBaseUrl = baseUrl;
    _lastGuestRev = rev;

    if (!widget.appState.isLoggedIn) {
      if (_keys.isNotEmpty || _manageItems.isNotEmpty || _guestPreviewMode) {
        setState(() {
          _guestPreviewMode = false;
          _keys = [];
          _manageItems = [];
          _manageTotal = 0;
          _justCreatedKey = null;
        });
      }
      if ((baseChanged || revChanged) &&
          widget.appState.guestKey != null &&
          widget.appState.guestKey!.isNotEmpty) {
        _loadKeyFiles();
      }
      return;
    }

    if (userChanged || baseChanged) {
      setState(() {
        _guestPreviewMode = false;
        _justCreatedKey = null;
      });
      _loadManageData(page: 1);
    } else if (revChanged) {
      _loadManageData(page: _managePage, silent: true);
      if (widget.appState.guestKey != null && widget.appState.guestKey!.isNotEmpty) {
        _loadKeyFiles(silent: true);
      }
    }
  }

  Future<void> _loadManageData({int page = 1, bool silent = false}) async {
    if (!widget.appState.isLoggedIn) return;
    await Future.wait([
      _loadKeys(silent: silent),
      _loadList(page, silent: silent),
    ]);
  }

  Future<void> _loadKeys({bool silent = false}) async {
    if (!silent) setState(() => _loadingKeys = true);
    try {
      final list = await widget.appState.api.listGuestKeys();
      if (mounted) setState(() => _keys = list);
    } catch (e) {
      if (mounted && !silent) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('加载密钥失败：$e')),
        );
      }
    } finally {
      if (mounted && !silent) setState(() => _loadingKeys = false);
    }
  }

  Future<void> _loadList(int page, {bool silent = false}) async {
    if (!silent) setState(() => _loadingList = true);
    try {
      final data = await widget.appState.api.listGuestFiles(page: page, perPage: 20);
      if (!mounted) return;
      setState(() {
        _manageItems = data.items;
        _manageTotal = data.total;
        _managePage = data.page;
      });
    } catch (e) {
      if (mounted && !silent) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('加载访客文件失败：$e')),
        );
      }
    } finally {
      if (mounted && !silent) setState(() => _loadingList = false);
    }
  }

  Future<void> _loadKeyFiles({bool silent = false}) async {
    final code = widget.appState.guestKey;
    if (code == null || code.isEmpty) return;
    if (!silent) setState(() => _loadingKeyFiles = true);
    try {
      final resp = await widget.appState.api.listGuestKeyFiles(code);
      if (!mounted) return;
      await widget.appState.saveGuestKey(code, resp.expiresAt, note: resp.note);
      if (!mounted) return;
      setState(() => _keyFiles = resp.items);
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.status == 403) {
        await widget.appState.clearGuestKey();
        if (mounted) {
          setState(() {
            _keyFiles = [];
            _gateError = e.message;
          });
        }
      }
    } catch (_) {
    } finally {
      if (mounted && !silent) setState(() => _loadingKeyFiles = false);
    }
  }

  Future<void> _verifyAndEnter() async {
    final code = normalizeGuestCode(_codeCtrl.text);
    if (code.length != 8) {
      setState(() => _gateError = '临时密钥是 8 位短码');
      return;
    }
    setState(() {
      _verifying = true;
      _gateError = null;
    });
    try {
      final (exp, note) = await widget.appState.api.verifyGuestKey(code);
      await widget.appState.saveGuestKey(code, exp, note: note);
      _codeCtrl.clear();
      await _loadKeyFiles();
    } catch (e) {
      if (mounted) setState(() => _gateError = e.toString());
    } finally {
      if (mounted) setState(() => _verifying = false);
    }
  }

  Future<void> _pickAndGuestUpload({required bool fromGallery}) async {
    final key = widget.appState.guestKey;
    if (key == null || key.isEmpty) return;

    List<LocalUploadItem> items = [];
    if (fromGallery) {
      final picked = await pickFromPhoneGallery(context, imagesOnly: true);
      if (picked != null) items = picked.items;
    } else {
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
    }
    if (items.isEmpty || !mounted) return;

    for (final item in items) {
      final task = _GuestUpTask(name: item.name, size: item.size);
      if (item.size > _kGuestMaxFileBytes) {
        task.error = '超过 50MB，访客空间放不下';
        setState(() => _activeUploads.insert(0, task));
        continue;
      }
      setState(() => _activeUploads.insert(0, task));
      task.cancelToken = CancelToken();
      try {
        await widget.appState.api.uploadGuest(
          keyCode: key,
          localPath: item.localPath,
          filename: item.name,
          cancelToken: task.cancelToken,
          onProgress: (sent, total) {
            if (!mounted || total <= 0) return;
            setState(() => task.progress = sent / total);
          },
        );
        if (!mounted) return;
        setState(() => _activeUploads.remove(task));
        await _loadKeyFiles();
        if (widget.appState.isLoggedIn) {
          _loadManageData(page: 1);
        }
      } on ApiException catch (e) {
        if (!mounted) return;
        if (e.status == 403) {
          setState(() {
            task.error = '密钥已失效';
            _gateError = e.message;
          });
          await widget.appState.clearGuestKey();
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('密钥已失效或被吊销，请重新输入')),
            );
          }
          break;
        } else {
          setState(() => task.error = e.message);
        }
      } catch (e) {
        if (mounted) setState(() => task.error = e.toString());
      }
    }
  }

  /// 管理员直传文件到访客空间（桌面端直接选文件，移动端支持相册或文件；可选仅免密直链 / 绑定已有密钥 / 新建命名密钥）
  Future<void> _openAdminUploadFlow() async {
    final isMobile = Platform.isAndroid || Platform.isIOS;
    String? source = isMobile ? null : 'files';
    if (isMobile) {
      source = await showModalBottomSheet<String>(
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
                    Icon(Icons.cloud_upload_outlined, color: YukiColors.red, size: 20),
                    SizedBox(width: 8),
                    Text('上传文件到访客空间',
                        style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800)),
                  ],
                ),
              ),
              const Divider(),
              ListTile(
                leading: const Icon(Icons.photo_library_outlined, color: YukiColors.red),
                title: const Text('从手机相册选图'),
                subtitle: const Text('单文件 ≤ 50MB，可绑定到访客密钥'),
                onTap: () => Navigator.of(ctx).pop('gallery'),
              ),
              ListTile(
                leading: const Icon(Icons.upload_file_outlined, color: YukiColors.ink),
                title: const Text('选择任意本地文件'),
                subtitle: const Text('支持多选上传，可为本次分享绑定或新建密钥'),
                onTap: () => Navigator.of(ctx).pop('files'),
              ),
            ],
          ),
        ),
      );
    }
    if (!mounted || source == null) return;

    List<LocalUploadItem> items = [];
    if (source == 'gallery') {
      final picked = await pickFromPhoneGallery(context, imagesOnly: false);
      if (picked != null) items = picked.items;
    } else {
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
    }
    if (!mounted || items.isEmpty) return;

    final activeKeys = _keys.where((k) => k.status == 'active').toList();
    var mode = _AdminKeyChoice.none;
    String? chosenKeyId = activeKeys.isNotEmpty ? activeKeys.first.id : null;
    String newKeyTtl = '1h';
    final newKeyNoteCtrl = TextEditingController();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setDlg) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: Text('上传 ${items.length} 个文件到访客空间',
              style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800)),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '选择访问方式（绑定密钥后，访客输入该密钥即可在列表看到这些文件）：',
                  style: TextStyle(fontSize: 12.5, color: YukiColors.muted),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ChoiceChip(
                      label: const Text('仅免密直链 (24h)'),
                      selected: mode == _AdminKeyChoice.none,
                      onSelected: (_) => setDlg(() => mode = _AdminKeyChoice.none),
                    ),
                    if (activeKeys.isNotEmpty)
                      ChoiceChip(
                        label: const Text('绑定已有密钥'),
                        selected: mode == _AdminKeyChoice.existing,
                        onSelected: (_) =>
                            setDlg(() => mode = _AdminKeyChoice.existing),
                      ),
                    ChoiceChip(
                      label: const Text('新建命名密钥'),
                      selected: mode == _AdminKeyChoice.createNew,
                      onSelected: (_) =>
                          setDlg(() => mode = _AdminKeyChoice.createNew),
                    ),
                  ],
                ),
                if (mode == _AdminKeyChoice.existing && activeKeys.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue: chosenKeyId,
                    decoration: const InputDecoration(labelText: '选择有效密钥'),
                    items: activeKeys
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
                    onChanged: (v) => setDlg(() => chosenKeyId = v),
                  ),
                ],
                if (mode == _AdminKeyChoice.createNew) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: newKeyNoteCtrl,
                    decoration: const InputDecoration(
                      labelText: '密钥名称',
                      hintText: '例如：会议资料临时取件',
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final pair in const [
                        ('30m', '30 分钟'),
                        ('1h', '1 小时'),
                        ('24h', '24 小时'),
                      ])
                        ChoiceChip(
                          label: Text(pair.$2),
                          selected: newKeyTtl == pair.$1,
                          onSelected: (_) => setDlg(() => newKeyTtl = pair.$1),
                        ),
                    ],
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
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('开始上传'),
            ),
          ],
        ),
      ),
    );
    final newKeyNote = newKeyNoteCtrl.text.trim();
    newKeyNoteCtrl.dispose();
    if (ok != true || !mounted) return;

    String? bindKeyId;
    String? newCode;
    try {
      if (mode == _AdminKeyChoice.existing) {
        bindKeyId = chosenKeyId;
      } else if (mode == _AdminKeyChoice.createNew) {
        final created = await widget.appState.api.createGuestKey(
          ttl: newKeyTtl,
          note: newKeyNote.isEmpty ? null : newKeyNote,
        );
        bindKeyId = created.id;
        newCode = created.code;
        if (mounted) setState(() => _justCreatedKey = created);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('创建密钥失败：$e')),
        );
      }
      return;
    }

    var uploaded = 0;
    var failed = 0;
    var skippedLarge = 0;
    for (final item in items) {
      if (item.size > _kGuestMaxFileBytes) {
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
        await widget.appState.api.adminUploadGuest(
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
        uploaded++;
      } catch (e) {
        task.phase = UploadTaskPhase.error;
        task.error = e.toString();
        widget.appState.notifyUploadUpdate();
        failed++;
      }
    }

    await _loadManageData(page: 1);
    await widget.appState.refreshQuota();
    if (!mounted) return;
    final parts = <String>['成功 $uploaded 个'];
    if (newCode != null) parts.add('已绑定新密钥 ${groupGuestCode(newCode)}');
    if (skippedLarge > 0) parts.add('跳过 $skippedLarge 个超50MB');
    if (failed > 0) parts.add('失败 $failed 个');
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(parts.join('，'))),
    );
  }

  Future<void> _showBindKeyDialog(GuestView item) async {
    final activeKeys = _keys.where((k) => k.status == 'active').toList();
    String? chosenId =
        activeKeys.any((k) => k.id == item.keyId) ? item.keyId : null;

    final result = await showDialog<({bool confirmed, String? keyId})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setDlg) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: const Text('绑定临时密钥',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.origName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    '绑定后，持该临时密钥的访客进入空间即可看见并下载此文件；文件有效期也会同步对齐密钥到期时间。',
                    style: TextStyle(fontSize: 12, color: YukiColors.muted),
                  ),
                  const SizedBox(height: 12),
                  _BindKeyOptionTile(
                    selected: chosenId == null,
                    title: '仅免密直链 (24h，不绑密钥)',
                    subtitle: '仅管理员可见与分享直链，访客输密钥看不到',
                    onTap: () => setDlg(() => chosenId = null),
                  ),
                  if (activeKeys.isEmpty)
                    const Padding(
                      padding: EdgeInsets.only(top: 12),
                      child: Text(
                        '当前没有有效临时密钥，可先切到「临时密钥」栏签发一个。',
                        style: TextStyle(fontSize: 12.5, color: YukiColors.muted),
                      ),
                    )
                  else
                    for (final k in activeKeys) ...[
                      const SizedBox(height: 8),
                      _BindKeyOptionTile(
                        selected: chosenId == k.id,
                        title: k.note.isNotEmpty ? k.note : '未命名密钥',
                        subtitle:
                            '${groupGuestCode(k.code)} · ${k.fileCount} 个文件',
                        onTap: () => setDlg(() => chosenId = k.id),
                      ),
                    ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () =>
                  Navigator.of(ctx).pop((confirmed: false, keyId: null)),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(ctx).pop((confirmed: true, keyId: chosenId)),
              child: const Text('保存绑定'),
            ),
          ],
        ),
      ),
    );
    if (result == null || !result.confirmed || !mounted) return;
    try {
      await widget.appState.api.bindGuestKey(
        fileId: item.id,
        keyId: result.keyId,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(result.keyId == null ? '已解绑密钥' : '密钥绑定已更新'),
        ),
      );
      await _loadManageData(page: _managePage);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('操作失败：$e')),
        );
      }
    }
  }

  Future<void> _renameKeyDialog(GuestKeyView k) async {
    final ctrl = TextEditingController(text: k.note);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: YukiColors.paperRaised,
        title: Text('重命名密钥 ${groupGuestCode(k.code)}',
            style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 64,
          decoration: const InputDecoration(
            labelText: '密钥名称',
            hintText: '输入便于识别的名称（可留空）',
          ),
          onSubmitted: (_) => Navigator.of(ctx).pop(true),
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
    final note = ctrl.text.trim();
    ctrl.dispose();
    if (ok != true || !mounted) return;
    try {
      await widget.appState.api.renameGuestKey(id: k.id, note: note);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('密钥名称已更新')),
      );
      await _loadManageData(page: _managePage);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('重命名失败：$e')),
        );
      }
    }
  }

  Future<void> _issueKey() async {
    if (_issuingKey) return;
    setState(() => _issuingKey = true);
    try {
      final created = await widget.appState.api.createGuestKey(
        ttl: _issueTtl,
        note: _noteCtrl.text.trim(),
      );
      _noteCtrl.clear();
      if (!mounted) return;
      setState(() => _justCreatedKey = created);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('临时密钥已签发')),
      );
      _loadKeys();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('签发失败：$e')),
        );
      }
    } finally {
      if (mounted) setState(() => _issuingKey = false);
    }
  }

  Future<void> _revokeKey(GuestKeyView k) async {
    final label = k.note.isNotEmpty
        ? '「${k.note}」(${groupGuestCode(k.code)})'
        : groupGuestCode(k.code);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: YukiColors.paperRaised,
        title: const Text('吊销密钥'),
        content: Text(
          '吊销密钥 $label？它会立刻无法访问，并且连带删除该密钥名下的全部 ${k.fileCount} 个文件，链接即刻失效。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: YukiColors.red),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('吊销'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await widget.appState.api.revokeGuestKey(k.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('密钥已吊销')),
      );
      await _loadManageData(page: 1);
      widget.appState.refreshQuota();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('吊销失败：$e')),
        );
      }
    }
  }

  Future<void> _deleteGuestItem(GuestView item) async {
    try {
      await widget.appState.api.deleteGuestFile(item.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已删除')),
      );
      final targetPage =
          _manageItems.length == 1 && _managePage > 1 ? _managePage - 1 : _managePage;
      await _loadManageData(page: targetPage);
      widget.appState.refreshQuota();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('删除失败：$e')),
        );
      }
    }
  }

  Future<void> _clearAllGuest() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: YukiColors.paperRaised,
        title: const Text('一键清空访客文件'),
        content: Text('清空访客空间的全部 $_manageTotal 条文件？所有访客下载链接会立刻失效。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: YukiColors.red),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('全部清空'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final cleared = await widget.appState.api.clearGuestFiles();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已清空 $cleared 条')),
      );
      await _loadManageData(page: 1);
      widget.appState.refreshQuota();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('清空失败：$e')),
        );
      }
    }
  }

  Future<void> _downloadUrl(String url, String origName) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final saveDir = Directory(p.join(dir.path, 'YukiPanDownloads'));
      if (!await saveDir.exists()) await saveDir.create(recursive: true);
      final savePath = p.join(saveDir.path, origName);
      await widget.appState.api.downloadUrlToFile(
        widget.appState.api.absoluteUrl(url),
        savePath,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已下载到：$savePath')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('下载失败：$e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, child) {
        final loggedIn = widget.appState.isLoggedIn;
        final showManage = loggedIn && !_guestPreviewMode;

        return Scaffold(
          appBar: AppBar(
            title: Text(showManage ? '访客空间' : '访客取件 / 上传'),
            actions: [
              YukiHeaderAction(
                icon: Icons.refresh_rounded,
                tooltip: '刷新',
                onPressed: () {
                  if (showManage) {
                    _loadManageData(page: _managePage);
                  } else {
                    _loadKeyFiles();
                  }
                },
              ),
              if (loggedIn)
                PopupMenuButton<String>(
                  icon: const Icon(Icons.more_vert_rounded),
                  onSelected: (v) {
                    if (v == 'toggle_preview') {
                      setState(() => _guestPreviewMode = !_guestPreviewMode);
                      if (!_guestPreviewMode) {
                        _loadManageData(page: 1);
                      } else if (widget.appState.guestKey != null) {
                        _loadKeyFiles();
                      }
                    } else if (v == 'clear_all') {
                      _clearAllGuest();
                    }
                  },
                  itemBuilder: (ctx) => [
                    PopupMenuItem(
                      value: 'toggle_preview',
                      child: Row(
                        children: [
                          Icon(
                            _guestPreviewMode
                                ? Icons.admin_panel_settings_outlined
                                : Icons.vpn_key_outlined,
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          Text(_guestPreviewMode ? '返回管理视角' : '访客门禁视角'),
                        ],
                      ),
                    ),
                    if (showManage && _manageTotal > 0)
                      const PopupMenuItem(
                        value: 'clear_all',
                        child: Row(
                          children: [
                            Icon(Icons.delete_sweep_outlined,
                                size: 18, color: YukiColors.red),
                            SizedBox(width: 8),
                            Text('一键清空访客文件',
                                style: TextStyle(color: YukiColors.red)),
                          ],
                        ),
                      ),
                  ],
                ),
              const SizedBox(width: 4),
            ],
          ),
          floatingActionButton: showManage && _subTab == _ManageSubTab.files
              ? FloatingActionButton.extended(
                  heroTag: 'guest_admin_upload_fab',
                  onPressed: _openAdminUploadFlow,
                  backgroundColor: YukiColors.ink,
                  foregroundColor: YukiColors.paper,
                  icon: const Icon(Icons.cloud_upload_outlined),
                  label: const Text('上传文件'),
                )
              : null,
          body: showManage ? _buildManageView() : _buildGuestGateView(),
        );
      },
    );
  }

  Widget _buildManageView() {
    final activeKeyCount = _keys.where((k) => k.status == 'active').length;
    return Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
          decoration: const BoxDecoration(
            color: YukiColors.paperRaised,
            border: Border(bottom: BorderSide(color: YukiColors.softer)),
          ),
          child: SegmentedButton<_ManageSubTab>(
            segments: [
              ButtonSegment(
                value: _ManageSubTab.files,
                icon: const Icon(Icons.folder_shared_outlined, size: 17),
                label: Text('访客文件 ($_manageTotal)'),
              ),
              ButtonSegment(
                value: _ManageSubTab.keys,
                icon: const Icon(Icons.vpn_key_outlined, size: 17),
                label: Text('临时密钥 ($activeKeyCount 有效)'),
              ),
            ],
            selected: {_subTab},
            onSelectionChanged: (s) => setState(() => _subTab = s.first),
          ),
        ),
        Expanded(
          child: _subTab == _ManageSubTab.files
              ? _buildManageFilesTab()
              : _buildManageKeysTab(),
        ),
      ],
    );
  }

  Widget _buildManageFilesTab() {
    final totalPages = (_manageTotal / 20).ceil().clamp(1, 999999);
    if (_loadingList && _manageItems.isEmpty) {
      return const Center(child: CircularProgressIndicator(color: YukiColors.red));
    }
    if (_manageItems.isEmpty) {
      return RefreshIndicator(
        onRefresh: () => _loadManageData(page: 1),
        child: ListView(
          children: const [
            SizedBox(height: 120),
            Center(
              child: Text(
                '访客空间还没有文件\n可点击右下角「上传文件」或从私有文件分享到此',
                textAlign: TextAlign.center,
                style: TextStyle(color: YukiColors.muted),
              ),
            ),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: () => _loadManageData(page: _managePage),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 96),
        children: [
          for (final item in _manageItems)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(13),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: YukiColors.softer,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Icon(
                              isImageName(item.origName)
                                  ? Icons.image_outlined
                                  : Icons.insert_drive_file_outlined,
                              size: 19,
                              color: YukiColors.ink,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.origName,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 14,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  '${fmtBytes(item.size)} · ${item.sourceIp} · ${fmtTime(item.createdAt)}',
                                  style: const TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 11,
                                    color: YukiColors.muted,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 3),
                            decoration: BoxDecoration(
                              color: YukiColors.paper,
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: YukiColors.softer),
                            ),
                            child: CountdownText(
                              expiresAt: item.expiresAt,
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: YukiColors.ink,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      // 可点击的密钥绑定胶囊
                      InkWell(
                        onTap: () => _showBindKeyDialog(item),
                        borderRadius: BorderRadius.circular(999),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(
                            color: item.keyCode != null
                                ? YukiColors.red.withValues(alpha: 0.08)
                                : YukiColors.paper,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: item.keyCode != null
                                  ? YukiColors.red.withValues(alpha: 0.35)
                                  : YukiColors.soft,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                item.keyCode != null
                                    ? Icons.vpn_key_rounded
                                    : Icons.add_link_rounded,
                                size: 14,
                                color: item.keyCode != null
                                    ? YukiColors.red
                                    : YukiColors.muted,
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  item.keyCode != null
                                      ? ((item.keyNote != null &&
                                              item.keyNote!.isNotEmpty)
                                          ? '${item.keyNote} · ${groupGuestCode(item.keyCode!)}'
                                          : '密钥 ${groupGuestCode(item.keyCode!)}')
                                      : '未绑定密钥 · 点击绑定',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: item.keyCode != null
                                        ? YukiColors.ink
                                        : YukiColors.muted,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              const Icon(Icons.edit_outlined,
                                  size: 13, color: YukiColors.muted),
                            ],
                          ),
                        ),
                      ),
                      const Divider(height: 18),
                      Row(
                        children: [
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: () {
                              Clipboard.setData(ClipboardData(
                                text: widget.appState.api.absoluteUrl(item.url),
                              ));
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('访客直链已复制')),
                              );
                            },
                            icon: const Icon(Icons.copy_rounded, size: 15),
                            label: const Text('复制直链'),
                          ),
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: () => _downloadUrl(item.url, item.origName),
                            icon: const Icon(Icons.download_rounded, size: 15),
                            label: const Text('下载'),
                          ),
                          const Spacer(),
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              foregroundColor: YukiColors.red,
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: () => _deleteGuestItem(item),
                            icon: const Icon(Icons.delete_outline, size: 15),
                            label: const Text('删除'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (totalPages > 1)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  OutlinedButton(
                    onPressed:
                        _managePage > 1 ? () => _loadList(_managePage - 1) : null,
                    child: const Text('上一页'),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    child: Text(
                      '$_managePage / $totalPages',
                      style: const TextStyle(fontFamily: 'monospace'),
                    ),
                  ),
                  OutlinedButton(
                    onPressed: _managePage < totalPages
                        ? () => _loadList(_managePage + 1)
                        : null,
                    child: const Text('下一页'),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildManageKeysTab() {
    return RefreshIndicator(
      onRefresh: _loadKeys,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 40),
        children: [
          // 签发命名临时密钥卡片
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '签发命名临时密钥',
                    style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _noteCtrl,
                    maxLength: 64,
                    decoration: const InputDecoration(
                      labelText: '密钥名称',
                      hintText: '例如：发给设计部 / 活动照片互传',
                      counterText: '',
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final pair in const [
                        ('30m', '30 分钟'),
                        ('1h', '1 小时'),
                        ('24h', '24 小时'),
                      ])
                        ChoiceChip(
                          label: Text(pair.$2),
                          selected: _issueTtl == pair.$1,
                          onSelected: (_) => setState(() => _issueTtl = pair.$1),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _issuingKey ? null : _issueKey,
                      icon: const Icon(Icons.vpn_key_outlined, size: 18),
                      label: Text(_issuingKey ? '签发中…' : '签发临时密钥'),
                    ),
                  ),
                  if (_justCreatedKey != null) ...[
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: YukiColors.red.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                            color: YukiColors.red.withValues(alpha: 0.3)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (_justCreatedKey!.note.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: Text(
                                _justCreatedKey!.note,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                  fontSize: 13.5,
                                ),
                              ),
                            ),
                          Wrap(
                            spacing: 12,
                            runSpacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              SelectableText(
                                groupGuestCode(_justCreatedKey!.code),
                                style: const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 20,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 2,
                                ),
                              ),
                              FilledButton.icon(
                                onPressed: () {
                                  Clipboard.setData(ClipboardData(
                                    text: groupGuestCode(_justCreatedKey!.code),
                                  ));
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('临时密钥已复制')),
                                  );
                                },
                                icon: const Icon(Icons.copy_rounded, size: 15),
                                label: const Text('复制短码'),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              const Text('剩余有效期：',
                                  style: TextStyle(
                                      fontSize: 12, color: YukiColors.muted)),
                              CountdownText(expiresAt: _justCreatedKey!.expiresAt),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),

          const SizedBox(height: 14),
          if (_loadingKeys && _keys.isEmpty)
            const Center(
                child: Padding(
              padding: EdgeInsets.all(24),
              child: CircularProgressIndicator(color: YukiColors.red),
            ))
          else if (_keys.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 32),
              child: Center(
                child: Text('还没有签发过临时密钥',
                    style: TextStyle(color: YukiColors.muted)),
              ),
            )
          else
            for (final k in _keys)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.all(13),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                k.note.isNotEmpty ? k.note : '未命名密钥',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w800,
                                  color: k.note.isNotEmpty
                                      ? YukiColors.ink
                                      : YukiColors.muted,
                                ),
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 3),
                              decoration: BoxDecoration(
                                color: k.status == 'active'
                                    ? Colors.green.withValues(alpha: 0.12)
                                    : YukiColors.softer,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                k.statusText,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: k.status == 'active'
                                      ? Colors.green.shade800
                                      : YukiColors.muted,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 10,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              groupGuestCode(k.code),
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 15.5,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 1.4,
                              ),
                            ),
                            Text(
                              '${k.fileCount} 个绑定文件',
                              style: const TextStyle(
                                fontSize: 12,
                                color: YukiColors.muted,
                              ),
                            ),
                            if (k.status == 'active')
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Text('剩余 ',
                                      style: TextStyle(
                                          fontSize: 12, color: YukiColors.muted)),
                                  CountdownText(expiresAt: k.expiresAt),
                                ],
                              ),
                          ],
                        ),
                        const Divider(height: 18),
                        Row(
                          children: [
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(horizontal: 8),
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: () {
                                Clipboard.setData(ClipboardData(
                                  text: groupGuestCode(k.code),
                                ));
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('短码已复制')),
                                );
                              },
                              icon: const Icon(Icons.copy_rounded, size: 15),
                              label: const Text('复制'),
                            ),
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(horizontal: 8),
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: () => _renameKeyDialog(k),
                              icon: const Icon(Icons.edit_outlined, size: 15),
                              label: const Text('改名'),
                            ),
                            const Spacer(),
                            if (k.status == 'active')
                              TextButton.icon(
                                style: TextButton.styleFrom(
                                  foregroundColor: YukiColors.red,
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 8),
                                  visualDensity: VisualDensity.compact,
                                ),
                                onPressed: () => _revokeKey(k),
                                icon: const Icon(Icons.block_rounded, size: 15),
                                label: const Text('吊销'),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
        ],
      ),
    );
  }

  Widget _buildGuestGateView() {
    if (!widget.appState.hasServerUrl) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.dns_outlined, size: 42, color: YukiColors.muted),
              const SizedBox(height: 12),
              const Text(
                '尚未配置服务器地址',
                style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              const Text(
                '填写 YukiPan 服务器地址后即可使用临时密钥取件或上传。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, color: YukiColors.muted),
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 10,
                children: [
                  FilledButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (ctx) => SettingsScreen(appState: widget.appState),
                        ),
                      );
                    },
                    child: const Text('配置服务器'),
                  ),
                  OutlinedButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (ctx) => LoginScreen(appState: widget.appState),
                        ),
                      );
                    },
                    child: const Text('管理员登录'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }
    final key = widget.appState.guestKey;
    final note = widget.appState.guestKeyNote;
    final exp = widget.appState.guestExpiresAt;
    final entered = key != null && key.isNotEmpty && exp != null;

    return RefreshIndicator(
      onRefresh: _loadKeyFiles,
      child: ListView(
        padding: const EdgeInsets.all(14),
        children: [
          if (!entered) ...[
            const Text(
              '持管理员签发的 8 位临时密钥进入访客空间，查看名下分享文件或上传限时文件。',
              style: TextStyle(fontSize: 13, color: YukiColors.muted),
            ),
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  children: [
                    const Icon(Icons.vpn_key_outlined,
                        size: 38, color: YukiColors.red),
                    const SizedBox(height: 10),
                    const Text(
                      '输入 8 位访客临时密钥',
                      style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      '无需登录账号，输入短码即可访问或上传该密钥下的文件。',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.5, color: YukiColors.muted),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _codeCtrl,
                            textAlign: TextAlign.center,
                            textCapitalization: TextCapitalization.characters,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 17,
                              letterSpacing: 2,
                            ),
                            decoration: const InputDecoration(hintText: 'XXXX-XXXX'),
                            onChanged: (v) {
                              final formatted = groupGuestCode(v);
                              if (formatted != v) {
                                _codeCtrl.value = TextEditingValue(
                                  text: formatted,
                                  selection: TextSelection.collapsed(
                                      offset: formatted.length),
                                );
                              }
                              if (_gateError != null) {
                                setState(() => _gateError = null);
                              }
                            },
                            onSubmitted: (_) => _verifyAndEnter(),
                          ),
                        ),
                        const SizedBox(width: 10),
                        FilledButton(
                          onPressed: _verifying ? null : _verifyAndEnter,
                          child: Text(_verifying ? '验证中…' : '进入'),
                        ),
                      ],
                    ),
                    if (_gateError != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        _gateError!,
                        style: const TextStyle(color: YukiColors.red, fontSize: 13),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ] else ...[
            // 已解锁密钥条（含名称与倒计时）
            Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: YukiColors.red.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Icon(Icons.vpn_key_rounded,
                          size: 20, color: YukiColors.red),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            note.isNotEmpty ? note : groupGuestCode(key),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 15,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Wrap(
                            spacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                groupGuestCode(key),
                                style: const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 12,
                                  color: YukiColors.muted,
                                ),
                              ),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Text('剩余 ',
                                      style: TextStyle(
                                          fontSize: 11.5, color: YukiColors.muted)),
                                  CountdownText(expiresAt: exp),
                                ],
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '退出当前密钥',
                      icon: const Icon(Icons.logout_rounded, size: 19),
                      onPressed: () {
                        widget.appState.clearGuestKey();
                        setState(() => _keyFiles = []);
                      },
                    ),
                  ],
                ),
              ),
            ),

            const SizedBox(height: 12),

            // 该密钥名下的所有绑定文件（包含私有分享 + 访客上传）
            Row(
              children: [
                Text(
                  '该密钥下的文件 (${_keyFiles.length})',
                  style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14.5),
                ),
                const Spacer(),
                if (_loadingKeyFiles)
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: YukiColors.red),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (_keyFiles.isEmpty && !_loadingKeyFiles)
              const Card(
                child: Padding(
                  padding: EdgeInsets.all(18),
                  child: Center(
                    child: Text(
                      '此密钥下暂无文件，你可以在下方直接上传',
                      style: TextStyle(fontSize: 12.5, color: YukiColors.muted),
                    ),
                  ),
                ),
              )
            else
              for (final f in _keyFiles)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  f.origName,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontWeight: FontWeight.w700, fontSize: 13.5),
                                ),
                              ),
                              const SizedBox(width: 8),
                              CountdownText(expiresAt: f.expiresAt),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${fmtBytes(f.size)} · ${fmtTime(f.createdAt)}',
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11.5,
                              color: YukiColors.muted,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            children: [
                              OutlinedButton.icon(
                                onPressed: () {
                                  Clipboard.setData(ClipboardData(
                                    text: widget.appState.api.absoluteUrl(f.url),
                                  ));
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('下载链接已复制')),
                                  );
                                },
                                icon: const Icon(Icons.copy_rounded, size: 15),
                                label: const Text('复制链接'),
                              ),
                              FilledButton.icon(
                                onPressed: () => _downloadUrl(f.url, f.origName),
                                icon: const Icon(Icons.download_rounded, size: 15),
                                label: const Text('下载'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

            const SizedBox(height: 12),

            // 访客上传区
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    const Icon(Icons.cloud_upload_outlined,
                        size: 32, color: YukiColors.muted),
                    const SizedBox(height: 6),
                    const Text(
                      '上传文件到此访客密钥',
                      style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      '单文件 ≤ 50MB · 上传后自动加入上方列表并随密钥过期',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 11.5, color: YukiColors.muted),
                    ),
                    const SizedBox(height: 12),
                    if (Platform.isAndroid || Platform.isIOS)
                      Row(
                        children: [
                          Expanded(
                            child: FilledButton.icon(
                              onPressed: () => _pickAndGuestUpload(fromGallery: true),
                              icon: const Icon(Icons.photo_library_outlined, size: 17),
                              label: const Text('选手机图片'),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () => _pickAndGuestUpload(fromGallery: false),
                              icon: const Icon(Icons.attach_file, size: 17),
                              label: const Text('选任意文件'),
                            ),
                          ),
                        ],
                      )
                    else
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: () => _pickAndGuestUpload(fromGallery: false),
                          icon: const Icon(Icons.upload_file_outlined, size: 17),
                          label: const Text('选择文件上传'),
                        ),
                      ),
                  ],
                ),
              ),
            ),

            if (_activeUploads.isNotEmpty) ...[
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    children: _activeUploads.map((t) {
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(t.name,
                                      overflow: TextOverflow.ellipsis),
                                ),
                                if (t.error == null) ...[
                                  Text(
                                    '${(t.progress * 100).round()}%',
                                    style: const TextStyle(
                                        fontFamily: 'monospace', fontSize: 11.5),
                                  ),
                                  IconButton(
                                    icon: const Icon(Icons.cancel_outlined,
                                        size: 18),
                                    onPressed: () {
                                      t.cancelToken?.cancel();
                                      setState(() => t.error = '已取消');
                                    },
                                  ),
                                ] else
                                  IconButton(
                                    icon: const Icon(Icons.close, size: 17),
                                    onPressed: () =>
                                        setState(() => _activeUploads.remove(t)),
                                  ),
                              ],
                            ),
                            if (t.error == null)
                              LinearProgressIndicator(
                                value: t.progress,
                                minHeight: 3,
                                backgroundColor: YukiColors.soft,
                                valueColor:
                                    const AlwaysStoppedAnimation(YukiColors.red),
                              )
                            else
                              Text(
                                t.error!,
                                style: const TextStyle(
                                    color: YukiColors.red, fontSize: 12),
                              ),
                          ],
                        ),
                      );
                    }).toList(),
                  ),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _BindKeyOptionTile extends StatelessWidget {
  final bool selected;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _BindKeyOptionTile({
    required this.selected,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        decoration: BoxDecoration(
          color: selected ? YukiColors.paperRaised : YukiColors.paper,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected ? YukiColors.ink : YukiColors.soft,
            width: selected ? 1.4 : 1,
          ),
        ),
        child: Row(
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_off,
              size: 18,
              color: selected ? YukiColors.red : YukiColors.muted,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontWeight: FontWeight.w700, fontSize: 13.5),
                  ),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      color: YukiColors.muted,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GuestUpTask {
  final String name;
  final int size;
  double progress = 0;
  String? error;
  CancelToken? cancelToken;

  _GuestUpTask({required this.name, required this.size});
}
