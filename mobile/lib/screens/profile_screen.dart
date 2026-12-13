import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/app_state.dart';
import '../services/format.dart';
import '../services/sse_client.dart';
import '../theme.dart';
import '../widgets/upload_queue_sheet.dart';
import 'login_screen.dart';
import 'settings_screen.dart';

/// 「我的」Tab：展示用户头像（站点 favicon）、账号状态、三空间配额、上传队列入口与设置页入口；
/// 右上角为「连接诊断 / 测速」按钮（带实时 SSE 状态指示灯），不再与列表设置入口重复。
class ProfileScreen extends StatelessWidget {
  final AppState appState;

  const ProfileScreen({super.key, required this.appState});

  void _openConnectionDiagnostics(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (ctx) => _ConnectionDiagnosticsDialog(appState: appState),
    );
  }

  void _openChangePasswordDialog(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (ctx) => _ChangePasswordDialog(appState: appState),
    );
  }

  void _openSessionsSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: YukiColors.paperRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => _SessionsSheet(appState: appState),
    );
  }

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
              ValueListenableBuilder<SseStatus>(
                valueListenable: appState.sseStatus,
                builder: (ctx, status, innerChild) {
                  final Color dotColor;
                  switch (status) {
                    case SseStatus.connected:
                      dotColor = const Color(0xFF2E8B57);
                    case SseStatus.connecting:
                    case SseStatus.reconnecting:
                      dotColor = const Color(0xFFD99B1C);
                    case SseStatus.disconnected:
                      dotColor = appState.hasServerUrl
                          ? YukiColors.red
                          : YukiColors.muted;
                  }
                  return Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Tooltip(
                      message: '连接状态与测速',
                      child: InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () => _openConnectionDiagnostics(context),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: YukiColors.paperRaised,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: YukiColors.soft),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: dotColor,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 6),
                              const Icon(Icons.speed_rounded,
                                  size: 16, color: YukiColors.ink),
                              const SizedBox(width: 4),
                              const Text(
                                '测速',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: YukiColors.ink,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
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
                            border:
                                Border.all(color: YukiColors.soft, width: 1.5),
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
                                  builder: (ctx) =>
                                      LoginScreen(appState: appState),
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
                                icon:
                                    const Icon(Icons.refresh_rounded, size: 18),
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
                            onTap: () =>
                                showUploadQueueSheet(context, appState),
                          );
                        },
                      ),
                      const Divider(),
                      if (user != null) ...[
                        ListTile(
                          leading: const Icon(Icons.lock_reset_rounded),
                          title: const Text('修改密码'),
                          subtitle: const Text('修改当前账号密码并可选注销其他设备'),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => _openChangePasswordDialog(context),
                        ),
                        const Divider(),
                        ListTile(
                          leading: const Icon(Icons.devices_rounded),
                          title: const Text('登录设备与会话'),
                          subtitle: const Text('查看活跃会话并支持远程踢下线'),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => _openSessionsSheet(context),
                        ),
                        const Divider(),
                      ],
                      ListTile(
                        leading: const Icon(Icons.settings_outlined),
                        title: const Text('设置'),
                        subtitle: const Text('服务器地址、秒传、默认布局与图片缓存'),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (ctx) =>
                                  SettingsScreen(appState: appState),
                            ),
                          );
                        },
                      ),
                      const Divider(),
                      ListTile(
                        leading: const Icon(Icons.info_outline_rounded),
                        title: const Text('关于 YukiPan'),
                        subtitle: const Text('YukiPan 私人云盘客户端 v0.3.0'),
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
                                      style: TextStyle(
                                          fontWeight: FontWeight.w800)),
                                ],
                              ),
                              content: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('版本：0.3.0'),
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
                                    '私有文件柜 · 公开图床时间线与检索 · SSE 实时同步 · 访客命名密钥空间',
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

class _ConnectionDiagnosticsDialog extends StatefulWidget {
  final AppState appState;

