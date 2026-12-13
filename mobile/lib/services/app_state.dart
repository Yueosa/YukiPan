import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'api_client.dart';
import 'cache_store.dart';
import 'sse_client.dart';

enum UploadTaskPhase { queued, hashing, uploading, done, error, skipped }

class UploadTask {
  final int id;
  final String displayName;
  final String spaceLabel; // '私有' | '图床' | '访客'
  final int size;
  UploadTaskPhase phase;
  double progress; // 0..1
  String note;
  String error;
  CancelToken? cancelToken;
  bool cancelled = false;
  int? batchId;
  Future<void> Function(UploadTask task)? runner;

  UploadTask({
    required this.id,
    required this.displayName,
    required this.spaceLabel,
    required this.size,
    this.phase = UploadTaskPhase.queued,
    this.progress = 0,
    this.note = '',
    this.error = '',
    this.batchId,
    this.runner,
  });

  bool get isActive =>
      phase == UploadTaskPhase.queued ||
      phase == UploadTaskPhase.hashing ||
      phase == UploadTaskPhase.uploading;

  bool get canRetry => phase == UploadTaskPhase.error && runner != null;
}

class _UploadBatchTracker {
  int remaining;
  final VoidCallback? onDone;

  _UploadBatchTracker({required this.remaining, this.onDone});
}

class ConnectionDiagResult {
  final bool serverConfigured;
  final String baseUrl;
  final HealthProbeResult health;
  final bool sessionChecked;
  final bool sessionValid;
  final String? username;
  final String? sessionMessage;
  final SseStatus sseStatus;

  const ConnectionDiagResult({
    required this.serverConfigured,
    required this.baseUrl,
    required this.health,
    required this.sessionChecked,
    required this.sessionValid,
    this.username,
    this.sessionMessage,
    required this.sseStatus,
  });
}

class AppState extends ChangeNotifier {
  static const _kServerUrl = 'yukipan_server_url';
  static const _kSessionToken = 'yukipan_session_token';
  static const _kInstantTry = 'yukipan_instant_try';
  static const _kDirectDownload = 'yukipan_direct_download';
  static const _kGuestKey = 'yukipan_guest_key';
  static const _kGuestKeyNote = 'yukipan_guest_key_note';
  static const _kGuestExpiresAt = 'yukipan_guest_expires_at';
  static const _kFilesCardMode = 'yukipan_files_card_mode';
  static const _kAlbumsCardMode = 'yukipan_albums_card_mode';
  static const _kWallListMode = 'yukipan_wall_list_mode';

  static const defaultServerUrl = '';

  late final YukiApiClient api;
  final CacheStore cache = CacheStore();
  late final SseClient sse;
  SharedPreferences? _prefs;

  bool initialized = false;
  UserInfo? user;
  QuotaView? quota;
  String? quotaError;
  bool instantTry = true;
  bool _directDownload = false;

  // 布局偏好（列表模式 / 卡片模式）
  bool filesCardMode = false;
  bool albumsCardMode = true;
  bool wallListMode = false;

  // 访客临时密钥持久化状态
  String? guestKey;
  String guestKeyNote = '';
  DateTime? guestExpiresAt;

  // 跨 Tab 与 SSE 刷新版本号
  int guestRevision = 0;
  int photosRevision = 0;
  int filesRevision = 0;

  // SSE 防抖合并器（避免批量上传时高频触发多次刷新）
  final Map<String, Timer> _sseDebounce = {};

  // 独立上传队列通知器（3 路并发 worker 调度，避免上传进度每帧触发全量 4 个主 Tab 重建）
  static const int maxConcurrentUploads = 3;
  final ValueNotifier<int> uploadTick = ValueNotifier<int>(0);
  int _uploadSeq = 0;
  int _batchSeq = 0;
  int _activeUploadWorkers = 0;
  final Map<int, _UploadBatchTracker> _batchTrackers = {};
  final List<UploadTask> uploads = [];

  AppState() {
    api = YukiApiClient(baseUrl: defaultServerUrl);
    api.onUnauthorized = _handleUnauthorized;
    sse = SseClient(
      getBaseUrl: () => api.baseUrl,
      getHeaders: () => api.authHeaders,
      onSync: _onSseSync,
      onResync: _onSseResync,
    );
  }

