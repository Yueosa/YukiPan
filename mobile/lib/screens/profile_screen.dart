import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/app_state.dart';
import '../services/format.dart';
import '../theme.dart';
import '../widgets/upload_queue_sheet.dart';
import 'login_screen.dart';
import 'settings_screen.dart';

/// 「我的」Tab：展示用户头像（站点 favicon）、账号状态、三空间配额、上传队列入口及专门的设置页入口。
class ProfileScreen extends StatelessWidget {
  final AppState appState;

  const ProfileScreen({super.key, required this.appState});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appState,
      builder: (context, child) {
        final user = appState.user;
        final quota = appState.quota;
        final quotaError = appState.quotaError;

        return Scaffold(
          appBar: AppBar(
            title: const Text('我的'),
            actions: [
              YukiHeaderAction(
                icon: Icons.settings_outlined,
                tooltip: '设置',
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (ctx) => SettingsScreen(appState: appState),
                    ),
                  );
                },
              ),
              const SizedBox(width: 4),
            ],
          ),
          body: RefreshIndicator(
            onRefresh: appState.refreshQuota,
            child: ListView(
              padding: const EdgeInsets.all(14),
              children: [
                // 账号与站点头像卡片
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Row(
                      children: [
                        Container(
                          width: 54,
                          height: 54,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(color: YukiColors.soft, width: 1.5),
                          ),
                          child: ClipOval(
                            child: Image.asset(
                              'assets/favicon.jpg',
                              fit: BoxFit.cover,
                            ),
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                user != null ? user.username : '未登录',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                user != null
                                    ? appState.api.baseUrl
                                    : appState.hasServerUrl
                                        ? '${appState.api.baseUrl}（未登录）'
                                        : '尚未配置服务器地址',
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
                        const SizedBox(width: 8),
                        if (user != null)
                          OutlinedButton(
                            onPressed: () async {
                              await appState.logout();
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('已退出登录')),
                              );
                            },
                            child: const Text('退出'),
                          )
                        else
                          FilledButton(
                            onPressed: () {
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (ctx) => LoginScreen(appState: appState),
                                ),
                              );
                            },
                            child: const Text('登录'),
                          ),
                      ],
                    ),
                  ),
                ),

                const SizedBox(height: 12),

                // 三空间配额卡片（含加载失败重试）
                if (user != null) ...[
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.pie_chart_outline_rounded,
                                  size: 18, color: YukiColors.red),
                              const SizedBox(width: 6),
                              const Text(
                                '存储配额',
                                style: TextStyle(
                                    fontWeight: FontWeight.w800, fontSize: 15),
                              ),
                              const Spacer(),
                              IconButton(
                                tooltip: '刷新配额',
                                icon: const Icon(Icons.refresh_rounded, size: 18),
                                onPressed: appState.refreshQuota,
                              ),
                            ],
                          ),
                          if (quota == null && quotaError != null)
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '配额获取失败：$quotaError',
                                    style: const TextStyle(
                                        color: YukiColors.red, fontSize: 12.5),
                                  ),
                                ),
                                TextButton(
                                  onPressed: appState.refreshQuota,
                                  child: const Text('重试'),
                                ),
                              ],
                            )
                          else if (quota == null)
                            const Text(
                              '正在获取配额…',
                              style: TextStyle(color: YukiColors.muted),
                            )
                          else ...[
                            const SizedBox(height: 6),
                            _QuotaBar(label: '私有存储', q: quota.privateSpace),
                            const SizedBox(height: 12),
                            _QuotaBar(label: '公开图床', q: quota.images),
                            const SizedBox(height: 12),
                            _QuotaBar(label: '访客空间', q: quota.guest),
                            const Divider(height: 22),
                            Text(
                              '服务器磁盘可用：${fmtBytes(quota.disk.free)}（预留红线 ${fmtBytes(quota.disk.reserve)}）',
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.5,
                                color: YukiColors.muted,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],

                // 功能导航列表
                Card(
                  child: Column(
                    children: [
                      ValueListenableBuilder<int>(
                        valueListenable: appState.uploadTick,
                        builder: (ctx, tick, innerChild) {
                          final total = appState.uploads.length;
                          final active = appState.activeUploadCount;
                          return ListTile(
                            leading: const Icon(Icons.cloud_upload_outlined),
                            title: const Text('上传任务队列'),
                            subtitle: Text(
                              total == 0
                                  ? '当前无上传记录'
                                  : '总计 $total 条 · 进行中 $active 条',
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (active > 0)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 7, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: YukiColors.red,
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      '$active',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                const SizedBox(width: 4),
                                const Icon(Icons.chevron_right_rounded),
                              ],
                            ),
                            onTap: () => showUploadQueueSheet(context, appState),
                          );
                        },
                      ),
                      const Divider(),
                      ListTile(
                        leading: const Icon(Icons.settings_outlined),
                        title: const Text('设置'),
                        subtitle: const Text('服务器地址、秒传、默认布局与图片缓存'),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (ctx) => SettingsScreen(appState: appState),
                            ),
                          );
                        },
                      ),
                      const Divider(),
                      ListTile(
                        leading: const Icon(Icons.info_outline_rounded),
                        title: const Text('关于 YukiPan'),
                        subtitle: const Text('YukiPan 私人云盘客户端 v0.1.0'),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () {
                          showDialog<void>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              backgroundColor: YukiColors.paperRaised,
                              title: Row(
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(8),
                                    child: Image.asset(
                                      'assets/favicon.jpg',
                                      width: 28,
                                      height: 28,
                                      fit: BoxFit.cover,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  const Text('YukiPan',
                                      style: TextStyle(fontWeight: FontWeight.w800)),
                                ],
                              ),
                              content: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('版本：0.1.0'),
                                  const SizedBox(height: 6),
                                  Text(
                                    '服务器：${appState.hasServerUrl ? appState.api.baseUrl : '未配置'}',
                                    style: const TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: 12,
                                      color: YukiColors.muted,
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  const Text(
                                    '私有文件柜 · 公开图床相册 · 访客命名密钥空间',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: YukiColors.muted,
                                    ),
                                  ),
                                ],
                              ),
                              actions: [
                                FilledButton(
                                  onPressed: () => Navigator.of(ctx).pop(),
                                  child: const Text('好'),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _QuotaBar extends StatelessWidget {
  final String label;
  final SpaceQuota q;

  const _QuotaBar({required this.label, required this.q});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(label,
                style:
                    const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
            const Spacer(),
            Text(
              '${fmtBytes(q.used)} / ${fmtBytes(q.limit)}',
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 11.5,
                color: YukiColors.muted,
              ),
            ),
          ],
        ),
        const SizedBox(height: 5),
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            value: q.ratio,
            minHeight: 5,
            backgroundColor: YukiColors.soft,
            valueColor: const AlwaysStoppedAnimation(YukiColors.red),
          ),
        ),
      ],
    );
  }
}
