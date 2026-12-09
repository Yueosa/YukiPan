import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/models.dart';
import '../services/app_state.dart';
import '../theme.dart';

/// 统一的「分享到图床相册」弹窗（支持单图 / 整目录 / 多选批量分享到已有或新建相册）。
Future<bool?> showShareToAlbumDialog(
  BuildContext context, {
  required AppState appState,
  required List<String> paths,
  required bool isSingleFile,
  String? suggestedAlbumName,
}) {
  return showDialog<bool>(
    context: context,
    builder: (_) => _ShareToAlbumDialog(
      appState: appState,
      paths: paths,
      isSingleFile: isSingleFile,
      suggestedAlbumName: suggestedAlbumName,
    ),
  );
}

class _ShareToAlbumDialog extends StatefulWidget {
  final AppState appState;
  final List<String> paths;
  final bool isSingleFile;
  final String? suggestedAlbumName;

  const _ShareToAlbumDialog({
    required this.appState,
    required this.paths,
    required this.isSingleFile,
    this.suggestedAlbumName,
  });

  @override
  State<_ShareToAlbumDialog> createState() => _ShareToAlbumDialogState();
}

class _ShareToAlbumDialogState extends State<_ShareToAlbumDialog> {
  List<AlbumView> _albums = [];
  bool _loadingAlbums = true;
  bool _useNewAlbum = false;
  String _selectedAlbumId = '';
  final _newAlbumCtrl = TextEditingController();
  bool _recursive = true;
  bool _skipDuplicateName = true;
  bool _busy = false;
  ImageUploadResp? _singleResult;
  ShareBatchResp? _batchResult;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.suggestedAlbumName != null &&
        widget.suggestedAlbumName!.isNotEmpty) {
      _useNewAlbum = true;
      _newAlbumCtrl.text = widget.suggestedAlbumName!;
    }
    _loadAlbums();
  }

  @override
  void dispose() {
    _newAlbumCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadAlbums() async {
    try {
      final list = await widget.appState.api.listAlbums();
      if (!mounted) return;
      setState(() {
        _albums = list;
        _loadingAlbums = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingAlbums = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _submit() async {
    if (_useNewAlbum && _newAlbumCtrl.text.trim().isEmpty) {
      setState(() => _error = '请输入目标相册名');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final api = widget.appState.api;
      if (widget.isSingleFile && !_useNewAlbum) {
        final res = await api.shareImage(
          widget.paths.first,
          albumId: _selectedAlbumId.isEmpty ? null : _selectedAlbumId,
        );
        if (!mounted) return;
        setState(() => _singleResult = res);
      } else if (!widget.isSingleFile && widget.paths.length == 1 && widget.suggestedAlbumName != null) {
        final res = await api.shareDir(
          path: widget.paths.first,
          albumId: !_useNewAlbum && _selectedAlbumId.isNotEmpty ? _selectedAlbumId : null,
          albumName: _useNewAlbum ? _newAlbumCtrl.text.trim() : null,
          recursive: _recursive,
          skipDuplicateName: _skipDuplicateName,
        );
        if (!mounted) return;
        setState(() => _batchResult = res);
      } else {
        final res = await api.shareBatch(
          paths: widget.paths,
          albumId: !_useNewAlbum && _selectedAlbumId.isNotEmpty ? _selectedAlbumId : null,
          albumName: _useNewAlbum ? _newAlbumCtrl.text.trim() : null,
          recursive: _recursive,
          skipDuplicateName: _skipDuplicateName,
        );
        if (!mounted) return;
        setState(() => _batchResult = res);
      }
      widget.appState.bumpPhotosRevision();
      await widget.appState.refreshQuota();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.suggestedAlbumName != null
        ? '整目录分享到图床'
        : widget.paths.length > 1
            ? '批量分享 ${widget.paths.length} 项到图床'
            : '分享到图床';

    return AlertDialog(
      backgroundColor: YukiColors.paperRaised,
      title: Text(title, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: _singleResult != null
              ? _buildSingleResult()
              : _batchResult != null
                  ? _buildBatchResult()
                  : _buildForm(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () =>
              Navigator.of(context).pop(_singleResult != null || _batchResult != null),
          child: const Text('关闭'),
        ),
        if (_singleResult == null && _batchResult == null)
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: Text(_busy ? '分享中…' : '开始分享'),
          ),
      ],
    );
  }

  Widget _buildForm() {
    final customAlbums = _albums.where((a) => !a.isDefault).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        const Text(
          '零拷贝 hardlink 挂到公开图床相册，不占额外磁盘空间。',
          style: TextStyle(fontSize: 13, color: YukiColors.muted),
        ),
        const SizedBox(height: 12),
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: false, label: Text('已有相册')),
            ButtonSegment(value: true, label: Text('新建/同名相册')),
          ],
          selected: {_useNewAlbum},
          onSelectionChanged: (s) => setState(() => _useNewAlbum = s.first),
        ),
        const SizedBox(height: 12),
        if (!_useNewAlbum)
          _loadingAlbums
              ? const LinearProgressIndicator()
              : DropdownButtonFormField<String>(
                  initialValue: _selectedAlbumId,
                  decoration: const InputDecoration(labelText: '目标相册'),
                  items: [
                    const DropdownMenuItem(value: '', child: Text('默认相册')),
                    ...customAlbums.map((a) => DropdownMenuItem(
                          value: a.id,
                          child: Text('${a.name} (${a.imageCount} 张)'),
                        )),
                  ],
                  onChanged: (v) => setState(() => _selectedAlbumId = v ?? ''),
                )
        else
          TextField(
            controller: _newAlbumCtrl,
            decoration: const InputDecoration(
              labelText: '相册名称',
              hintText: '已存在同名相册则直接加入',
            ),
          ),
        if (!widget.isSingleFile) ...[
          const SizedBox(height: 8),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: _recursive,
            onChanged: (v) => setState(() => _recursive = v ?? true),
            title: const Text('包含子目录里的图片', style: TextStyle(fontSize: 13)),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: _skipDuplicateName,
            onChanged: (v) => setState(() => _skipDuplicateName = v ?? true),
            title: const Text('跳过相册中已有同名图片', style: TextStyle(fontSize: 13)),
          ),
        ],
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(_error!, style: const TextStyle(color: YukiColors.red, fontSize: 12.5)),
        ],
      ],
    );
  }

  Widget _buildSingleResult() {
    final fullUrl = widget.appState.api.absoluteUrl(_singleResult!.image.url);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          _singleResult!.deduped ? '该相册已有这张图：' : '已分享到图床：',
          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        SelectableText(
          fullUrl,
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          onPressed: () {
            Clipboard.setData(ClipboardData(text: fullUrl));
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('已复制图床链接')),
            );
          },
          icon: const Icon(Icons.copy, size: 16),
          label: const Text('复制链接'),
        ),
      ],
    );
  }

  Widget _buildBatchResult() {
    final r = _batchResult!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '目标相册：${r.album.name}（${r.albumCreated ? '已新建' : '已加入'}，共 ${r.album.imageCount} 张）',
          style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
        ),
        const SizedBox(height: 10),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: YukiColors.paper,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: YukiColors.softer),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('新分享成功：${r.shared} 张'),
              if (r.deduped > 0) Text('相册内已有同内容（去重）：${r.deduped} 张'),
              if (r.skippedNonImages > 0) Text('跳过非图片文件：${r.skippedNonImages} 个'),
              if (r.skippedDuplicateNames.isNotEmpty)
                Text(
                  '跳过同名文件 (${r.skippedDuplicateNames.length})：${r.skippedDuplicateNames.take(8).join('、')}',
                  style: const TextStyle(color: YukiColors.red),
                ),
              if (r.skippedTooLarge.isNotEmpty)
                Text(
                  '超 20MB 跳过 (${r.skippedTooLarge.length})：${r.skippedTooLarge.take(6).join('、')}',
                  style: const TextStyle(color: YukiColors.red),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