  ValueListenable<SseStatus> get sseStatus => sse.status;

  /// 正式 Release APK 强制关闭后端直出模式，仅 Debug 调试环境允许开启。
  bool get directDownload => kDebugMode && _directDownload;

  bool get hasServerUrl => api.hasBaseUrl;

  bool get isLoggedIn => user != null;

  int get activeUploadCount => uploads
      .where((t) =>
          t.phase == UploadTaskPhase.queued ||
          t.phase == UploadTaskPhase.hashing ||
          t.phase == UploadTaskPhase.uploading)
      .length;

  /// 非阻塞冷启动：立即从本地 SWR 缓存恢复用户、配额与配置并进入主界面，
  /// 随后在后台异步复核会话、配额与访客密钥并建立 SSE 长连接。
  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    cache.attachPrefs(_prefs!);

    final savedUrl = _prefs?.getString(_kServerUrl) ?? defaultServerUrl;
    final savedToken = _prefs?.getString(_kSessionToken);
    instantTry = _prefs?.getBool(_kInstantTry) ?? true;
    _directDownload =
        kDebugMode ? (_prefs?.getBool(_kDirectDownload) ?? false) : false;
    filesCardMode = _prefs?.getBool(_kFilesCardMode) ?? false;
    albumsCardMode = _prefs?.getBool(_kAlbumsCardMode) ?? true;
    wallListMode = _prefs?.getBool(_kWallListMode) ?? false;
    guestKey = _prefs?.getString(_kGuestKey);
    guestKeyNote = _prefs?.getString(_kGuestKeyNote) ?? '';
    final expIso = _prefs?.getString(_kGuestExpiresAt);
    guestExpiresAt = expIso != null ? DateTime.tryParse(expIso) : null;

    api.configure(
      baseUrl: savedUrl,
      sessionToken: savedToken,
      directDownload: directDownload,
    );

    if (api.hasBaseUrl && savedToken != null && savedToken.isNotEmpty) {
      user = cache.getUser(api.baseUrl);
      quota = cache.getQuota(api.baseUrl);
    }

    initialized = true;
    notifyListeners();

