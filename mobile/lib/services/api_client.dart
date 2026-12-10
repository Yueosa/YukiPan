import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

import '../models/models.dart';

class ApiException implements Exception {
  final int status;
  final String message;

  const ApiException(this.status, this.message);

  @override
  String toString() => message;
}

class HealthProbeResult {
  final bool ok;
  final int rttMs;
  final String? error;

  const HealthProbeResult({
    required this.ok,
    required this.rttMs,
    this.error,
  });
}

/// YukiPan 全量 HTTP API 客户端：
/// 登录时从 Set-Cookie 提取 yukipan_session，后续请求同时携带 Cookie 与 Bearer 头，
/// 既兼容旧版线上服务端，又兼容新版后端与局域网 HTTP 调试环境。
class YukiApiClient {
  String _baseUrl;
  String? _sessionToken;
  bool _directDownload;
  void Function()? onUnauthorized;

  late Dio _dio;

  YukiApiClient({
    required String baseUrl,
    String? sessionToken,
    bool directDownload = false,
  })  : _baseUrl = _normalizeBase(baseUrl),
        _sessionToken = sessionToken,
        _directDownload = directDownload {
    _rebuildDio();
  }

  static String _normalizeBase(String url) {
    final trimmed = url.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return '';
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      return 'https://$trimmed';
    }
    return trimmed;
  }

  String get baseUrl => _baseUrl;
  bool get hasBaseUrl => _baseUrl.isNotEmpty;
  String? get sessionToken => _sessionToken;
  bool get directDownload => _directDownload;

  void configure({
    String? baseUrl,
    String? sessionToken,
    bool clearToken = false,
    bool? directDownload,
  }) {
    if (baseUrl != null) _baseUrl = _normalizeBase(baseUrl);
    if (clearToken) {
      _sessionToken = null;
    } else if (sessionToken != null) {
      _sessionToken = sessionToken;
    }
    if (directDownload != null) _directDownload = directDownload;
    _rebuildDio();
  }

  void _rebuildDio() {
    _dio = Dio(BaseOptions(
      baseUrl: _baseUrl,
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(minutes: 5),
      sendTimeout: const Duration(minutes: 10),
      validateStatus: (_) => true,
    ));
    _dio.interceptors.add(InterceptorsWrapper(
      onRequest: (options, handler) {
        final token = _sessionToken;
        if (token != null && token.isNotEmpty) {
          options.headers['Cookie'] = 'yukipan_session=$token';
          options.headers['Authorization'] = 'Bearer $token';
        }
        handler.next(options);
      },
      onError: (err, handler) async {
        final req = err.requestOptions;
        final attempt = (req.extra['_retry'] as int?) ?? 0;
        final retryable = req.method.toUpperCase() == 'GET' &&
            req.extra['noRetry'] != true &&
            attempt < 2 &&
            (err.type == DioExceptionType.connectionTimeout ||
                err.type == DioExceptionType.connectionError ||
                err.type == DioExceptionType.unknown);
        if (!retryable) {
          handler.next(err);
          return;
        }
        await Future<void>.delayed(
          Duration(milliseconds: attempt == 0 ? 250 : 600),
        );
        req.extra['_retry'] = attempt + 1;
        try {
          final res = await _dio.fetch<dynamic>(req);
          handler.resolve(res);
        } on DioException catch (e) {
          handler.next(e);
        }
      },
    ));
  }

  Map<String, String> get authHeaders {
    final token = _sessionToken;
    if (token == null || token.isEmpty) return const {};
    return {
      'Cookie': 'yukipan_session=$token',
      'Authorization': 'Bearer $token',
    };
  }

  String absoluteUrl(String path) {
    if (path.startsWith('http://') || path.startsWith('https://')) return path;
    final clean = path.startsWith('/') ? path : '/$path';
    return '$_baseUrl$clean';
  }

  String fsFileUrl(String kind, String logicalPath) {
    final params = <String, String>{'path': logicalPath};
    if (_directDownload) params['direct'] = '1';
    final uri = Uri.parse('$_baseUrl/api/fs/$kind').replace(queryParameters: params);
    return uri.toString();
  }

  /// 私有图片轻量 400px WebP 缩略图地址（避免列表/卡片拉取数 MB 原图）。
  String fsThumbUrl(String logicalPath) {
    final uri = Uri.parse('$_baseUrl/api/fs/thumb')
        .replace(queryParameters: {'path': logicalPath});
    return uri.toString();
  }

  T _unwrap<T>(
    Response<dynamic> resp,
    T Function(dynamic data) parse, {
    bool skipAuthCallback = false,
  }) {
    final status = resp.statusCode ?? 0;
    dynamic body = resp.data;
    if (body is String) {
      try {
        body = jsonDecode(body);
      } catch (_) {}
    }
    if (status >= 200 &&
        status < 300 &&
        body is Map<String, dynamic> &&
        body['success'] == true) {
      return parse(body['data']);
    }
    final msg = (body is Map<String, dynamic> && body['message'] is String)
        ? body['message'] as String
        : '请求失败 ($status)';
    if (status == 401 && !skipAuthCallback) {
      onUnauthorized?.call();
    }
    throw ApiException(status, msg);
  }

  Future<Response<dynamic>> _send(Future<Response<dynamic>> Function() fn) async {
    if (_baseUrl.isEmpty) {
      throw const ApiException(0, '请先配置服务器地址');
    }
    try {
      return await fn();
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        throw const ApiException(0, '已取消');
      }
      throw const ApiException(0, '网络错误，请检查服务器地址与连接');
    }
  }

  // ---------- 探活、测速与登录 ----------

  Future<bool> health() async {
    final res = await probeHealth();
    return res.ok;
  }

  /// 探测 `/api/health` 并返回精确 RTT 耗时（毫秒），禁用自动重试以真实反映链路质量。
  Future<HealthProbeResult> probeHealth() async {
    if (_baseUrl.isEmpty) {
      return const HealthProbeResult(ok: false, rttMs: 0, error: '尚未配置服务器地址');
    }
    final sw = Stopwatch()..start();
    try {
      final resp = await _dio.get<dynamic>(
        '/api/health',
        options: Options(
          sendTimeout: const Duration(seconds: 8),
          receiveTimeout: const Duration(seconds: 8),
          extra: const {'noRetry': true},
        ),
      );
      sw.stop();
      final body = resp.data;
      final ok = resp.statusCode == 200 &&
          body is Map<String, dynamic> &&
          body['ok'] == true;
      return HealthProbeResult(
        ok: ok,
        rttMs: sw.elapsedMilliseconds,
        error: ok ? null : '服务端返回状态 ${resp.statusCode}',
      );
    } on DioException catch (e) {
      sw.stop();
      return HealthProbeResult(
        ok: false,
        rttMs: sw.elapsedMilliseconds,
        error: e.type == DioExceptionType.connectionTimeout ||
                e.type == DioExceptionType.receiveTimeout
            ? '连接超时'
            : '网络不可达，请检查地址与网络',
      );
    } catch (e) {
      sw.stop();
      return HealthProbeResult(
        ok: false,
        rttMs: sw.elapsedMilliseconds,
        error: e.toString(),
      );
    }
  }

  Future<(UserInfo, String)> login(String username, String password) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/auth/login',
          data: {'username': username, 'password': password},
        ));
    final user = _unwrap(
      resp,
      (d) => UserInfo.fromJson(d as Map<String, dynamic>),
      skipAuthCallback: true,
    );
    String? token;
    final cookies = resp.headers['set-cookie'] ?? const [];
    for (final line in cookies) {
      final m = RegExp(r'yukipan_session=([^;\s]+)').firstMatch(line);
      if (m != null) {
        token = m.group(1);
        break;
      }
    }
    if (token == null || token.isEmpty) {
      throw const ApiException(500, '登录成功但未收到会话 Cookie');
    }
    _sessionToken = token;
    return (user, token);
  }

  Future<void> logout() async {
    try {
      await _send(() => _dio.post<dynamic>('/api/auth/logout'));
    } catch (_) {}
    _sessionToken = null;
  }

  Future<UserInfo> me() async {
    final resp = await _send(() => _dio.get<dynamic>('/api/auth/me'));
    return _unwrap(
      resp,
      (d) => UserInfo.fromJson(d as Map<String, dynamic>),
      skipAuthCallback: true,
    );
  }

  Future<QuotaView> getQuota() async {
    final resp = await _send(() => _dio.get<dynamic>('/api/quota'));
    return _unwrap(resp, (d) => QuotaView.fromJson(d as Map<String, dynamic>));
  }

  // ---------- 内容去重批量探测 ----------

  Future<Map<String, ExistingBlobInfo>> checkBlobs(List<String> hashes) async {
    final unique = hashes.where((h) => h.length == 64).toSet().toList();
    if (unique.isEmpty) return const {};
    final result = <String, ExistingBlobInfo>{};
    const chunkSize = 500;
    for (var i = 0; i < unique.length; i += chunkSize) {
      final slice = unique.sublist(
        i,
        i + chunkSize > unique.length ? unique.length : i + chunkSize,
      );
      try {
        final resp = await _send(() => _dio.post<dynamic>(
              '/api/blobs/check',
              data: {'hashes': slice},
            ));
        if (resp.statusCode == 404) return result;
        final matches = _unwrap<Map<String, ExistingBlobInfo>>(resp, (d) {
          final raw = (d as Map<String, dynamic>)['matches'] as Map<String, dynamic>? ?? {};
          return raw.map(
            (k, v) => MapEntry(k, ExistingBlobInfo.fromJson(v as Map<String, dynamic>)),
          );
        });
        result.addAll(matches);
      } on ApiException catch (e) {
        if (e.status == 401) rethrow;
        return result;
      } catch (_) {
        return result;
      }
    }
    return result;
  }

  // ---------- 私有存储 (/api/fs/*) ----------

  Future<List<FsEntry>> listFs(String path) async {
    final resp = await _send(() => _dio.get<dynamic>(
          '/api/fs/list',
          queryParameters: {'path': path},
        ));
    return _unwrap(
      resp,
      (d) => (d as List)
          .map((e) => FsEntry.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }

  Future<void> mkdir(String path, {bool existOk = false}) async {
    final body = <String, dynamic>{'path': path};
    if (existOk) body['exist_ok'] = true;
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/fs/mkdir',
          data: body,
        ));
    _unwrap(resp, (_) {});
  }

  Future<void> moveFs(String from, String to) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/fs/move',
          data: {'from': from, 'to': to},
        ));
    _unwrap(resp, (_) {});
  }

  Future<void> deleteFs(String path, {bool recursive = false}) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/fs/delete',
          data: {'path': path, 'recursive': recursive},
        ));
    _unwrap(resp, (_) {});
  }

  Future<UploadResp> instantFs({
    required String dirPath,
    required String name,
    required String sha256,
    required int size,
  }) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/fs/instant',
          data: {
            'path': dirPath,
            'name': name,
            'sha256': sha256,
            'size': size,
          },
        ));
    return _unwrap(resp, (d) => UploadResp.fromJson(d as Map<String, dynamic>));
  }

  Future<UploadResp> uploadFs({
    required String dirPath,
    required String localPath,
    required String filename,
    String? sha256,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final query = <String, dynamic>{'path': dirPath};
    if (sha256 != null && sha256.isNotEmpty) query['sha256'] = sha256;
    final form = FormData.fromMap({
      'file': await MultipartFile.fromFile(localPath, filename: filename),
    });
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/fs/upload',
          queryParameters: query,
          data: form,
          options: Options(sendTimeout: Duration.zero, receiveTimeout: Duration.zero),
          cancelToken: cancelToken,
          onSendProgress: onProgress,
        ));
    return _unwrap(resp, (d) => UploadResp.fromJson(d as Map<String, dynamic>));
  }

  Future<String> previewText(String logicalPath) async {
    final url = fsFileUrl('preview', logicalPath);
    final resp = await _send(() => _dio.get<String>(
          url,
          options: Options(responseType: ResponseType.plain),
        ));
    if (resp.statusCode == 200) return resp.data ?? '';
    throw ApiException(resp.statusCode ?? 0, '预览失败 (${resp.statusCode})');
  }

  Future<void> downloadUrlToFile(
    String url,
    String savePath, {
    void Function(int received, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    try {
      final resp = await _dio.download(
        url,
        savePath,
        options: Options(receiveTimeout: Duration.zero),
        cancelToken: cancelToken,
        onReceiveProgress: onProgress,
      );
      final status = resp.statusCode ?? 0;
      if (status < 200 || status >= 300) {
        final f = File(savePath);
        if (await f.exists()) await f.delete();
        if (status == 401) onUnauthorized?.call();
        throw ApiException(status, '下载失败 ($status)');
      }
    } on DioException catch (e) {
      final f = File(savePath);
      if (await f.exists()) await f.delete();
      if (e.type == DioExceptionType.cancel) {
        throw const ApiException(0, '已取消');
      }
      throw const ApiException(0, '下载中断，请检查网络');
    }
  }

  // ---------- 公开图床 (/api/albums, /api/images/*, /api/tags) ----------

  Future<List<AlbumView>> listAlbums() async {
    final resp = await _send(() => _dio.get<dynamic>('/api/albums'));
    return _unwrap(
      resp,
      (d) => (d as List)
          .map((e) => AlbumView.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }

  Future<AlbumView> createAlbum(String name) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/albums',
          data: {'name': name},
        ));
    return _unwrap(resp, (d) => AlbumView.fromJson(d as Map<String, dynamic>));
  }

  Future<void> deleteAlbum(String id) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/albums/delete',
          data: {'id': id},
        ));
    _unwrap(resp, (_) {});
  }

  Future<Set<String>> listAlbumFilenames(String albumId) async {
    try {
      final resp = await _send(() => _dio.get<dynamic>(
            '/api/albums/filenames',
            queryParameters: {'album_id': albumId},
          ));
      if (resp.statusCode == 404) {
        // 兼容旧版后端
        final page = await listImages(albumId: albumId, page: 1, perPage: 100);
        return page.items.map((e) => e.origName).toSet();
      }
      final list = _unwrap<List<String>>(
        resp,
        (d) => (d as List).cast<String>(),
      );
      return list.toSet();
    } on ApiException catch (e) {
      if (e.status == 401) rethrow;
      return <String>{};
    } catch (_) {
      return <String>{};
    }
  }

  Future<List<TagView>> listTags() async {
    final resp = await _send(() => _dio.get<dynamic>('/api/tags'));
    return _unwrap(
      resp,
      (d) => (d as List)
          .map((e) => TagView.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }

  Future<List<MonthBucket>> listImageMonths({String? albumId}) async {
    final query = <String, dynamic>{};
    if (albumId != null && albumId.isNotEmpty) query['album_id'] = albumId;
    final resp = await _send(() => _dio.get<dynamic>(
          '/api/images/months',
          queryParameters: query.isEmpty ? null : query,
        ));
    return _unwrap(
      resp,
      (d) => (d as List)
          .map((e) => MonthBucket.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }

  Future<PageData<ImageView>> listImages({
    String? albumId,
    String? tag,
    List<String>? tags,
    String? q,
    bool? favorite,
    String? orientation,
    String? month,
    String? sort,
    int page = 1,
    int perPage = 40,
  }) async {
    final query = <String, dynamic>{
      'page': page,
      'per_page': perPage,
    };
    if (albumId != null && albumId.isNotEmpty) query['album_id'] = albumId;
    if (tag != null && tag.isNotEmpty) query['tag'] = tag;
    if (tags != null && tags.isNotEmpty) query['tags'] = tags.join(',');
    if (q != null && q.trim().isNotEmpty) query['q'] = q.trim();
    if (favorite == true) query['favorite'] = 'true';
    if (orientation != null && orientation.isNotEmpty) {
      query['orientation'] = orientation;
    }
    if (month != null && month.isNotEmpty) query['month'] = month;
    if (sort != null && sort.isNotEmpty) query['sort'] = sort;
    final resp = await _send(() => _dio.get<dynamic>(
          '/api/images/list',
          queryParameters: query,
        ));
    return _unwrap(resp, (d) {
      final map = d as Map<String, dynamic>;
      return PageData<ImageView>(
        items: (map['items'] as List)
            .map((e) => ImageView.fromJson(e as Map<String, dynamic>))
            .toList(),
        total: (map['total'] as num).toInt(),
        page: (map['page'] as num).toInt(),
        perPage: (map['per_page'] as num).toInt(),
      );
    });
  }

  Future<ImageView> updateImageMeta({
    required String id,
    String? title,
    String? description,
    DateTime? takenAt,
    bool clearTakenAt = false,
    bool? isFavorite,
    String? albumId,
  }) async {
    final body = <String, dynamic>{'id': id};
    if (title != null) body['title'] = title;
    if (description != null) body['description'] = description;
    if (clearTakenAt) {
      body['clear_taken_at'] = true;
    } else if (takenAt != null) {
      body['taken_at'] = takenAt.toUtc().toIso8601String();
    }
    if (isFavorite != null) body['is_favorite'] = isFavorite;
    if (albumId != null && albumId.isNotEmpty) body['album_id'] = albumId;
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/images/meta',
          data: body,
        ));
    return _unwrap(resp, (d) => ImageView.fromJson(d as Map<String, dynamic>));
  }

  Future<int> batchUpdateImages({
    required List<String> ids,
    String? albumId,
    bool? isFavorite,
    List<String>? addTags,
    String? titlePrefix,
  }) async {
    final body = <String, dynamic>{'ids': ids};
    if (albumId != null && albumId.isNotEmpty) body['album_id'] = albumId;
    if (isFavorite != null) body['is_favorite'] = isFavorite;
    if (addTags != null && addTags.isNotEmpty) body['add_tags'] = addTags;
    if (titlePrefix != null && titlePrefix.isNotEmpty) {
      body['title_prefix'] = titlePrefix;
    }
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/images/batch-meta',
          data: body,
        ));
    return _unwrap(resp, (d) => ((d as Map<String, dynamic>)['updated'] as num).toInt());
  }

  Future<ImageUploadResp> instantImage({
    required String name,
    required String sha256,
    required int size,
    String? albumId,
    List<String>? tags,
  }) async {
    final body = <String, dynamic>{
      'name': name,
      'sha256': sha256,
      'size': size,
    };
    if (albumId != null && albumId.isNotEmpty) body['album_id'] = albumId;
    if (tags != null && tags.isNotEmpty) body['tags'] = tags;
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/images/instant',
          data: body,
        ));
    return _unwrap(resp, (d) => ImageUploadResp.fromJson(d as Map<String, dynamic>));
  }

  Future<ImageUploadResp> uploadImage({
    required String localPath,
    required String filename,
    String? albumId,
    List<String>? tags,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    // 顺序重要：file 字段在前，album_id / tags 文本字段在后（后端流式先读 file 再读可选字段）
    final form = FormData();
    form.files.add(MapEntry(
      'file',
      await MultipartFile.fromFile(localPath, filename: filename),
    ));
    if (albumId != null && albumId.isNotEmpty) {
      form.fields.add(MapEntry('album_id', albumId));
    }
    if (tags != null && tags.isNotEmpty) {
      form.fields.add(MapEntry('tags', jsonEncode(tags)));
    }
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/images/upload',
          data: form,
          cancelToken: cancelToken,
          onSendProgress: onProgress,
        ));
    return _unwrap(resp, (d) => ImageUploadResp.fromJson(d as Map<String, dynamic>));
  }

  Future<void> deleteImage(String id) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/images/delete',
          data: {'id': id},
        ));
    _unwrap(resp, (_) {});
  }

  Future<List<String>> setImageTags(String id, List<String> tags) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/images/tags',
          data: {'id': id, 'tags': tags},
        ));
    return _unwrap(resp, (d) => (d as List).cast<String>());
  }

  Future<ImageUploadResp> shareImage(String path, {String? albumId}) async {
    final body = <String, dynamic>{'path': path};
    if (albumId != null && albumId.isNotEmpty) body['album_id'] = albumId;
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/images/share',
          data: body,
        ));
    return _unwrap(resp, (d) => ImageUploadResp.fromJson(d as Map<String, dynamic>));
  }

  Future<ShareBatchResp> shareDir({
    required String path,
    String? albumId,
    String? albumName,
    bool recursive = true,
    bool skipDuplicateName = true,
  }) async {
    final body = <String, dynamic>{
      'path': path,
      'recursive': recursive,
      'skip_duplicate_name': skipDuplicateName,
    };
    if (albumId != null && albumId.isNotEmpty) body['album_id'] = albumId;
    if (albumName != null && albumName.isNotEmpty) body['album_name'] = albumName;
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/images/share-dir',
          data: body,
        ));
    return _unwrap(resp, (d) => ShareBatchResp.fromJson(d as Map<String, dynamic>));
  }

  Future<ShareBatchResp> shareBatch({
    required List<String> paths,
    String? albumId,
    String? albumName,
    bool recursive = true,
    bool skipDuplicateName = true,
  }) async {
    final body = <String, dynamic>{
      'paths': paths,
      'recursive': recursive,
      'skip_duplicate_name': skipDuplicateName,
    };
    if (albumId != null && albumId.isNotEmpty) body['album_id'] = albumId;
    if (albumName != null && albumName.isNotEmpty) body['album_name'] = albumName;
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/images/share-batch',
          data: body,
        ));
    return _unwrap(resp, (d) => ShareBatchResp.fromJson(d as Map<String, dynamic>));
  }

  // ---------- 访客空间 (/api/guest/*) ----------

  Future<(DateTime expiresAt, String note)> verifyGuestKey(String code) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/guest/verify',
          data: {'code': code},
        ));
    return _unwrap(
      resp,
      (d) {
        final map = d as Map<String, dynamic>;
        return (
          DateTime.parse(map['expires_at'] as String),
          (map['note'] as String?) ?? '',
        );
      },
      skipAuthCallback: true,
    );
  }

  Future<GuestKeyFilesResp> listGuestKeyFiles(String keyCode) async {
    final resp = await _send(() => _dio.get<dynamic>(
          '/api/guest/key-files',
          options: Options(headers: {'X-Guest-Key': keyCode}),
        ));
    return _unwrap(
      resp,
      (d) => GuestKeyFilesResp.fromJson(d as Map<String, dynamic>),
      skipAuthCallback: true,
    );
  }

  Future<GuestUploadResp> uploadGuest({
    required String keyCode,
    required String localPath,
    required String filename,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final form = FormData.fromMap({
      'file': await MultipartFile.fromFile(localPath, filename: filename),
    });
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/guest/upload',
          data: form,
          options: Options(
            headers: {'X-Guest-Key': keyCode},
            sendTimeout: Duration.zero,
            receiveTimeout: Duration.zero,
          ),
          cancelToken: cancelToken,
          onSendProgress: onProgress,
        ));
    return _unwrap(
      resp,
      (d) => GuestUploadResp.fromJson(d as Map<String, dynamic>),
      skipAuthCallback: true,
    );
  }

  Future<GuestUploadResp> adminUploadGuest({
    required String localPath,
    required String filename,
    String? keyId,
    String? newKeyTtl,
    String? newKeyNote,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final form = FormData();
    form.files.add(MapEntry(
      'file',
      await MultipartFile.fromFile(localPath, filename: filename),
    ));
    if (keyId != null && keyId.isNotEmpty) {
      form.fields.add(MapEntry('key_id', keyId));
    }
    if (newKeyTtl != null && newKeyTtl.isNotEmpty) {
      form.fields.add(MapEntry('new_key_ttl', newKeyTtl));
    }
    if (newKeyNote != null && newKeyNote.trim().isNotEmpty) {
      form.fields.add(MapEntry('new_key_note', newKeyNote.trim()));
    }
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/guest/admin-upload',
          data: form,
          options: Options(sendTimeout: Duration.zero, receiveTimeout: Duration.zero),
          cancelToken: cancelToken,
          onSendProgress: onProgress,
        ));
    return _unwrap(resp, (d) => GuestUploadResp.fromJson(d as Map<String, dynamic>));
  }

  Future<GuestUploadResp> shareGuest(
    String path, {
    String? keyId,
    String? newKeyTtl,
    String? newKeyNote,
  }) async {
    final body = <String, dynamic>{'path': path};
    if (keyId != null && keyId.isNotEmpty) body['key_id'] = keyId;
    if (newKeyTtl != null && newKeyTtl.isNotEmpty) body['new_key_ttl'] = newKeyTtl;
    if (newKeyNote != null && newKeyNote.trim().isNotEmpty) {
      body['new_key_note'] = newKeyNote.trim();
    }
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/guest/share',
          data: body,
        ));
    return _unwrap(resp, (d) => GuestUploadResp.fromJson(d as Map<String, dynamic>));
  }

  Future<GuestView> bindGuestKey({
    required String fileId,
    String? keyId,
  }) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/guest/bind-key',
          data: {'id': fileId, 'key_id': keyId},
        ));
    return _unwrap(resp, (d) => GuestView.fromJson(d as Map<String, dynamic>));
  }

  Future<GuestKeyView> renameGuestKey({
    required String id,
    required String note,
  }) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/guest/keys/rename',
          data: {'id': id, 'note': note},
        ));
    return _unwrap(resp, (d) => GuestKeyView.fromJson(d as Map<String, dynamic>));
  }

  Future<PageData<GuestView>> listGuestFiles({
    int page = 1,
    int perPage = 20,
  }) async {
    final resp = await _send(() => _dio.get<dynamic>(
          '/api/guest/list',
          queryParameters: {'page': page, 'per_page': perPage},
        ));
    return _unwrap(resp, (d) {
      final map = d as Map<String, dynamic>;
      return PageData<GuestView>(
        items: (map['items'] as List)
            .map((e) => GuestView.fromJson(e as Map<String, dynamic>))
            .toList(),
        total: (map['total'] as num).toInt(),
        page: (map['page'] as num).toInt(),
        perPage: (map['per_page'] as num).toInt(),
      );
    });
  }

  Future<void> deleteGuestFile(String id) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/guest/delete',
          data: {'id': id},
        ));
    _unwrap(resp, (_) {});
  }

  Future<int> clearGuestFiles() async {
    final resp = await _send(() => _dio.post<dynamic>('/api/guest/clear'));
    return _unwrap(resp, (d) => ((d as Map<String, dynamic>)['cleared'] as num).toInt());
  }

  Future<List<GuestKeyView>> listGuestKeys() async {
    final resp = await _send(() => _dio.get<dynamic>('/api/guest/keys'));
    return _unwrap(resp, (d) {
      final items = (d as Map<String, dynamic>)['items'] as List;
      return items
          .map((e) => GuestKeyView.fromJson(e as Map<String, dynamic>))
          .toList();
    });
  }

  Future<GuestKeyView> createGuestKey({
    required String ttl,
    String? note,
  }) async {
    final body = <String, dynamic>{'ttl': ttl};
    if (note != null && note.trim().isNotEmpty) body['note'] = note.trim();
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/guest/keys',
          data: body,
        ));
    return _unwrap(resp, (d) => GuestKeyView.fromJson(d as Map<String, dynamic>));
  }

  Future<int> revokeGuestKey(String id) async {
    final resp = await _send(() => _dio.post<dynamic>(
          '/api/guest/keys/revoke',
          data: {'id': id},
        ));
    return _unwrap(resp, (d) => ((d as Map<String, dynamic>)['cleared'] as num).toInt());
  }
}
