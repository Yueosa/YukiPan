import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yukipan_mobile/models/models.dart';
import 'package:yukipan_mobile/services/api_client.dart';
import 'package:yukipan_mobile/services/app_state.dart';
import 'package:yukipan_mobile/services/format.dart';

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
}
