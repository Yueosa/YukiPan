import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';

/// 轻量双层 SWR（Stale-While-Revalidate）缓存：
/// - 内存 Map 提供 0ms 同步读取，切换页面/目录瞬时出内容；
/// - SharedPreferences 持久化最近一次数据，冷启动无需等网络转圈；
/// - 所有 key 按服务器 baseUrl 隔离，切服或退出登录时即时清空私有数据。
class CacheStore {
  static const int _maxFsDirs = 20;
  static const String _kFsDirIndex = 'yukipan_cache_fs_index';

  SharedPreferences? _prefs;
  final Map<String, Object?> _mem = {};

  void attachPrefs(SharedPreferences prefs) {
    _prefs = prefs;
  }

  String _ns(String baseUrl) => baseUrl.trim().toLowerCase();

  String _key(String baseUrl, String slot) => 'yukipan_c:${_ns(baseUrl)}:$slot';

  // ---------- User & Quota ----------

  UserInfo? getUser(String baseUrl) {
    if (baseUrl.isEmpty) return null;
    final k = _key(baseUrl, 'user');
    final memHit = _mem[k];
    if (memHit is UserInfo) return memHit;
    final raw = _prefs?.getString(k);
    if (raw == null || raw.isEmpty) return null;
    try {
      final parsed = UserInfo.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      _mem[k] = parsed;
      return parsed;
    } catch (_) {
      return null;
    }
  }

  Future<void> setUser(String baseUrl, UserInfo? user) async {
    if (baseUrl.isEmpty) return;
    final k = _key(baseUrl, 'user');
    if (user == null) {
      _mem.remove(k);
      await _prefs?.remove(k);
    } else {
      _mem[k] = user;
      await _prefs?.setString(k, jsonEncode(user.toJson()));
    }
  }

  QuotaView? getQuota(String baseUrl) {
    if (baseUrl.isEmpty) return null;
    final k = _key(baseUrl, 'quota');
    final memHit = _mem[k];
    if (memHit is QuotaView) return memHit;
    final raw = _prefs?.getString(k);
    if (raw == null || raw.isEmpty) return null;
    try {
      final parsed = QuotaView.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      _mem[k] = parsed;
      return parsed;
    } catch (_) {
      return null;
    }
  }

  Future<void> setQuota(String baseUrl, QuotaView? quota) async {
    if (baseUrl.isEmpty) return;
    final k = _key(baseUrl, 'quota');
    if (quota == null) {
      _mem.remove(k);
      await _prefs?.remove(k);
    } else {
      _mem[k] = quota;
      await _prefs?.setString(k, jsonEncode(quota.toJson()));
    }
  }

  // ---------- Albums & Tags & Months ----------

  List<AlbumView>? getAlbums(String baseUrl) {
    if (baseUrl.isEmpty) return null;
    final k = _key(baseUrl, 'albums');
    final memHit = _mem[k];
    if (memHit is List<AlbumView>) return List<AlbumView>.from(memHit);
    final raw = _prefs?.getString(k);
    if (raw == null || raw.isEmpty) return null;
    try {
      final list = (jsonDecode(raw) as List)
          .map((e) => AlbumView.fromJson(e as Map<String, dynamic>))
          .toList();
      _mem[k] = list;
      return List<AlbumView>.from(list);
    } catch (_) {
      return null;
    }
  }

  Future<void> setAlbums(String baseUrl, List<AlbumView> albums) async {
    if (baseUrl.isEmpty) return;
    final k = _key(baseUrl, 'albums');
    _mem[k] = List<AlbumView>.from(albums);
    await _prefs?.setString(k, jsonEncode(albums.map((a) => a.toJson()).toList()));
  }

  List<TagView>? getTags(String baseUrl) {
    if (baseUrl.isEmpty) return null;
    final k = _key(baseUrl, 'tags');
    final memHit = _mem[k];
    if (memHit is List<TagView>) return List<TagView>.from(memHit);
    final raw = _prefs?.getString(k);
    if (raw == null || raw.isEmpty) return null;
    try {
      final list = (jsonDecode(raw) as List)
          .map((e) => TagView.fromJson(e as Map<String, dynamic>))
          .toList();
      _mem[k] = list;
      return List<TagView>.from(list);
    } catch (_) {
      return null;
    }
  }

  Future<void> setTags(String baseUrl, List<TagView> tags) async {
    if (baseUrl.isEmpty) return;
    final k = _key(baseUrl, 'tags');
    _mem[k] = List<TagView>.from(tags);
    await _prefs?.setString(k, jsonEncode(tags.map((t) => t.toJson()).toList()));
  }

  // ---------- Private FS Directories (bounded LRU 20) ----------

  List<FsEntry>? getFsEntries(String baseUrl, String path) {
    if (baseUrl.isEmpty) return null;
    final k = _key(baseUrl, 'fs:$path');
    final memHit = _mem[k];
    if (memHit is List<FsEntry>) return List<FsEntry>.from(memHit);
    final raw = _prefs?.getString(k);
    if (raw == null || raw.isEmpty) return null;
    try {
      final list = (jsonDecode(raw) as List)
          .map((e) => FsEntry.fromJson(e as Map<String, dynamic>))
          .toList();
      _mem[k] = list;
      return List<FsEntry>.from(list);
    } catch (_) {
      return null;
    }
  }

  Future<void> setFsEntries(String baseUrl, String path, List<FsEntry> entries) async {
    if (baseUrl.isEmpty) return;
    final k = _key(baseUrl, 'fs:$path');
    _mem[k] = List<FsEntry>.from(entries);
    final prefs = _prefs;
    if (prefs == null) return;
    await prefs.setString(k, jsonEncode(entries.map((e) => e.toJson()).toList()));

    final index = List<String>.from(prefs.getStringList(_kFsDirIndex) ?? const []);
    index.remove(k);
    index.add(k);
    while (index.length > _maxFsDirs) {
      final oldest = index.removeAt(0);
      _mem.remove(oldest);
      await prefs.remove(oldest);
    }
    await prefs.setStringList(_kFsDirIndex, index);
  }

  // ---------- Cleanup ----------

  Future<void> clearPrivateData(String baseUrl) async {
    final prefix = _key(baseUrl, 'fs:');
    _mem.removeWhere((k, v) =>
        k == _key(baseUrl, 'user') ||
        k == _key(baseUrl, 'quota') ||
        k.startsWith(prefix));
    final prefs = _prefs;
    if (prefs == null) return;
    await prefs.remove(_key(baseUrl, 'user'));
    await prefs.remove(_key(baseUrl, 'quota'));
    final index = List<String>.from(prefs.getStringList(_kFsDirIndex) ?? const []);
    final keep = <String>[];
    for (final k in index) {
      if (k.startsWith(prefix)) {
        await prefs.remove(k);
      } else {
        keep.add(k);
      }
    }
    await prefs.setStringList(_kFsDirIndex, keep);
  }

  Future<void> clearServer(String baseUrl) async {
    if (baseUrl.isEmpty) return;
    final prefix = 'yukipan_c:${_ns(baseUrl)}:';
    _mem.removeWhere((k, v) => k.startsWith(prefix));
    final prefs = _prefs;
    if (prefs == null) return;
    final keys = prefs.getKeys().where((k) => k.startsWith(prefix)).toList();
    for (final k in keys) {
      await prefs.remove(k);
    }
    final index = List<String>.from(prefs.getStringList(_kFsDirIndex) ?? const []);
    index.removeWhere((k) => k.startsWith(prefix));
    await prefs.setStringList(_kFsDirIndex, index);
  }
}
