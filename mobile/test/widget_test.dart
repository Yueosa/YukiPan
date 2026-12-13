import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yukipan_mobile/models/models.dart';
import 'package:yukipan_mobile/services/api_client.dart';
import 'package:yukipan_mobile/services/app_state.dart';
import 'package:yukipan_mobile/services/cache_store.dart';
import 'package:yukipan_mobile/services/format.dart';
import 'package:yukipan_mobile/services/sse_client.dart';

void main() {
  test('defaultServerUrl is empty for public release', () {
    expect(AppState.defaultServerUrl, isEmpty);
    final api = YukiApiClient(baseUrl: AppState.defaultServerUrl);
    expect(api.hasBaseUrl, isFalse);
    expect(api.baseUrl, isEmpty);
  });
  test('makeUniqueName appends incremental suffix without colliding', () {
    final existing = {'photo.jpg', 'photo (1).jpg'};
    expect(makeUniqueName('photo.jpg', existing), 'photo (2).jpg');
    expect(makeUniqueName('photo.jpg', existing), 'photo (3).jpg');
    expect(makeUniqueName('readme', existing), 'readme');
    expect(makeUniqueName('readme', existing), 'readme (1)');
  });

  test('makeUniqueName respects 255-byte UTF-8 filename limit', () {
    final longStem = '图' * 100; // 300 UTF-8 bytes
    final orig = '$longStem.png';
    final existing = {orig};
    final renamed = makeUniqueName(orig, existing);
    expect(utf8.encode(renamed).length, lessThanOrEqualTo(255));
    expect(renamed.endsWith(' (1).png'), isTrue);
  });

  test('GuestView and GuestKeyFilesResp parse key binding metadata', () {
    final view = GuestView.fromJson({
      'id': 'g1',
      'url': '/guest/abc/doc.pdf',
      'orig_name': 'doc.pdf',
      'sha256': 'a' * 64,
      'size': 1024,
      'source_ip': '127.0.0.1',
      'key_id': 'k1',
      'key_code': 'ABCD1234',
      'key_note': '给朋友的资料',
      'created_at': '2026-12-09T10:00:00Z',
      'expires_at': '2026-12-10T10:00:00Z',
    });
    expect(view.keyId, 'k1');
    expect(view.keyCode, 'ABCD1234');
    expect(view.keyNote, '给朋友的资料');

    final resp = GuestKeyFilesResp.fromJson({
      'code': 'ABCD1234',
      'note': '给朋友的资料',
      'expires_at': '2026-12-10T10:00:00Z',
      'items': [
        {
          'id': 'g1',
          'url': '/guest/abc/doc.pdf',
          'orig_name': 'doc.pdf',
          'size': 1024,
          'created_at': '2026-12-09T10:00:00Z',
          'expires_at': '2026-12-10T10:00:00Z',
        },
      ],
    });
    expect(resp.note, '给朋友的资料');
    expect(resp.items.length, 1);
    expect(resp.items.first.origName, 'doc.pdf');
  });

  test('validateFolderName rejects invalid directory names', () {
    expect(validateFolderName('旅行2026'), isNull);
    expect(validateFolderName(''), isNotNull);
    expect(validateFolderName('   '), isNotNull);
    expect(validateFolderName('.'), isNotNull);
    expect(validateFolderName('..'), isNotNull);
    expect(validateFolderName('a/b'), isNotNull);
    expect(validateFolderName(r'a\b'), isNotNull);
  });

  test('guest code normalization and grouping', () {
    expect(normalizeGuestCode('ab12-cd34'), 'AB12CD34');
    expect(groupGuestCode('ab12cd34'), 'AB12-CD34');
    expect(groupGuestCode('ab12'), 'AB12');
  });

  test('fmtBytes and fmtCountdown format cleanly', () {
    expect(fmtBytes(512), '512 B');
    expect(fmtBytes(2048), '2.0 KB');
    expect(fmtCountdown(const Duration(hours: 1, minutes: 2, seconds: 3)), '01:02:03');
    expect(fmtCountdown(Duration.zero), '00:00:00');
  });

  test('LocalUploadItem remaps root folder cleanly', () {
    final item = LocalUploadItem(
      localPath: '/tmp/a.jpg',
      name: 'a.jpg',
      relDir: '旅行/day1',
      rootFolder: '旅行',
      size: 100,
    );
    final remapped = item.withRemappedRoot({'旅行': '日本旅行'});
    expect(remapped.rootFolder, '日本旅行');
    expect(remapped.relDir, '日本旅行/day1');
    expect(remapped.relPath, '日本旅行/day1/a.jpg');
  });

  test('formatExistingLocations describes private and gallery hits', () {
    const info = ExistingBlobInfo(
      privatePaths: ['photos/a.jpg'],
      images: [
        ExistingImageInfo(albumId: '1', albumName: '风景', origName: 'a.jpg'),
      ],
    );
    final text = formatExistingLocations(info);
    expect(text, contains('私有：photos/a.jpg'));
    expect(text, contains('图床：「风景」/a.jpg'));
  });

  test('ImageView parses rich metadata and falls back displayTitle cleanly', () {
    final withTitle = ImageView.fromJson({
      'id': 'img1',
      'url': '/public/images/a.png',
      'thumb_url': '/public/thumbs/a.webp',
      'orig_name': 'IMG_001.png',
      'title': '2025国际ACM比赛',
      'description': '杭州赛区',
      'taken_at': '2025-11-15T10:30:00Z',
      'width': 1920,
      'height': 1080,
      'is_favorite': true,
      'sha256': 'b' * 64,
      'size': 2048,
      'album_id': 'alb1',
      'album_name': '比赛',
      'tags': ['ACM', '获奖'],
      'created_at': '2026-12-10T10:00:00Z',
    });
    expect(withTitle.displayTitle, '2025国际ACM比赛');
    expect(withTitle.aspectRatio, closeTo(16 / 9, 0.001));
    expect(withTitle.isFavorite, isTrue);
    expect(withTitle.effectiveDate.year, 2025);

    final withoutTitle = ImageView.fromJson({
      'id': 'img2',
      'url': '/public/images/b.png',
      'thumb_url': null,
      'orig_name': 'raw.png',
      'sha256': 'c' * 64,
      'size': 512,
      'album_id': 'alb1',
      'album_name': '比赛',
      'tags': [],
      'created_at': '2026-12-10T10:00:00Z',
    });
    expect(withoutTitle.displayTitle, 'raw.png');
    expect(withoutTitle.isFavorite, isFalse);
    expect(withoutTitle.aspectRatio, isNull);
  });

  test('SseFrameParser handles split chunks, CRLF, comments, and events', () {
    final parser = SseFrameParser();
    expect(parser.addChunk(':ping\r\n\r\nevent: ready\r\ndata: {"seq":'), isEmpty);
    final frames = parser.addChunk(
      '0,"authed":true}\r\n\r\nevent: sync\nid: 7\ndata: {"space":"photos","action":"upload"}\n\n',
    );
    expect(frames.length, 2);
    expect(frames[0].event, 'ready');
    expect(frames[0].data, '{"seq":0,"authed":true}');
    expect(frames[1].event, 'sync');
    expect(frames[1].id, '7');
    expect(frames[1].data, '{"space":"photos","action":"upload"}');
  });

  test('CacheStore persists and clears server-scoped SWR data', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final cache = CacheStore()..attachPrefs(prefs);
    const server = 'https://pan.example.com';

    await cache.setAlbums(server, const [
      AlbumView(
        id: 'a1',
        name: '风景',
        isDefault: false,
        imageCount: 3,
        coverUrl: '/public/thumbs/1.webp',
      ),
    ]);
    await cache.setFsEntries(server, 'docs', [
      FsEntry(
        name: 'readme.md',
        isDir: false,
        size: 120,
        modified: DateTime.utc(2026, 12, 10),
      ),
    ]);

    final freshCache = CacheStore()..attachPrefs(prefs);
    expect(freshCache.getAlbums(server)?.single.name, '风景');
    expect(freshCache.getFsEntries(server, 'docs')?.single.name, 'readme.md');

    await freshCache.clearPrivateData(server);
    expect(freshCache.getFsEntries(server, 'docs'), isNull);
    expect(freshCache.getAlbums(server)?.length, 1);
  });

  test('v0.3.0 models parse album metadata, sessions, fs info, and batch share', () {
    final album = AlbumView.fromJson({
      'id': 'alb1',
      'name': '毕业旅行',
      'description': '云南大理 2026',
      'cover_image_id': 'img9',
      'sort_order': -5,
      'is_default': false,
      'image_count': 12,
      'cover_url': '/public/thumbs/9.webp',
    });
    expect(album.description, '云南大理 2026');
    expect(album.coverImageId, 'img9');
    expect(album.sortOrder, -5);

    final legacyAlbum = AlbumView.fromJson({
      'id': 'alb0',
      'name': '默认',
      'is_default': true,
      'image_count': 0,
      'cover_url': null,
    });
    expect(legacyAlbum.description, isEmpty);
    expect(legacyAlbum.sortOrder, 0);

    final sess = SessionView.fromJson({
      'id': 's1',
      'ip_address': '192.168.1.5',
      'user_agent': 'YukiPan/0.3.0 Android',
      'created_at': '2026-12-10T10:00:00Z',
      'last_seen_at': '2026-12-10T11:00:00Z',
      'expires_at': '2026-12-17T10:00:00Z',
      'is_current': true,
    });
    expect(sess.isCurrent, isTrue);
    expect(sess.ipAddress, '192.168.1.5');

    final info = FsInfoView.fromJson({
      'path': 'docs/report.pdf',
      'name': 'report.pdf',
      'is_dir': false,
      'size': 4096,
      'file_count': 1,
      'dir_count': 0,
      'modified': '2026-12-10T10:00:00Z',
      'sha256': 'f' * 64,
      'gallery_shares': [
        {
          'id': 'img1',
          'album_id': 'a1',
          'album_name': '归档',
          'orig_name': 'report.pdf',
        },
      ],
      'guest_shares': [
        {
          'id': 'g1',
          'url': '/guest/tok/report.pdf',
          'orig_name': 'report.pdf',
          'key_code': 'ABCD1234',
          'key_note': '审阅',
          'expires_at': '2026-12-11T10:00:00Z',
        },
      ],
    });
    expect(info.galleryShares.single.albumName, '归档');
    expect(info.guestShares.single.keyCode, 'ABCD1234');

    final batch = GuestShareBatchResp.fromJson({
      'items': [],
      'skipped_unsupported': ['folder'],
      'skipped_too_large': ['huge.iso'],
      'key_id': 'k1',
      'key_code': 'WXYZ5678',
      'key_note': '批量',
    });
    expect(batch.skippedTooLarge, ['huge.iso']);
    expect(batch.keyCode, 'WXYZ5678');
  });

  test('format helpers sanitize download names and recognize PDF/code types', () {
    expect(sanitizeDownloadFilename('../../etc/passwd'), 'passwd');
    expect(sanitizeDownloadFilename(r'a\b\photo:1*.png'), 'photo_1_.png');
    expect(sanitizeDownloadFilename('..'), 'yukipan_file');
    expect(isPdfName('paper.PDF'), isTrue);
    expect(isTextName('main.rs'), isTrue);
    expect(isTextName('app.tsx'), isTrue);
    expect(isTextName('schema.sql'), isTrue);
  });

  test('AppState upload pool caps concurrency at 3 and supports retry', () async {
    final state = AppState();
    var running = 0;
    var maxRunning = 0;
    var failOnce = true;
    final batchDone = Completer<void>();

    state.enqueueUploadTasks(
      spaceLabel: '私有',
      items: List.generate(
        5,
        (i) => (
          displayName: 'file_$i.bin',
          size: 1024,
          run: (UploadTask task) async {
            running++;
            if (running > maxRunning) maxRunning = running;
            await Future<void>.delayed(const Duration(milliseconds: 25));
            running--;
            if (i == 2 && failOnce) {
              failOnce = false;
              throw Exception('simulated network blip');
            }
          },
        ),
      ),
      onBatchDone: () {
        if (!batchDone.isCompleted) batchDone.complete();
      },
    );

    await batchDone.future.timeout(const Duration(seconds: 5));
    expect(maxRunning, lessThanOrEqualTo(3));
    expect(maxRunning, greaterThanOrEqualTo(2));
    final failed = state.uploads.where((t) => t.phase == UploadTaskPhase.error).toList();
    expect(failed.length, 1);
    expect(failed.single.canRetry, isTrue);

    state.retryUpload(failed.single);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(failed.single.phase, UploadTaskPhase.done);
    expect(state.uploads.every((t) => t.phase == UploadTaskPhase.done), isTrue);
  });
}
