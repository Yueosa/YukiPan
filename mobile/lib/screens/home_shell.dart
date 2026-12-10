import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/app_state.dart';
import '../services/share_receiver.dart';
import '../theme.dart';
import '../widgets/share_incoming_sheet.dart';
import 'files_screen.dart';
import 'guest_screen.dart';
import 'photos_screen.dart';
import 'profile_screen.dart';

/// 4-Tab 主壳：图床 / 文件 / 访客 / 我的。
/// - 缓存 Tab 页面实例，不随上传队列频繁重建；
/// - 文件 Tab 进入多选模式时自动隐藏主底部导航栏，避免双底栏重叠；
/// - 冷启动收到系统分享时等待 appState.initialized 完成后再弹分享面板。
class HomeShell extends StatefulWidget {
  final AppState appState;

  const HomeShell({super.key, required this.appState});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> with WidgetsBindingObserver {
  int _tab = 0;
  bool _initialized = false;
  bool _hideBottomBarForPhotos = false;
  bool _hideBottomBarForFiles = false;
  List<LocalUploadItem>? _pendingShare;
  late final List<Widget> _pages;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initialized = widget.appState.initialized;
    _pages = [
      PhotosScreen(
        appState: widget.appState,
        onSelectionModeChanged: (selecting) {
          if (mounted && _hideBottomBarForPhotos != selecting) {
            setState(() => _hideBottomBarForPhotos = selecting);
          }
        },
      ),
      FilesScreen(
        appState: widget.appState,
        onSelectionModeChanged: (selecting) {
          if (mounted && _hideBottomBarForFiles != selecting) {
            setState(() => _hideBottomBarForFiles = selecting);
          }
        },
      ),
      GuestScreen(appState: widget.appState),
      ProfileScreen(appState: widget.appState),
    ];
    widget.appState.addListener(_onStateChanged);
    ShareReceiver.listen(_handleIncomingSharedFiles);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.appState.removeListener(_onStateChanged);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    widget.appState.onAppLifecycleChanged(state);
  }

  void _onStateChanged() {
    if (!_initialized && widget.appState.initialized) {
      setState(() => _initialized = true);
      final pending = _pendingShare;
      if (pending != null && pending.isNotEmpty) {
        _pendingShare = null;
        _presentShareSheet(pending);
      }
    }
  }

  void _handleIncomingSharedFiles(List<LocalUploadItem> items) {
    if (!mounted || items.isEmpty) return;
    if (!widget.appState.initialized) {
      _pendingShare = items;
      return;
    }
    _presentShareSheet(items);
  }

  void _presentShareSheet(List<LocalUploadItem> items) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showIncomingShareSheet(context, appState: widget.appState, items: items);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_initialized) {
      return Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: YukiColors.soft, width: 2),
                ),
                child: ClipOval(
                  child: Image.asset('assets/favicon.jpg', fit: BoxFit.cover),
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                'YukiPan',
                style: TextStyle(
                  fontSize: 23,
                  fontWeight: FontWeight.w900,
                  letterSpacing: -0.4,
                ),
              ),
              const SizedBox(height: 16),
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: YukiColors.red,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      body: IndexedStack(
        index: _tab,
        children: _pages,
      ),
      bottomNavigationBar: ((_hideBottomBarForPhotos && _tab == 0) ||
              (_hideBottomBarForFiles && _tab == 1))
          ? null
          : Container(
              decoration: const BoxDecoration(
                border: Border(top: BorderSide(color: YukiColors.softer)),
              ),
              child: NavigationBar(
                selectedIndex: _tab,
                onDestinationSelected: (i) => setState(() => _tab = i),
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.photo_library_outlined),
                    selectedIcon: Icon(Icons.photo_library_rounded),
                    label: '图床',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.folder_outlined),
                    selectedIcon: Icon(Icons.folder_rounded),
                    label: '文件',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.vpn_key_outlined),
                    selectedIcon: Icon(Icons.vpn_key_rounded),
                    label: '访客',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.person_outline_rounded),
                    selectedIcon: Icon(Icons.person_rounded),
                    label: '我的',
                  ),
                ],
              ),
            ),
    );
  }
}