  const _ConnectionDiagnosticsDialog({required this.appState});

  @override
  State<_ConnectionDiagnosticsDialog> createState() =>
      _ConnectionDiagnosticsDialogState();
}

class _ConnectionDiagnosticsDialogState
    extends State<_ConnectionDiagnosticsDialog> {
  bool _testing = false;
  ConnectionDiagResult? _result;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    if (_testing) return;
    setState(() => _testing = true);
    final res = await widget.appState.runConnectionDiagnostics();
    if (!mounted) return;
    setState(() {
      _result = res;
      _testing = false;
    });
  }

  String _sseLabel(SseStatus s) {
    switch (s) {
      case SseStatus.connected:
        return '已连接（多端变更自动同步）';
      case SseStatus.connecting:
        return '正在建立长连接…';
      case SseStatus.reconnecting:
        return '断线重连中…';
      case SseStatus.disconnected:
        return '未连接';
    }
  }

  Color _sseColor(SseStatus s) {
    switch (s) {
      case SseStatus.connected:
        return const Color(0xFF2E8B57);
      case SseStatus.connecting:
      case SseStatus.reconnecting:
        return const Color(0xFFD99B1C);
      case SseStatus.disconnected:
        return YukiColors.red;
    }
  }

  Color _rttColor(int ms) {
    if (ms <= 120) return const Color(0xFF2E8B57);
    if (ms <= 350) return const Color(0xFFD99B1C);
    return YukiColors.red;
  }

  @override
  Widget build(BuildContext context) {
    final res = _result;
    return AlertDialog(
      backgroundColor: YukiColors.paperRaised,
      title: const Row(
        children: [
          Icon(Icons.speed_rounded, color: YukiColors.red, size: 21),
          SizedBox(width: 8),
          Text('连接诊断与测速',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
        ],
      ),
      content: SizedBox(
        width: 340,
        child: _testing && res == null
            ? const Padding(
                padding: EdgeInsets.symmetric(vertical: 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(
                        strokeWidth: 2.5, color: YukiColors.red),
                    SizedBox(height: 12),
                    Text('正在探测服务器延迟与连接状态…',
                        style: TextStyle(fontSize: 13, color: YukiColors.muted)),
                  ],
                ),
              )
            : res == null
                ? const SizedBox.shrink()
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _DiagRow(
                        label: '服务器',
                        value: res.serverConfigured ? res.baseUrl : '尚未配置',
                        mono: true,
                      ),
                      const Divider(height: 18),
                      _DiagRow(
                        label: '接口延迟',
                        value: res.health.ok
                            ? '${res.health.rttMs} ms（连通正常）'
                            : (res.health.error ?? '无法连接'),
                        valueColor: res.health.ok
                            ? _rttColor(res.health.rttMs)
                            : YukiColors.red,
                        mono: res.health.ok,
                      ),
                      const SizedBox(height: 10),
                      _DiagRow(
                        label: '登录会话',
                        value: !res.health.ok
                            ? '待服务连通后检测'
                            : res.sessionChecked
                                ? (res.sessionValid
                                    ? '有效（${res.username ?? ''}）'
                                    : (res.sessionMessage ?? '已失效'))
                                : (res.sessionMessage ?? '未登录'),
                        valueColor: res.sessionChecked
                            ? (res.sessionValid
                                ? const Color(0xFF2E8B57)
                                : YukiColors.red)
                            : YukiColors.muted,
                      ),
                      const SizedBox(height: 10),
                      if (res.health.ok && res.health.version != null) ...[
                        _DiagRow(
                          label: '后端状态',
                          value:
                              'v${res.health.version} · DB:${res.health.dbOk == true ? "正常" : "未知"} · Redis:${res.health.redisOk == true ? "正常" : "降级"}',
                          mono: true,
                        ),
                        const SizedBox(height: 10),
                      ],
                      ValueListenableBuilder<SseStatus>(
                        valueListenable: widget.appState.sseStatus,
                        builder: (ctx, sseNow, innerChild) => _DiagRow(
                          label: '实时同步',
                          value: _sseLabel(sseNow),
                          valueColor: _sseColor(sseNow),
                        ),
                      ),
                    ],
                  ),
      ),
      actions: [
        if (res != null && !res.serverConfigured)
          TextButton(
            onPressed: () {
              Navigator.of(context).pop();
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (ctx) => SettingsScreen(appState: widget.appState),
                ),
              );
            },
            child: const Text('去配置服务器'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        FilledButton.icon(
          onPressed: _testing ? null : _run,
          icon: _testing
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: YukiColors.paper),
                )
              : const Icon(Icons.refresh_rounded, size: 16),
          label: const Text('重新测速'),
        ),
      ],
    );
  }
}

