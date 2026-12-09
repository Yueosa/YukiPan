import 'package:flutter/material.dart';

import '../services/format.dart';
import '../theme.dart';

class DirConflictItem {
  final String original;
  final Set<String> existingNames;

  const DirConflictItem({
    required this.original,
    required this.existingNames,
  });
}

class NameConflictItem {
  final String key;
  final String relPath;
  final String name;
  final String renamedPreview;

  const NameConflictItem({
    required this.key,
    required this.relPath,
    required this.name,
    required this.renamedPreview,
  });
}

class ContentDuplicateItem {
  final String key;
  final String relPath;
  final String name;
  final String locations;

  const ContentDuplicateItem({
    required this.key,
    required this.relPath,
    required this.name,
    required this.locations,
  });
}

enum NameConflictPolicy { rename, skip }

enum ContentDuplicatePolicy { skip, upload }

class ConflictDecision {
  final Map<String, String> dirRenames;
  final NameConflictPolicy namePolicy;
  final ContentDuplicatePolicy contentPolicy;

  const ConflictDecision({
    required this.dirRenames,
    required this.namePolicy,
    required this.contentPolicy,
  });
}

/// 上传前冲突与已存在内容提醒弹窗：
/// 1. 同名目录/相册 -> 必须手动改名
/// 2. 同名文件 -> 勾选自动改名上传 或 取消上传重名文件
/// 3. 云端已存在相同内容的文件（SHA-256 命中）-> 列出已有位置，可选跳过或继续秒传
Future<ConflictDecision?> showUploadConflictDialog(
  BuildContext context, {
  required String kindLabel,
  required int totalFiles,
  required List<DirConflictItem> dirConflicts,
  required List<NameConflictItem> nameConflicts,
  required List<ContentDuplicateItem> contentDuplicates,
}) {
  return showDialog<ConflictDecision>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _ConflictDialog(
      kindLabel: kindLabel,
      totalFiles: totalFiles,
      dirConflicts: dirConflicts,
      nameConflicts: nameConflicts,
      contentDuplicates: contentDuplicates,
    ),
  );
}

class _ConflictDialog extends StatefulWidget {
  final String kindLabel;
  final int totalFiles;
  final List<DirConflictItem> dirConflicts;
  final List<NameConflictItem> nameConflicts;
  final List<ContentDuplicateItem> contentDuplicates;

  const _ConflictDialog({
    required this.kindLabel,
    required this.totalFiles,
    required this.dirConflicts,
    required this.nameConflicts,
    required this.contentDuplicates,
  });

  @override
  State<_ConflictDialog> createState() => _ConflictDialogState();
}

class _ConflictDialogState extends State<_ConflictDialog> {
  final Map<String, TextEditingController> _dirControllers = {};
  NameConflictPolicy _namePolicy = NameConflictPolicy.rename;
  ContentDuplicatePolicy _contentPolicy = ContentDuplicatePolicy.skip;

  @override
  void initState() {
    super.initState();
    for (final d in widget.dirConflicts) {
      final ctrl = TextEditingController();
      ctrl.addListener(() => setState(() {}));
      _dirControllers[d.original] = ctrl;
    }
  }

