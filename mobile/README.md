# YukiPan 客户端 (`mobile/`)

跨平台客户端（Android 与 Linux 桌面端），与 Web 端功能全对等，默认不预设服务器地址，首次打开可自由配置并登录自己的 YukiPan 实例：

- **公开图床**：相册墙（卡片 / 列表布局切换）、标签筛选、新建相册、进入相册后上传图片或文件夹、双指缩放灯箱（含半透明标签胶囊、一键复制直链、原图下载、标签编辑、删除）。
- **私有文件**：面包屑目录导航、配额进度条、卡片 / 列表布局切换、轻量 WebP 缩略图与页内预览、可视化目标目录选择（支持选择器内新建目录）、新建文件夹/重命名/移动/删除、**多选批量分享到指定相册**、**整目录零拷贝分享到图床**、分享到访客空间（支持免密直链或绑定命名密钥）。
- **上传前智能预检弹窗**：
  - 同名目录 / 同名相册：强制手动改名；
  - 同名文件：支持「自动改名上传（如 `photo (1).jpg`）」或「取消上传重名文件」；
  - 已存在内容查重：按 SHA-256 批量查重，列出云端已有位置，支持跳过或零流量秒传复用。
- **访客空间**：
  - 已登录用户直达管理视图（「访客文件」与「临时密钥」双栏切换），支持密钥命名/改名、为文件绑定或换绑密钥、管理员直传文件、一键清空与吊销；
  - 未登录访客输入 8 位短码（`XXXX-XXXX`）即可查看该密钥名下的全部绑定文件并上传限时文件。
- **Android 原生能力**：支持浏览手机系统相册多选或整册上传，以及系统「分享 → YukiPan」直传。

## 本地开发与构建

```bash
cd mobile
flutter pub get
flutter analyze lib test
flutter test

# Linux 桌面端构建
flutter build linux --release

# Android APK 构建（需配置 Android SDK）
flutter build apk --release
```

## GitHub Actions 自动发布

- 推送 `mobile/` 变更会自动触发 [build-mobile-apk.yml](../.github/workflows/build-mobile-apk.yml) 验证并构建 APK Artifact；
- 推送版本 Tag（如 `0.1.0` 或 `v0.1.0`）会自动触发 [release.yml](../.github/workflows/release.yml)，并行构建 **Android APK** 与 **Linux x64 客户端压缩包**并自动附带到对应 GitHub Release。