    if (api.hasBaseUrl) {
      unawaited(_revalidateSessionInBackground(savedToken));
      sse.connect();
    }
  }

  Future<void> _revalidateSessionInBackground(String? savedToken) async {
    final baseUrl = api.baseUrl;
    if (baseUrl.isEmpty) return;

    if (savedToken != null && savedToken.isNotEmpty) {
      try {
        final fresh = await api.me();
        if (api.baseUrl != baseUrl) return;
        final wasLoggedOut = user == null;
        user = fresh;
        await cache.setUser(baseUrl, fresh);
        if (wasLoggedOut) {
          filesRevision++;
          guestRevision++;
          photosRevision++;
        }
        notifyListeners();
        await refreshQuota();
      } on ApiException catch (e) {
        if (e.status == 401 && api.baseUrl == baseUrl) {
          user = null;
          quota = null;
          await _prefs?.remove(_kSessionToken);
          await cache.clearPrivateData(baseUrl);
          api.configure(clearToken: true);
          sse.reconnect();
          notifyListeners();
        }
      } catch (_) {}
    }

    if (api.hasBaseUrl && guestKey != null && guestKey!.isNotEmpty) {
      try {
        final (exp, note) = await api.verifyGuestKey(guestKey!);
        if (api.baseUrl != baseUrl) return;
        guestExpiresAt = exp;
        guestKeyNote = note;
        await _prefs?.setString(_kGuestExpiresAt, exp.toIso8601String());
        await _prefs?.setString(_kGuestKeyNote, note);
        notifyListeners();
      } on ApiException catch (e) {
        if (e.status == 403 && api.baseUrl == baseUrl) {
          await clearGuestKey();
        }
      } catch (_) {}
    }
  }

  void _onSseSync(String space, String action) {
    _sseDebounce[space]?.cancel();
    _sseDebounce[space] = Timer(const Duration(milliseconds: 250), () {
      _sseDebounce.remove(space);
      switch (space) {
        case 'photos':
          bumpPhotosRevision();
        case 'files':
          bumpFilesRevision();
        case 'guest':
          bumpGuestRevision();
        case 'quota':
          if (isLoggedIn) unawaited(refreshQuota());
      }
    });
  }

  void _onSseResync() {
    bumpPhotosRevision();
    if (isLoggedIn) {
      bumpFilesRevision();
      bumpGuestRevision();
      unawaited(refreshQuota());
    }
  }

  /// 应用前后台切换：后台主动暂停 SSE 省电，回前台自动恢复并静默同步。
  void onAppLifecycleChanged(AppLifecycleState state) {
    if (!api.hasBaseUrl) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      sse.pause();
    } else if (state == AppLifecycleState.resumed) {
      sse.resume();
      _onSseResync();
    }
  }

  /// 执行一键连接诊断与测速（/api/health RTT + /api/auth/me 会话校验 + SSE 状态）。
  Future<ConnectionDiagResult> runConnectionDiagnostics() async {
    if (!api.hasBaseUrl) {
      return const ConnectionDiagResult(
        serverConfigured: false,
        baseUrl: '',
        health: HealthProbeResult(ok: false, rttMs: 0, error: '尚未配置服务器地址'),
        sessionChecked: false,
        sessionValid: false,
        sseStatus: SseStatus.disconnected,
      );
    }

    final health = await api.probeHealth();
    var sessionChecked = false;
    var sessionValid = false;
    String? username = user?.username;
    String? sessionMsg;

    if (health.ok) {
      if (api.sessionToken != null && api.sessionToken!.isNotEmpty) {
        sessionChecked = true;
        try {
          final fresh = await api.me();
          user = fresh;
          username = fresh.username;
          sessionValid = true;
          await cache.setUser(api.baseUrl, fresh);
          notifyListeners();
        } on ApiException catch (e) {
          sessionValid = false;
          sessionMsg = e.status == 401 ? '会话已过期，请重新登录' : e.message;
        } catch (e) {
          sessionValid = false;
          sessionMsg = e.toString();
        }
      } else {
        sessionMsg = '当前为未登录状态（可浏览公开图床与访客空间）';
      }

      if (sse.status.value == SseStatus.disconnected ||
          sse.status.value == SseStatus.reconnecting) {
        sse.reconnect();
      }
    }

    return ConnectionDiagResult(
      serverConfigured: true,
      baseUrl: api.baseUrl,
      health: health,
      sessionChecked: sessionChecked,
      sessionValid: sessionValid,
      username: username,
      sessionMessage: sessionMsg,
      sseStatus: sse.status.value,
    );
  }

  void _handleUnauthorized() {
    if (user == null) return;
    final base = api.baseUrl;
    user = null;
    quota = null;
    _prefs?.remove(_kSessionToken);
    unawaited(cache.clearPrivateData(base));
    api.configure(clearToken: true);
    sse.reconnect();
    notifyListeners();
  }

  /// 切换服务器地址时若域名变化，立即清理旧站会话、缓存与访客密钥防跨源泄漏。
  Future<void> setServerUrl(String url) async {
    final oldBase = api.baseUrl;
    api.configure(baseUrl: url);
    await _prefs?.setString(_kServerUrl, api.baseUrl);
    if (oldBase != api.baseUrl) {
      user = null;
      quota = null;
      quotaError = null;
      await _prefs?.remove(_kSessionToken);
      if (oldBase.isNotEmpty) {
        await cache.clearPrivateData(oldBase);
      }
      api.configure(clearToken: true);
      await clearGuestKey();
      if (api.hasBaseUrl) {
        sse.connect();
      } else {
        sse.disconnect();
      }
    }
    notifyListeners();
  }

  Future<void> setInstantTry(bool value) async {
    instantTry = value;
    await _prefs?.setBool(_kInstantTry, value);
    notifyListeners();
  }

  Future<void> setDirectDownload(bool value) async {
    if (!kDebugMode) return;
    _directDownload = value;
    api.configure(directDownload: directDownload);
    await _prefs?.setBool(_kDirectDownload, value);
    notifyListeners();
  }

  Future<void> setFilesCardMode(bool value) async {
    filesCardMode = value;
    await _prefs?.setBool(_kFilesCardMode, value);
    notifyListeners();
  }

  Future<void> setAlbumsCardMode(bool value) async {
    albumsCardMode = value;
    await _prefs?.setBool(_kAlbumsCardMode, value);
    notifyListeners();
  }

  Future<void> setWallListMode(bool value) async {
    wallListMode = value;
    await _prefs?.setBool(_kWallListMode, value);
    notifyListeners();
  }

  void bumpGuestRevision() {
    guestRevision++;
    notifyListeners();
  }

  void bumpPhotosRevision() {
    photosRevision++;
    notifyListeners();
  }

  void bumpFilesRevision() {
    filesRevision++;
    notifyListeners();
  }

  Future<void> login(String serverUrl, String username, String password) async {
    final oldBase = api.baseUrl;
    api.configure(baseUrl: serverUrl);
    await _prefs?.setString(_kServerUrl, api.baseUrl);
    if (oldBase != api.baseUrl) {
      await clearGuestKey();
    }
    final (u, token) = await api.login(username, password);
    user = u;
    await _prefs?.setString(_kSessionToken, token);
    await cache.setUser(api.baseUrl, u);
    guestRevision++;
    photosRevision++;
    filesRevision++;
    sse.connect();
    await refreshQuota();
    notifyListeners();
  }

  Future<void> logout() async {
    final base = api.baseUrl;
    await api.logout();
    user = null;
    quota = null;
    quotaError = null;
    await _prefs?.remove(_kSessionToken);
    await cache.clearPrivateData(base);
    if (api.hasBaseUrl) {
      sse.reconnect();
    } else {
      sse.disconnect();
    }
    notifyListeners();
  }

  Future<void> refreshQuota() async {
    if (!isLoggedIn) {
      quota = null;
      quotaError = null;
      return;
    }
    try {
      quota = await api.getQuota();
      quotaError = null;
      await cache.setQuota(api.baseUrl, quota);
      notifyListeners();
    } catch (e) {
      quotaError = e.toString();
      notifyListeners();
    }
  }

  Future<void> saveGuestKey(String code, DateTime expiresAt,
      {String note = ''}) async {
    guestKey = code;
    guestKeyNote = note;
    guestExpiresAt = expiresAt;
    await _prefs?.setString(_kGuestKey, code);
    await _prefs?.setString(_kGuestKeyNote, note);
    await _prefs?.setString(_kGuestExpiresAt, expiresAt.toIso8601String());
    notifyListeners();
  }

  Future<void> clearGuestKey() async {
    guestKey = null;
    guestKeyNote = '';
    guestExpiresAt = null;
    await _prefs?.remove(_kGuestKey);
    await _prefs?.remove(_kGuestKeyNote);
    await _prefs?.remove(_kGuestExpiresAt);
    notifyListeners();
  }

  // ---------- 3 路并发后台上传队列管理（走独立 uploadTick 通知器） ----------

  UploadTask addUploadTask({
    required String displayName,
    required String spaceLabel,
    required int size,
    int? batchId,
    Future<void> Function(UploadTask task)? runner,
  }) {
    final task = UploadTask(
      id: ++_uploadSeq,
      displayName: displayName,
      spaceLabel: spaceLabel,
      size: size,
      batchId: batchId,
      runner: runner,
    );
    uploads.insert(0, task);
    uploadTick.value++;
    return task;
  }

  /// 批量将任务推入 3 路并发后台上传队列（立即返回，不阻塞用户继续添加更多批次）。
  int enqueueUploadTasks({
    required String spaceLabel,
    required List<
        ({
          String displayName,
          int size,
          Future<void> Function(UploadTask task) run,
        })> items,
    VoidCallback? onBatchDone,
  }) {
    if (items.isEmpty) return 0;
    final batchId = ++_batchSeq;
    _batchTrackers[batchId] = _UploadBatchTracker(
      remaining: items.length,
      onDone: onBatchDone,
    );
    for (final item in items) {
      uploads.insert(
        0,
        UploadTask(
          id: ++_uploadSeq,
          displayName: item.displayName,
          spaceLabel: spaceLabel,
          size: item.size,
          batchId: batchId,
          runner: item.run,
        ),
      );
    }
    // 保持队列长度合理
    if (uploads.length > 200) {
      uploads.removeWhere((t) =>
          uploads.length > 200 &&
          (t.phase == UploadTaskPhase.done ||
              t.phase == UploadTaskPhase.skipped));
    }
    uploadTick.value++;
    _pumpUploadQueue();
    return batchId;
  }

  void _pumpUploadQueue() {
    while (_activeUploadWorkers < maxConcurrentUploads) {
      UploadTask? next;
      for (var i = uploads.length - 1; i >= 0; i--) {
        final t = uploads[i];
        if (t.phase == UploadTaskPhase.queued && t.runner != null) {
          next = t;
          break;
        }
      }
      if (next == null) break;
      _activeUploadWorkers++;
      unawaited(_executeQueuedTask(next));
    }
  }

  Future<void> _executeQueuedTask(UploadTask task) async {
    final run = task.runner;
    if (run == null || task.cancelled) {
      _activeUploadWorkers--;
      _finishBatchItem(task.batchId);
      _pumpUploadQueue();
      return;
    }
    task.phase = UploadTaskPhase.uploading;
    task.progress = 0;
    task.error = '';
    task.cancelToken = CancelToken();
    uploadTick.value++;
    try {
      await run(task);
      if (task.cancelled) {
        task.phase = UploadTaskPhase.error;
        task.error = '已取消';
      } else if (task.phase != UploadTaskPhase.done) {
        task.phase = UploadTaskPhase.done;
        task.progress = 1.0;
      }
    } catch (e) {
      task.phase = UploadTaskPhase.error;
      task.error = task.cancelled ? '已取消' : e.toString();
    } finally {
      task.cancelToken = null;
      _activeUploadWorkers--;
      uploadTick.value++;
      _finishBatchItem(task.batchId);
      _pumpUploadQueue();
    }
  }

  void _finishBatchItem(int? batchId) {
    if (batchId == null) return;
    final tracker = _batchTrackers[batchId];
    if (tracker == null) return;
    tracker.remaining -= 1;
    if (tracker.remaining <= 0) {
      _batchTrackers.remove(batchId);
      try {
        tracker.onDone?.call();
      } catch (_) {}
    }
  }

  void notifyUploadUpdate() {
    uploadTick.value++;
  }

  void cancelUpload(UploadTask task) {
    final wasQueued = task.phase == UploadTaskPhase.queued;
    task.cancelled = true;
    task.cancelToken?.cancel('用户取消');
    if (task.phase != UploadTaskPhase.done) {
      task.phase = UploadTaskPhase.error;
      task.error = '已取消';
    }
    if (wasQueued && task.runner != null) {
      _finishBatchItem(task.batchId);
    }
    uploadTick.value++;
  }

  void cancelAllUploads() {
    for (final t in List<UploadTask>.from(uploads)) {
      if (t.isActive) {
        cancelUpload(t);
      }
    }
  }

  void retryUpload(UploadTask task) {
    if (!task.canRetry) return;
    task.cancelled = false;
    task.error = '';
    task.note = '';
    task.progress = 0;
    task.phase = UploadTaskPhase.queued;
    task.batchId = null;
    uploadTick.value++;
    _pumpUploadQueue();
  }

  void retryAllFailedUploads() {
    var count = 0;
    for (final t in uploads) {
      if (t.canRetry) {
        t.cancelled = false;
        t.error = '';
        t.note = '';
        t.progress = 0;
        t.phase = UploadTaskPhase.queued;
        t.batchId = null;
        count++;
      }
    }
    if (count > 0) {
      uploadTick.value++;
      _pumpUploadQueue();
    }
  }

  void dismissUpload(UploadTask task) {
    uploads.removeWhere((t) => t.id == task.id);
    uploadTick.value++;
  }

  void clearFinishedUploads() {
    uploads.removeWhere((t) =>
        t.phase == UploadTaskPhase.done ||
        t.phase == UploadTaskPhase.error ||
        t.phase == UploadTaskPhase.skipped);
    uploadTick.value++;
  }

  @override
  void dispose() {
    for (final t in _sseDebounce.values) {
      t.cancel();
    }
    _sseDebounce.clear();
    sse.dispose();
    uploadTick.dispose();
    super.dispose();
  }
}
