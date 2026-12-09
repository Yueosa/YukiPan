import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../services/api_client.dart';
import '../services/app_state.dart';
import '../theme.dart';

/// 专门的设置页面：
/// - 服务器连接与探活
/// - 秒传策略与列表/卡片默认布局
/// - 清除内存与磁盘图片缓存
/// - 后端直出模式 (direct=1) 严格仅在 kDebugMode 调试构建可见，正式 Release APK 彻底隐藏
class SettingsScreen extends StatefulWidget {
  final AppState appState;

  const SettingsScreen({super.key, required this.appState});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _clearingCache = false;

  Future<void> _editServerUrl() async {
    final ctrl = TextEditingController(text: widget.appState.api.baseUrl);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: YukiColors.paperRaised,
        title: const Text('服务器地址',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctrl,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                hintText: 'https://pan.example.com',
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              '切换为不同服务器地址时会自动清除旧站点登录态与临时密钥。',
              style: TextStyle(fontSize: 12, color: YukiColors.muted),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('保存并测试'),
          ),
        ],
      ),
    );
    final url = ctrl.text.trim();
    ctrl.dispose();
    if (ok != true) return;
    await widget.appState.setServerUrl(url);
    if (url.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已清空服务器地址')),
      );
      return;
    }
    try {
      final healthy = await YukiApiClient(baseUrl: url).health();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(healthy ? '服务器地址已更新且连接正常' : '已保存，但服务器探活异常'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存，连接测试失败：$e')),
      );
    }
  }

  Future<void> _clearImageCache() async {
    if (_clearingCache) return;
    setState(() => _clearingCache = true);
    try {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      final tmp = await getTemporaryDirectory();
      final cacheDir = Directory(p.join(tmp.path, 'libCachedImageData'));
      if (await cacheDir.exists()) {
        await cacheDir.delete(recursive: true);
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('图片与缩略图缓存已清除')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('清理缓存失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _clearingCache = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, child) {
        return Scaffold(
          appBar: AppBar(title: const Text('设置')),
          body: ListView(
            padding: const EdgeInsets.all(14),
            children: [
              const _SectionLabel('连接与传输'),
              Card(
                child: Column(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.dns_outlined),
                      title: const Text('服务器地址'),
                      subtitle: Text(
                        widget.appState.hasServerUrl
                            ? widget.appState.api.baseUrl
                            : '未配置（点击填写服务器地址）',
                        style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                      ),
                      trailing: const Icon(Icons.edit_outlined, size: 18),
                      onTap: _editServerUrl,
                    ),
                    const Divider(),
                    SwitchListTile(
                      secondary: const Icon(Icons.bolt_outlined),
                      title: const Text('优先秒传尝试'),
                      subtitle: const Text('上传前校验 SHA-256，命中云端已有内容时零流量秒传'),
                      value: widget.appState.instantTry,
                      onChanged: widget.appState.setInstantTry,
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 16),
              const _SectionLabel('界面与布局'),
              Card(
                child: Column(
                  children: [
                    SwitchListTile(
                      secondary: const Icon(Icons.grid_view_outlined),
                      title: const Text('私有文件使用卡片模式'),
                      subtitle: const Text('开启后以双列卡片预览缩略图，关闭为紧凑列表'),
                      value: widget.appState.filesCardMode,
                      onChanged: widget.appState.setFilesCardMode,
                    ),
                    const Divider(),
                    SwitchListTile(
                      secondary: const Icon(Icons.photo_album_outlined),
                      title: const Text('图床相册墙使用卡片模式'),
                      subtitle: const Text('开启后以双列封面展示相册，关闭为列表模式'),
                      value: widget.appState.albumsCardMode,
                      onChanged: widget.appState.setAlbumsCardMode,
                    ),
                    const Divider(),
                    SwitchListTile(
                      secondary: const Icon(Icons.view_list_outlined),
                      title: const Text('相册内图片使用列表模式'),
                      subtitle: const Text('开启后展示文件名、大小与标签详情，关闭为三列画廊'),
                      value: widget.appState.wallListMode,
                      onChanged: widget.appState.setWallListMode,
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 16),
              const _SectionLabel('存储与缓存'),
              Card(
                child: ListTile(
                  leading: const Icon(Icons.cleaning_services_outlined),
                  title: const Text('清除图片与缩略图缓存'),
                  subtitle: const Text('释放本地缩略图缓存，下次浏览重新拉取'),
                  trailing: _clearingCache
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: YukiColors.red),
                        )
                      : const Icon(Icons.chevron_right_rounded),
                  onTap: _clearingCache ? null : _clearImageCache,
                ),
              ),

              // 严格仅在 Debug 构建中暴露开发者直出开关，正式 Release APK 不编译此区块
              if (kDebugMode) ...[
                const SizedBox(height: 16),
                const _SectionLabel('调试选项 (仅 Debug 构建可见)'),
                Card(
                  child: SwitchListTile(
                    secondary: const Icon(Icons.developer_mode_outlined,
                        color: YukiColors.red),
                    title: const Text('后端直出模式 (direct=1)'),
                    subtitle: const Text('直连本地开发后端无 Nginx 时使用，正式包自动关闭'),
                    value: widget.appState.directDownload,
                    onChanged: widget.appState.setDirectDownload,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String text;

  const _SectionLabel(this.text);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 6),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w700,
          color: YukiColors.muted,
        ),
      ),
    );
  }
}
