import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'api_client.dart';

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

  UploadTask({
    required this.id,
    required this.displayName,
    required this.spaceLabel,
    required this.size,
    this.phase = UploadTaskPhase.queued,
    this.progress = 0,
    this.note = '',
    this.error = '',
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

  // 跨 Tab 刷新版本号（解决 IndexedStack 下某 Tab 共享/上传后另一 Tab 数据陈旧）
  int guestRevision = 0;
  int photosRevision = 0;
  int filesRevision = 0;

  // 独立上传队列通知器（避免上传进度每帧触发全量 4 个主 Tab 重建）
  final ValueNotifier<int> uploadTick = ValueNotifier<int>(0);
  int _uploadSeq = 0;
  final List<UploadTask> uploads = [];

  AppState() {
    api = YukiApiClient(baseUrl: defaultServerUrl);
    api.onUnauthorized = _handleUnauthorized;
  }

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

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    final savedUrl = _prefs?.getString(_kServerUrl) ?? defaultServerUrl;
    final savedToken = _prefs?.getString(_kSessionToken);
    instantTry = _prefs?.getBool(_kInstantTry) ?? true;
    _directDownload = kDebugMode ? (_prefs?.getBool(_kDirectDownload) ?? false) : false;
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

    // 启动恢复会话: 仅在已配置服务器且明确收到 401 时清本地 Token, 断网/临时抖动保留凭据
    if (api.hasBaseUrl && savedToken != null && savedToken.isNotEmpty) {
      try {
        user = await api.me();
        await refreshQuota();
      } on ApiException catch (e) {
        if (e.status == 401) {
          user = null;
          await _prefs?.remove(_kSessionToken);
          api.configure(clearToken: true);
        }
      } catch (_) {}
    }

    // 复核本地保存的访客密钥: 仅在已配置服务器且明确收到 403 时清空
    if (api.hasBaseUrl && guestKey != null && guestKey!.isNotEmpty) {
      try {
        final (exp, note) = await api.verifyGuestKey(guestKey!);
        guestExpiresAt = exp;
        guestKeyNote = note;
        await _prefs?.setString(_kGuestExpiresAt, exp.toIso8601String());
        await _prefs?.setString(_kGuestKeyNote, note);
      } on ApiException catch (e) {
        if (e.status == 403) {
          await clearGuestKey();
        }
      } catch (_) {}
    }

    initialized = true;
    notifyListeners();
  }

  void _handleUnauthorized() {
    if (user == null) return;
    user = null;
    quota = null;
    _prefs?.remove(_kSessionToken);
    api.configure(clearToken: true);
    notifyListeners();
  }

  /// 切换服务器地址时若域名变化，立即清理旧站会话与访客密钥防跨源泄漏。
  Future<void> setServerUrl(String url) async {
    final oldBase = api.baseUrl;
    api.configure(baseUrl: url);
    await _prefs?.setString(_kServerUrl, api.baseUrl);
    if (oldBase != api.baseUrl) {
      user = null;
      quota = null;
      quotaError = null;
      await _prefs?.remove(_kSessionToken);
      api.configure(clearToken: true);
      await clearGuestKey();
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
    guestRevision++;
    photosRevision++;
    filesRevision++;
    await refreshQuota();
    notifyListeners();
  }

  Future<void> logout() async {
    await api.logout();
    user = null;
    quota = null;
    quotaError = null;
    await _prefs?.remove(_kSessionToken);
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
      notifyListeners();
    } catch (e) {
      quotaError = e.toString();
      notifyListeners();
    }
  }

  Future<void> saveGuestKey(String code, DateTime expiresAt, {String note = ''}) async {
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

  // ---------- 上传队列管理（走独立 uploadTick 通知器） ----------

  UploadTask addUploadTask({
    required String displayName,
    required String spaceLabel,
    required int size,
  }) {
    final task = UploadTask(
      id: ++_uploadSeq,
      displayName: displayName,
      spaceLabel: spaceLabel,
      size: size,
    );
    uploads.insert(0, task);
    uploadTick.value++;
    return task;
  }

  void notifyUploadUpdate() {
    uploadTick.value++;
  }

  void cancelUpload(UploadTask task) {
    task.cancelled = true;
    task.cancelToken?.cancel('用户取消');
    if (task.phase != UploadTaskPhase.done) {
      task.phase = UploadTaskPhase.error;
      task.error = '已取消';
    }
    uploadTick.value++;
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
}
