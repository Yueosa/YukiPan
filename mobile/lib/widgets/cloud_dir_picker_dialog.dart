import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/app_state.dart';
import '../services/format.dart';
import '../theme.dart';

/// 可视化云端目录选择器（支持浏览子目录、返回上级、在选择器内直接新建目录）。
/// 返回选中的逻辑目录路径（'' 表示根目录），取消返回 null。
Future<String?> showCloudDirPicker(
  BuildContext context, {
  required AppState appState,
  String initialDir = '',
  String title = '选择目标云端目录',
  String confirmLabel = '选定此目录',
  String? excludeDir,
}) {
  return showDialog<String>(
    context: context,
    builder: (ctx) => _CloudDirPickerDialog(
      appState: appState,
      initialDir: initialDir,
      title: title,
      confirmLabel: confirmLabel,
      excludeDir: excludeDir,
    ),
  );
}

class _CloudDirPickerDialog extends StatefulWidget {
  final AppState appState;
  final String initialDir;
  final String title;
  final String confirmLabel;
  final String? excludeDir;

  const _CloudDirPickerDialog({
    required this.appState,
    required this.initialDir,
    required this.title,
    required this.confirmLabel,
    this.excludeDir,
  });

  @override
  State<_CloudDirPickerDialog> createState() => _CloudDirPickerDialogState();
}

class _CloudDirPickerDialogState extends State<_CloudDirPickerDialog> {
  late String _currentDir;
  List<FsEntry> _dirs = const [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _currentDir = widget.initialDir.replaceAll(RegExp(r'^/+|/+$'), '');
    _loadDirs();
  }

  Future<void> _loadDirs() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.appState.api.listFs(_currentDir);
      if (!mounted) return;
      final exclude = widget.excludeDir;
      final dirs = list.where((e) {
        if (!e.isDir) return false;
        if (exclude != null && exclude.isNotEmpty) {
          final full = joinPath(_currentDir, e.name);
          if (full == exclude || full.startsWith('$exclude/')) {
            return false;
          }
        }
        return true;
      }).toList();
      setState(() {
        _dirs = dirs;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _createSubdir() async {
    final ctrl = TextEditingController();
    String? inlineError;
    final createdName = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (innerCtx, setInnerState) => AlertDialog(
          backgroundColor: YukiColors.paperRaised,
          title: const Text('在此位置新建文件夹', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '当前位置：/${_currentDir.isEmpty ? '' : _currentDir}',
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
                  hintText: '输入新文件夹名',
                  errorText: inlineError,
                ),
                onChanged: (_) {
                  if (inlineError != null) {
                    setInnerState(() => inlineError = null);
                  }
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                final name = ctrl.text.trim();
                final err = validateFolderName(name);
                if (err != null) {
                  setInnerState(() => inlineError = err);
                  return;
                }
                try {
                  await widget.appState.api.mkdir(joinPath(_currentDir, name));
                  widget.appState.bumpFilesRevision();
                  if (ctx.mounted) Navigator.of(ctx).pop(name);
                } catch (e) {
                  setInnerState(() => inlineError = e.toString());
                }
              },
              child: const Text('创建'),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    if (createdName != null && createdName.isNotEmpty && mounted) {
      setState(() => _currentDir = joinPath(_currentDir, createdName));
      await _loadDirs();
    }
  }

  @override
  Widget build(BuildContext context) {
    final segments = _currentDir.isEmpty ? const <String>[] : _currentDir.split('/');
    return AlertDialog(
      backgroundColor: YukiColors.paperRaised,
      titlePadding: const EdgeInsets.fromLTRB(18, 16, 10, 8),
      title: Row(
        children: [
          const Icon(Icons.folder_open_rounded, color: YukiColors.red, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              widget.title,
              style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800),
            ),
          ),
          IconButton(
            tooltip: '在此新建文件夹',
            icon: const Icon(Icons.create_new_folder_outlined, size: 21),
            onPressed: _loading ? null : _createSubdir,
          ),
        ],
      ),
      content: SizedBox(
        width: double.maxFinite,
        height: 330,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 面包屑定位条
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: YukiColors.paper,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: YukiColors.softer),
              ),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    InkWell(
                      onTap: _currentDir.isEmpty
                          ? null
                          : () {
                              setState(() => _currentDir = '');
                              _loadDirs();
                            },
                      child: Text(
                        '根目录',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: _currentDir.isEmpty ? FontWeight.w700 : FontWeight.w500,
                          color: _currentDir.isEmpty ? YukiColors.ink : YukiColors.blue,
                        ),
                      ),
                    ),
                    for (var i = 0; i < segments.length; i++) ...[
                      const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 4),
                        child: Text('/', style: TextStyle(color: YukiColors.muted, fontSize: 12)),
                      ),
                      InkWell(
                        onTap: i == segments.length - 1
                            ? null
                            : () {
                                setState(() => _currentDir = segments.sublist(0, i + 1).join('/'));
                                _loadDirs();
                              },
                        child: Text(
                          segments[i],
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: i == segments.length - 1 ? FontWeight.w700 : FontWeight.w500,
                            color: i == segments.length - 1 ? YukiColors.ink : YukiColors.blue,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator(color: YukiColors.red))
                  : _error != null
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(_error!, style: const TextStyle(color: YukiColors.red, fontSize: 12.5)),
                              const SizedBox(height: 8),
                              OutlinedButton(
                                onPressed: _loadDirs,
                                child: const Text('重试'),
                              ),
                            ],
                          ),
                        )
                      : ListView(
                          children: [
                            if (_currentDir.isNotEmpty)
                              ListTile(
                                dense: true,
                                leading: const Icon(Icons.drive_file_move_rtl_outlined,
                                    size: 19, color: YukiColors.muted),
                                title: const Text('.. 返回上级目录'),
                                onTap: () {
                                  setState(() => _currentDir = parentPath(_currentDir));
                                  _loadDirs();
                                },
                              ),
                            if (_dirs.isEmpty)
                              const Padding(
                                padding: EdgeInsets.symmetric(vertical: 28),
                                child: Center(
                                  child: Text(
                                    '此目录下没有子文件夹\n可直接选定此目录或点右上角新建',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(color: YukiColors.muted, fontSize: 12.5),
                                  ),
                                ),
                              )
                            else
                              for (final d in _dirs)
                                ListTile(
                                  dense: true,
                                  leading: const Icon(Icons.folder_rounded,
                                      size: 20, color: YukiColors.red),
                                  title: Text(d.name, overflow: TextOverflow.ellipsis),
                                  trailing: const Icon(Icons.chevron_right, size: 18),
                                  onTap: () {
                                    setState(() => _currentDir = joinPath(_currentDir, d.name));
                                    _loadDirs();
                                  },
                                ),
                          ],
                        ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _loading ? null : () => Navigator.of(context).pop(_currentDir),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
