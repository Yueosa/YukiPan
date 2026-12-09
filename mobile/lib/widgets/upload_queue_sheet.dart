import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../services/format.dart';
import '../theme.dart';

void showUploadQueueSheet(BuildContext context, AppState appState) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: YukiColors.paperRaised,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (_) => _UploadQueueSheet(appState: appState),
  );
}

class _UploadQueueSheet extends StatelessWidget {
  final AppState appState;

  const _UploadQueueSheet({required this.appState});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: appState.uploadTick,
      builder: (ctx, tick, child) {
        final tasks = appState.uploads;
        return DraggableScrollableSheet(
          initialChildSize: 0.6,
          minChildSize: 0.35,
          maxChildSize: 0.9,
          expand: false,
          builder: (_, scrollCtrl) => Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 10, 10),
                child: Row(
                  children: [
                    Text(
                      '上传队列 (${tasks.length})',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const Spacer(),
                    if (tasks.any((t) =>
                        t.phase == UploadTaskPhase.done ||
                        t.phase == UploadTaskPhase.error ||
                        t.phase == UploadTaskPhase.skipped))
                      TextButton(
                        onPressed: appState.clearFinishedUploads,
                        child: const Text('清除已结束'),
                      ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.of(ctx).pop(),
                    ),
                  ],
                ),
              ),
              const Divider(),
              if (tasks.isEmpty)
                const Expanded(
                  child: Center(
                    child: Text(
                      '暂无上传任务',
                      style: TextStyle(color: YukiColors.muted),
                    ),
                  ),
                )
              else
                Expanded(
                  child: ListView.separated(
                    controller: scrollCtrl,
                    padding: const EdgeInsets.all(14),
                    itemCount: tasks.length,
                    separatorBuilder: (ctx, idx) => const Divider(height: 16),
                    itemBuilder: (_, i) {
                      final t = tasks[i];
                      final isRunning = t.phase == UploadTaskPhase.queued ||
                          t.phase == UploadTaskPhase.hashing ||
                          t.phase == UploadTaskPhase.uploading;
                      String statusText;
                      Color statusColor = YukiColors.muted;
                      switch (t.phase) {
                        case UploadTaskPhase.queued:
                          statusText = '等待中';
                        case UploadTaskPhase.hashing:
                          statusText = '校验中';
                        case UploadTaskPhase.uploading:
                          statusText = '上传中 ${(t.progress * 100).round()}%';
                        case UploadTaskPhase.done:
                          statusText = t.note.isNotEmpty ? t.note : '完成';
                          statusColor = Colors.green.shade700;
                        case UploadTaskPhase.skipped:
                          statusText = t.note.isNotEmpty ? t.note : '已跳过';
                        case UploadTaskPhase.error:
                          statusText = t.error.isNotEmpty ? t.error : '失败';
                          statusColor = YukiColors.red;
                      }
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: YukiColors.softer,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  t.spaceLabel,
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  t.displayName,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                fmtBytes(t.size),
                                style: const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 11,
                                  color: YukiColors.muted,
                                ),
                              ),
                              if (isRunning)
                                IconButton(
                                  icon: const Icon(Icons.cancel_outlined,
                                      size: 18),
                                  tooltip: '取消',
                                  onPressed: () => appState.cancelUpload(t),
                                )
                              else
                                IconButton(
                                  icon: const Icon(Icons.close, size: 17),
                                  onPressed: () => appState.dismissUpload(t),
                                ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          LinearProgressIndicator(
                            value: t.phase == UploadTaskPhase.done
                                ? 1.0
                                : t.progress.clamp(0.0, 1.0),
                            minHeight: 3,
                            backgroundColor: YukiColors.soft,
                            valueColor: AlwaysStoppedAnimation(
                              t.phase == UploadTaskPhase.error
                                  ? YukiColors.muted
                                  : YukiColors.red,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            statusText,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: statusColor,
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
