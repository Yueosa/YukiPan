import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

/// SSE 实时同步连接状态。
enum SseStatus { disconnected, connecting, connected, reconnecting }

/// 单条解析出的 SSE 帧。
class SseFrame {
  final String event;
  final String data;
  final String? id;

  const SseFrame({required this.event, required this.data, this.id});
}

/// 纯 Dart 增量 SSE 帧解析器（兼容 `\n` / `\r\n` 与拆包 chunk）。
class SseFrameParser {
  String _lineBuf = '';
  String _event = 'message';
  String? _id;
  final List<String> _dataLines = [];

  List<SseFrame> addChunk(String chunk) {
    final frames = <SseFrame>[];
    _lineBuf += chunk;
    while (true) {
      final nl = _lineBuf.indexOf('\n');
      if (nl < 0) break;
      var line = _lineBuf.substring(0, nl);
      _lineBuf = _lineBuf.substring(nl + 1);
      if (line.endsWith('\r')) {
        line = line.substring(0, line.length - 1);
      }
      if (line.isEmpty) {
        if (_dataLines.isNotEmpty) {
          frames.add(SseFrame(
            event: _event,
            data: _dataLines.join('\n'),
            id: _id,
          ));
          _dataLines.clear();
        }
        _event = 'message';
        _id = null;
        continue;
      }
      if (line.startsWith(':')) {
        // 心跳注释行 (:ping)，跳过
        continue;
      }
      final colon = line.indexOf(':');
      final field = colon >= 0 ? line.substring(0, colon) : line;
      var value = colon >= 0 ? line.substring(colon + 1) : '';
      if (value.startsWith(' ')) value = value.substring(1);
      switch (field) {
        case 'event':
          _event = value.isEmpty ? 'message' : value;
        case 'data':
          _dataLines.add(value);
        case 'id':
          _id = value;
      }
    }
    return frames;
  }
}

/// YukiPan `/api/events` SSE 长连接客户端：
/// - 独立 Dio 实例 + ResponseType.stream，零新增依赖；
/// - 断网指数退避重连（2s → 4s → 8s → 15s → 30s）；
/// - 切后台 pause() 主动断连省电，回前台 resume() 秒级恢复。
class SseClient {
  final String Function() getBaseUrl;
  final Map<String, String> Function() getHeaders;
  final void Function(String space, String action) onSync;
  final VoidCallback onResync;

  final ValueNotifier<SseStatus> status =
      ValueNotifier<SseStatus>(SseStatus.disconnected);

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 12),
    receiveTimeout: Duration.zero,
    validateStatus: (_) => true,
  ));

  CancelToken? _cancelToken;
  StreamSubscription<List<int>>? _sub;
  Timer? _retryTimer;
  int _backoffStep = 0;
  int _gen = 0;
  bool _paused = false;
  bool _disposed = false;

  static const _backoffSecs = [2, 4, 8, 15, 30];

  SseClient({
    required this.getBaseUrl,
    required this.getHeaders,
    required this.onSync,
    required this.onResync,
  });

  void connect() {
    if (_disposed) return;
    _paused = false;
    _backoffStep = 0;
    _startStream();
  }

  void reconnect() {
    if (_disposed || _paused) return;
    _backoffStep = 0;
    _startStream();
  }

  void pause() {
    _paused = true;
    _stopStream(setStatus: SseStatus.disconnected);
  }

  void resume() {
    if (_disposed || !_paused) return;
    _paused = false;
    _backoffStep = 0;
    _startStream();
  }

  void disconnect() {
    _paused = false;
    _stopStream(setStatus: SseStatus.disconnected);
  }

  void dispose() {
    _disposed = true;
    _stopStream(setStatus: SseStatus.disconnected);
    _dio.close(force: true);
    status.dispose();
  }

  void _stopStream({SseStatus? setStatus}) {
    _gen++;
    _retryTimer?.cancel();
    _retryTimer = null;
    _sub?.cancel();
    _sub = null;
    if (_cancelToken != null && !_cancelToken!.isCancelled) {
      _cancelToken!.cancel('sse_stop');
    }
    _cancelToken = null;
    if (setStatus != null && !_disposed) {
      status.value = setStatus;
    }
  }

  Future<void> _startStream() async {
    _stopStream();
    final baseUrl = getBaseUrl();
    if (_disposed || _paused || baseUrl.isEmpty) {
      if (!_disposed) status.value = SseStatus.disconnected;
      return;
    }

    final myGen = _gen;
    final token = CancelToken();
    _cancelToken = token;
    status.value =
        _backoffStep == 0 ? SseStatus.connecting : SseStatus.reconnecting;

    try {
      final headers = <String, dynamic>{
        'Accept': 'text/event-stream',
        'Cache-Control': 'no-cache',
        ...getHeaders(),
      };
      final resp = await _dio.get<ResponseBody>(
        '$baseUrl/api/events',
        options: Options(
          responseType: ResponseType.stream,
          headers: headers,
          receiveTimeout: Duration.zero,
        ),
        cancelToken: token,
      );
      if (myGen != _gen || _disposed || _paused) return;

      final code = resp.statusCode ?? 0;
      if (code != 200 || resp.data == null) {
        _scheduleReconnect(myGen);
        return;
      }

      final parser = SseFrameParser();
      final utf8Dec = const Utf8Decoder(allowMalformed: true);
      _backoffStep = 0;
      status.value = SseStatus.connected;

      _sub = resp.data!.stream.listen(
        (bytes) {
          if (myGen != _gen || _disposed) return;
          final text = utf8Dec.convert(bytes);
          for (final frame in parser.addChunk(text)) {
            _handleFrame(frame);
          }
        },
        onError: (Object err) {
          if (myGen != _gen || _disposed || _paused) return;
          _scheduleReconnect(myGen);
        },
        onDone: () {
          if (myGen != _gen || _disposed || _paused) return;
          _scheduleReconnect(myGen);
        },
        cancelOnError: true,
      );
    } catch (_) {
      if (myGen != _gen || _disposed || _paused) return;
      _scheduleReconnect(myGen);
    }
  }

  void _handleFrame(SseFrame frame) {
    if (frame.event == 'ready') {
      status.value = SseStatus.connected;
      return;
    }
    if (frame.event == 'resync') {
      onResync();
      return;
    }
    if (frame.event == 'sync') {
      try {
        final map = jsonDecode(frame.data) as Map<String, dynamic>;
        final space = map['space'] as String?;
        final action = (map['action'] as String?) ?? '';
        if (space != null && space.isNotEmpty) {
          onSync(space, action);
        }
      } catch (_) {}
    }
  }

  void _scheduleReconnect(int myGen) {
    if (myGen != _gen || _disposed || _paused) return;
    _sub?.cancel();
    _sub = null;
    status.value = SseStatus.reconnecting;
    final idx = _backoffStep.clamp(0, _backoffSecs.length - 1);
    final delay = Duration(seconds: _backoffSecs[idx]);
    _backoffStep++;
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      if (myGen != _gen || _disposed || _paused) return;
      _startStream();
    });
  }
}