class _DiagRow extends StatelessWidget {
  final String label;
  final String value;
  final Color? valueColor;
  final bool mono;

  const _DiagRow({
    required this.label,
    required this.value,
    this.valueColor,
    this.mono = false,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 68,
          child: Text(
            label,
            style: const TextStyle(fontSize: 12.5, color: YukiColors.muted),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              fontFamily: mono ? 'monospace' : null,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: valueColor ?? YukiColors.ink,
            ),
          ),
        ),
      ],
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

class _ChangePasswordDialog extends StatefulWidget {
  final AppState appState;

  const _ChangePasswordDialog({required this.appState});

  @override
  State<_ChangePasswordDialog> createState() => _ChangePasswordDialogState();
}

class _ChangePasswordDialogState extends State<_ChangePasswordDialog> {
  final _oldCtrl = TextEditingController();
  final _newCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  bool _revokeOthers = true;
  bool _busy = false;
  String? _err;

  @override
  void dispose() {
    _oldCtrl.dispose();
    _newCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final oldPw = _oldCtrl.text;
    final newPw = _newCtrl.text;
    if (oldPw.isEmpty) {
      setState(() => _err = '请输入当前密码');
      return;
    }
    if (newPw.length < 6) {
      setState(() => _err = '新密码至少 6 位');
      return;
    }
    if (newPw != _confirmCtrl.text) {
      setState(() => _err = '两次输入的新密码不一致');
      return;
    }
    setState(() {
      _busy = true;
      _err = null;
    });
    try {
      final revoked = await widget.appState.api.changePassword(
        oldPassword: oldPw,
        newPassword: newPw,
        revokeOthers: _revokeOthers,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(revoked > 0
              ? '密码已修改，并已注销其他 $revoked 台设备'
              : '密码修改成功'),
        ),
      );
    } catch (e) {
      if (mounted) setState(() => _err = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: YukiColors.paperRaised,
      title: const Text('修改密码',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _oldCtrl,
              obscureText: true,
              decoration: const InputDecoration(labelText: '当前密码'),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _newCtrl,
              obscureText: true,
              decoration: const InputDecoration(labelText: '新密码（至少 6 位）'),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _confirmCtrl,
              obscureText: true,
              decoration: const InputDecoration(labelText: '确认新密码'),
            ),
            const SizedBox(height: 8),
            CheckboxListTile(
              value: _revokeOthers,
              onChanged: (v) => setState(() => _revokeOthers = v ?? true),
              contentPadding: EdgeInsets.zero,
              title: const Text('同时注销其他设备会话', style: TextStyle(fontSize: 13)),
            ),
            if (_err != null) ...[
              const SizedBox(height: 6),
              Text(_err!,
                  style: const TextStyle(color: YukiColors.red, fontSize: 12.5)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: Text(_busy ? '提交中…' : '保存新密码'),
        ),
      ],
    );
  }
}

class _SessionsSheet extends StatefulWidget {
  final AppState appState;

  const _SessionsSheet({required this.appState});

