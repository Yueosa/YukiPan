import 'dart:convert';

import '../models/models.dart';

String fmtBytes(int? bytes) {
  if (bytes == null) return '-';
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  double v = bytes.toDouble();
  int u = -1;
  do {
    v /= 1024;
    u++;
  } while (v >= 1024 && u < units.length - 1);
  return '${v >= 100 ? v.round().toString() : v.toStringAsFixed(1)} ${units[u]}';
}

String fmtTime(DateTime? dt) {
  if (dt == null) return '-';
  final local = dt.toLocal();
  String p(int x) => x.toString().padLeft(2, '0');
  return '${local.year}-${p(local.month)}-${p(local.day)} ${p(local.hour)}:${p(local.minute)}';
}

String fmtCountdown(Duration diff) {
  if (diff.isNegative || diff.inSeconds <= 0) return '00:00:00';
  final totalSec = diff.inSeconds;
  String p(int x) => x.toString().padLeft(2, '0');
  final h = totalSec ~/ 3600;
  final m = (totalSec % 3600) ~/ 60;
  final s = totalSec % 60;
  return '${p(h)}:${p(m)}:${p(s)}';
}

String extOf(String name) {
  final i = name.lastIndexOf('.');
  return i > 0 ? name.substring(i + 1).toLowerCase() : '';
}

const _imageExts = {'jpg', 'jpeg', 'png', 'gif', 'webp', 'avif'};
const _videoExts = {'mp4', 'webm', 'mov', 'mkv'};
const _textExts = {
  'txt', 'md', 'json', 'log', 'csv', 'xml', 'yaml', 'yml', 'toml', 'ini', 'conf', 'env',
  'gitignore', 'js', 'mjs', 'cjs', 'ts', 'tsx', 'jsx', 'vue', 'css', 'scss', 'less', 'html', 'svg',
  'sh', 'bash', 'zsh', 'rs', 'py', 'dart', 'go', 'java', 'kt', 'kts', 'c', 'h', 'cpp', 'hpp',
  'sql', 'gradle', 'properties', 'dockerfile', 'makefile', 'cmake', 'rb', 'php', 'swift',
};

bool isImageName(String name) => _imageExts.contains(extOf(name));
bool isVideoName(String name) => _videoExts.contains(extOf(name));
bool isPdfName(String name) => extOf(name) == 'pdf';
bool isTextName(String name) => _textExts.contains(extOf(name));

String sanitizeDownloadFilename(String raw) {
  final base = raw
      .split(RegExp(r'[/\\]'))
      .last
      .replaceAll(RegExp(r'[\x00-\x1f:*?"<>|]'), '_')
      .trim();
  if (base.isEmpty || base == '.' || base == '..') {
    return 'yukipan_file';
  }
  return base;
}

String guessMimeType(String filename) {
  switch (extOf(filename)) {
    case 'jpg':
    case 'jpeg':
      return 'image/jpeg';
    case 'png':
      return 'image/png';
    case 'gif':
      return 'image/gif';
    case 'webp':
      return 'image/webp';
    case 'avif':
      return 'image/avif';
    case 'mp4':
      return 'video/mp4';
    case 'webm':
      return 'video/webm';
    case 'mov':
      return 'video/quicktime';
    case 'mkv':
      return 'video/x-matroska';
    case 'pdf':
      return 'application/pdf';
    case 'zip':
      return 'application/zip';
    case 'txt':
    case 'md':
    case 'log':
      return 'text/plain';
    default:
      return 'application/octet-stream';
  }
}

String joinPath(String dir, String name) => dir.isEmpty ? name : '$dir/$name';

String parentPath(String path) {
  final i = path.lastIndexOf('/');
  return i < 0 ? '' : path.substring(0, i);
}

String normalizeGuestCode(String raw) {
  final upper = raw.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
  return upper.length > 8 ? upper.substring(0, 8) : upper;
}

String groupGuestCode(String raw) {
  final c = normalizeGuestCode(raw);
  return c.length > 4 ? '${c.substring(0, 4)}-${c.substring(4)}' : c;
}

String? validateFolderName(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '名称不能为空';
  if (trimmed == '.' || trimmed == '..') return '名称不能为 . 或 ..';
  if (trimmed.contains('/') || trimmed.contains('\\')) return '名称不能包含 / 或 \\';
  if (RegExp(r'[\x00-\x1f]').hasMatch(trimmed)) return '名称不能包含控制字符';
  return null;
}

String _truncateUtf8(String input, int maxBytes) {
  if (utf8.encode(input).length <= maxBytes) return input;
  final buf = StringBuffer();
  var bytes = 0;
  for (final rune in input.runes) {
    final s = String.fromCharCode(rune);
    final len = utf8.encode(s).length;
    if (bytes + len > maxBytes) break;
    buf.write(s);
    bytes += len;
  }
  return buf.toString();
}

String makeUniqueName(String name, Set<String> existing) {
  if (!existing.contains(name)) {
    existing.add(name);
    return name;
  }
  final dot = name.lastIndexOf('.');
  final hasExt = dot > 0 && dot < name.length - 1;
  final stem = hasExt ? name.substring(0, dot) : name;
  final ext = hasExt ? name.substring(dot) : '';
  var n = 1;
  while (true) {
    final suffix = ' ($n)$ext';
    final maxStem = (255 - utf8.encode(suffix).length).clamp(1, 255);
    final candidate = '${_truncateUtf8(stem, maxStem)}$suffix';
    if (!existing.contains(candidate)) {
      existing.add(candidate);
      return candidate;
    }
    n++;
  }
}

String formatExistingLocations(ExistingBlobInfo info) {
  final parts = <String>[];
  if (info.privatePaths.isNotEmpty) {
    final shown = info.privatePaths.take(2).join('、');
    final more =
        info.privatePaths.length > 2 ? ' 等 ${info.privatePaths.length} 处' : '';
    parts.add('私有：$shown$more');
  }
  if (info.images.isNotEmpty) {
    final shown = info.images
        .take(2)
        .map((x) => '「${x.albumName}」/${x.origName}')
        .join('、');
    final more = info.images.length > 2 ? ' 等 ${info.images.length} 张' : '';
    parts.add('图床：$shown$more');
  }
  return parts.join('；');
}