  @override
  void dispose() {
    for (final c in _dirControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  Map<String, String> _computeDirErrors() {
    final errors = <String, String>{};
    final chosen = <String>{};
    for (final d in widget.dirConflicts) {
      final val = _dirControllers[d.original]?.text.trim() ?? '';
      final err = validateFolderName(val);
      if (err != null) {
        errors[d.original] = '请手动输入新的${widget.kindLabel}名（$err）';
        continue;
      }
      if (val == d.original || d.existingNames.contains(val)) {
        errors[d.original] = '云端已存在同名${widget.kindLabel}「$val」，请换一个名字';
        continue;
      }
      if (!chosen.add(val)) {
        errors[d.original] = '与本批另一个目标${widget.kindLabel}名重复';
        continue;
      }
    }
    return errors;
  }

  (int willUpload, int skipped) _computeSummary() {
    final skippedKeys = <String>{};
    if (_namePolicy == NameConflictPolicy.skip) {
      for (final n in widget.nameConflicts) {
        skippedKeys.add(n.key);
      }
    }
    if (_contentPolicy == ContentDuplicatePolicy.skip) {
      for (final c in widget.contentDuplicates) {
        skippedKeys.add(c.key);
      }
    }
    final willUpload = (widget.totalFiles - skippedKeys.length).clamp(0, widget.totalFiles);
    return (willUpload, skippedKeys.length);
  }

  @override
  Widget build(BuildContext context) {
    final dirErrors = _computeDirErrors();
    final (willUpload, skipped) = _computeSummary();
    final canConfirm = willUpload == 0 || dirErrors.isEmpty;

    return AlertDialog(
      backgroundColor: YukiColors.paperRaised,
      title: const Row(
        children: [
          Icon(Icons.warning_amber_rounded, color: YukiColors.red, size: 22),
          SizedBox(width: 8),
          Text('上传前提醒', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
        ],
      ),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // 1. 同名目录/相册（强制手动改名）
              if (widget.dirConflicts.isNotEmpty) ...[
                Text(
                  '云端已存在同名${widget.kindLabel}（必须手动改名）',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    color: YukiColors.red,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 6),
                for (final d in widget.dirConflicts) ...[
                  Container(
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: YukiColors.paper,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: YukiColors.softer),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '原${widget.kindLabel}名：${d.original}',
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12,
                            color: YukiColors.muted,
                          ),
                        ),
                        const SizedBox(height: 6),
                        TextField(
                          controller: _dirControllers[d.original],
                          decoration: InputDecoration(
                            hintText: '输入新的${widget.kindLabel}名（如 ${d.original}_2）',
                            errorText: dirErrors[d.original],
                            errorMaxLines: 2,
                            isDense: true,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const Divider(height: 20),
              ],

              // 2. 同名文件
              if (widget.nameConflicts.isNotEmpty) ...[
                Text(
                  '发现 ${widget.nameConflicts.length} 个同名文件',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    color: YukiColors.ink,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 6),
                _RadioChoice(
                  selected: _namePolicy == NameConflictPolicy.rename,
                  title: '自动改名上传',
                  subtitle: '自动追加编号（如 photo (1).jpg），保留云端原文件',
                  onTap: () => setState(() => _namePolicy = NameConflictPolicy.rename),
                ),
                const SizedBox(height: 6),
                _RadioChoice(
                  selected: _namePolicy == NameConflictPolicy.skip,
                  title: '取消上传重名文件',
                  subtitle: '跳过以下重名文件，仅上传其余不冲突的文件',
                  onTap: () => setState(() => _namePolicy = NameConflictPolicy.skip),
                ),
                const SizedBox(height: 8),
                Container(
                  constraints: const BoxConstraints(maxHeight: 130),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: YukiColors.paper,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: YukiColors.softer),
                  ),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: widget.nameConflicts.length,
                    separatorBuilder: (ctx, idx) => const Divider(height: 8),
                    itemBuilder: (_, i) {
                      final item = widget.nameConflicts[i];
                      return Row(
                        children: [
                          Expanded(
                            child: Text(
                              item.relPath,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              _namePolicy == NameConflictPolicy.rename
                                  ? '→ ${item.renamedPreview}'
                                  : '将跳过',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11,
                                color: _namePolicy == NameConflictPolicy.rename
                                    ? YukiColors.blue
                                    : YukiColors.red,
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
                if (widget.contentDuplicates.isNotEmpty) const Divider(height: 20),
              ],

              // 3. 云端已存在相同内容的文件 (SHA-256 命中)
              if (widget.contentDuplicates.isNotEmpty) ...[
                Text(
                  '云端已存在 ${widget.contentDuplicates.length} 个相同内容的文件',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    color: YukiColors.blue,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  '根据 SHA-256 校验，以下文件的内容已在你的云端存在：',
                  style: TextStyle(fontSize: 12.5, color: YukiColors.muted),
                ),
                const SizedBox(height: 6),
                _RadioChoice(
                  selected: _contentPolicy == ContentDuplicatePolicy.skip,
                  title: '跳过已存在的文件',
                  subtitle: '不重复添加到目标位置',
                  onTap: () =>
                      setState(() => _contentPolicy = ContentDuplicatePolicy.skip),
                ),
                const SizedBox(height: 6),
                _RadioChoice(
                  selected: _contentPolicy == ContentDuplicatePolicy.upload,
                  title: '仍然继续上传',
                  subtitle: '自动走秒传复用已有磁盘块，不占额外空间',
                  onTap: () =>
                      setState(() => _contentPolicy = ContentDuplicatePolicy.upload),
                ),
                const SizedBox(height: 8),
                Container(
                  constraints: const BoxConstraints(maxHeight: 140),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: YukiColors.paper,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: YukiColors.softer),
                  ),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: widget.contentDuplicates.length,
                    separatorBuilder: (ctx, idx) => const Divider(height: 8),
                    itemBuilder: (_, i) {
                      final item = widget.contentDuplicates[i];
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.relPath,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            item.locations,
                            style: const TextStyle(
                              fontSize: 11,
                              color: YukiColors.muted,
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],

              const SizedBox(height: 12),
              Text(
                '共 ${widget.totalFiles} 个 · 将上传 $willUpload 个${skipped > 0 ? ' · 跳过 $skipped 个' : ''}',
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
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('取消全部'),
        ),
        FilledButton(
          onPressed: canConfirm
              ? () {
                  final renames = <String, String>{};
                  for (final d in widget.dirConflicts) {
                    renames[d.original] = _dirControllers[d.original]!.text.trim();
                  }
                  Navigator.of(context).pop(ConflictDecision(
                    dirRenames: renames,
                    namePolicy: _namePolicy,
                    contentPolicy: _contentPolicy,
                  ));
                }
              : null,
          child: Text(willUpload > 0 ? '继续上传 ($willUpload)' : '全部跳过'),
        ),
      ],
    );
  }
}

class _RadioChoice extends StatelessWidget {
  final bool selected;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _RadioChoice({
    required this.selected,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? YukiColors.paperRaised : YukiColors.paper,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected ? YukiColors.ink : YukiColors.soft,
            width: selected ? 1.4 : 1,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_off,
              size: 18,
              color: selected ? YukiColors.red : YukiColors.muted,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                  Text(subtitle, style: const TextStyle(fontSize: 11.5, color: YukiColors.muted)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