  @override
  State<_SessionsSheet> createState() => _SessionsSheetState();
}

class _SessionsSheetState extends State<_SessionsSheet> {
  List<SessionView> _items = [];
  bool _loading = true;
  String? _err;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _err = null;
    });
    try {
      final list = await widget.appState.api.listSessions();
      if (!mounted) return;
      setState(() => _items = list);
    } catch (e) {
      if (mounted) setState(() => _err = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _revoke({String? id, bool othersOnly = false}) async {
    setState(() => _busy = true);
    try {
      final n = await widget.appState.api
          .revokeSession(id: id, othersOnly: othersOnly);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(othersOnly
              ? (n > 0 ? '已注销其他 $n 台设备' : '暂无其他活跃设备')
              : '已踢下线该设备'),
        ),
      );
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('操作失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _shortUa(String ua) {
    if (ua.isEmpty) return '未知设备';
    if (ua.contains('Dart')) return 'YukiPan Flutter 客户端';
    if (ua.contains('Android')) return 'Android 浏览器';
    if (ua.contains('iPhone') || ua.contains('iPad')) return 'iOS 浏览器';
    if (ua.contains('Edg/')) return 'Edge 浏览器';
    if (ua.contains('Chrome/')) return 'Chrome 浏览器';
    if (ua.contains('Firefox/')) return 'Firefox 浏览器';
    return ua.length > 40 ? '${ua.substring(0, 40)}…' : ua;
  }

  @override
  Widget build(BuildContext context) {
    final othersCount = _items.where((s) => !s.isCurrent).length;
    return DraggableScrollableSheet(
      initialChildSize: 0.65,
      minChildSize: 0.4,
      maxChildSize: 0.9,
      expand: false,
      builder: (ctx, scrollCtrl) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 10, 8),
            child: Row(
              children: [
                Text(
                  '活跃登录设备 (${_items.length})',
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w800),
                ),
                const Spacer(),
                if (othersCount > 0)
                  TextButton(
                    onPressed: _busy ? null : () => _revoke(othersOnly: true),
                    child: const Text('踢出其他全部'),
                  ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(ctx).pop(),
                ),
              ],
            ),
          ),
          const Divider(),
          if (_loading)
            const Expanded(
              child: Center(
                child: CircularProgressIndicator(color: YukiColors.red),
              ),
            )
          else if (_err != null)
            Expanded(
              child: Center(
                child: Text(_err!,
                    style: const TextStyle(color: YukiColors.red)),
              ),
            )
          else
            Expanded(
              child: ListView.separated(
                controller: scrollCtrl,
                padding: const EdgeInsets.all(14),
                itemCount: _items.length,
                separatorBuilder: (c, idx) => const Divider(height: 16),
                itemBuilder: (c, i) {
                  final s = _items[i];
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      s.userAgent.contains('Dart')
                          ? Icons.smartphone_rounded
                          : Icons.computer_rounded,
                      color: s.isCurrent ? const Color(0xFF2E8B57) : YukiColors.muted,
                    ),
                    title: Row(
                      children: [
                        Flexible(
                          child: Text(
                            _shortUa(s.userAgent),
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 14, fontWeight: FontWeight.w600),
                          ),
                        ),
                        if (s.isCurrent) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 1),
                            decoration: BoxDecoration(
                              color: const Color(0x222E8B57),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: const Text(
                              '当前',
                              style: TextStyle(
                                fontSize: 10.5,
                                color: Color(0xFF2E8B57),
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    subtitle: Text(
                      'IP: ${s.ipAddress.isEmpty ? "未知" : s.ipAddress} · 活跃: ${fmtTime(s.lastSeenAt)}',
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        color: YukiColors.muted,
                      ),
                    ),
                    trailing: s.isCurrent
                        ? null
                        : OutlinedButton(
                            onPressed: _busy ? null : () => _revoke(id: s.id),
                            child: const Text('踢下线'),
                          ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}
