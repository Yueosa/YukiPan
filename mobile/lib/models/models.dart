class UserInfo {
  final String id;
  final String username;

  const UserInfo({required this.id, required this.username});

  factory UserInfo.fromJson(Map<String, dynamic> j) => UserInfo(
        id: j['id'] as String,
        username: j['username'] as String,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'username': username,
      };
}

class SpaceQuota {
  final int used;
  final int limit;

  const SpaceQuota({required this.used, required this.limit});

  double get ratio => limit > 0 ? (used / limit).clamp(0.0, 1.0) : 0.0;

  factory SpaceQuota.fromJson(Map<String, dynamic> j) => SpaceQuota(
        used: (j['used'] as num).toInt(),
        limit: (j['limit'] as num).toInt(),
      );

  Map<String, dynamic> toJson() => {
        'used': used,
        'limit': limit,
      };
}

class DiskView {
  final int free;
  final int reserve;

  const DiskView({required this.free, required this.reserve});

  factory DiskView.fromJson(Map<String, dynamic> j) => DiskView(
        free: (j['free'] as num).toInt(),
        reserve: (j['reserve'] as num).toInt(),
      );

  Map<String, dynamic> toJson() => {
        'free': free,
        'reserve': reserve,
      };
}

class QuotaView {
  final SpaceQuota privateSpace;
  final SpaceQuota images;
  final SpaceQuota guest;
  final DiskView disk;

  const QuotaView({
    required this.privateSpace,
    required this.images,
    required this.guest,
    required this.disk,
  });

  factory QuotaView.fromJson(Map<String, dynamic> j) => QuotaView(
        privateSpace: SpaceQuota.fromJson(j['private'] as Map<String, dynamic>),
        images: SpaceQuota.fromJson(j['images'] as Map<String, dynamic>),
        guest: SpaceQuota.fromJson(j['guest'] as Map<String, dynamic>),
        disk: DiskView.fromJson(j['disk'] as Map<String, dynamic>),
      );

  Map<String, dynamic> toJson() => {
        'private': privateSpace.toJson(),
        'images': images.toJson(),
        'guest': guest.toJson(),
        'disk': disk.toJson(),
      };
}

class FsEntry {
  final String name;
  final bool isDir;
  final int size;
  final DateTime? modified;

  const FsEntry({
    required this.name,
    required this.isDir,
    required this.size,
    required this.modified,
  });

  factory FsEntry.fromJson(Map<String, dynamic> j) => FsEntry(
        name: j['name'] as String,
        isDir: j['is_dir'] as bool,
        size: (j['size'] as num).toInt(),
        modified: j['modified'] != null
            ? DateTime.tryParse(j['modified'] as String)
            : null,
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'is_dir': isDir,
        'size': size,
        'modified': modified?.toIso8601String(),
      };
}

class UploadResp {
  final String path;
  final int size;
  final String sha256;
  final bool deduped;

  const UploadResp({
    required this.path,
    required this.size,
    required this.sha256,
    required this.deduped,
  });

  factory UploadResp.fromJson(Map<String, dynamic> j) => UploadResp(
        path: j['path'] as String,
        size: (j['size'] as num).toInt(),
        sha256: j['sha256'] as String,
        deduped: j['deduped'] as bool,
      );
}

class AlbumView {
  final String id;
  final String name;
  final String description;
  final String? coverImageId;
  final int sortOrder;
  final bool isDefault;
  final int imageCount;
  final String? coverUrl;

  const AlbumView({
    required this.id,
    required this.name,
    this.description = '',
    this.coverImageId,
    this.sortOrder = 0,
    required this.isDefault,
    required this.imageCount,
    required this.coverUrl,
  });

  factory AlbumView.fromJson(Map<String, dynamic> j) => AlbumView(
        id: j['id'] as String,
        name: j['name'] as String,
        description: (j['description'] as String?) ?? '',
        coverImageId: j['cover_image_id'] as String?,
        sortOrder: (j['sort_order'] as num?)?.toInt() ?? 0,
        isDefault: j['is_default'] as bool,
        imageCount: (j['image_count'] as num).toInt(),
        coverUrl: j['cover_url'] as String?,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'description': description,
        'cover_image_id': coverImageId,
        'sort_order': sortOrder,
        'is_default': isDefault,
        'image_count': imageCount,
        'cover_url': coverUrl,
      };
}

class TagView {
  final String id;
  final String name;
  final int count;

  const TagView({
    required this.id,
    required this.name,
    required this.count,
  });

  factory TagView.fromJson(Map<String, dynamic> j) => TagView(
        id: j['id'] as String,
        name: j['name'] as String,
        count: (j['count'] as num).toInt(),
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'count': count,
      };
}

class MonthBucket {
  final String month;
  final int count;

  const MonthBucket({required this.month, required this.count});

  factory MonthBucket.fromJson(Map<String, dynamic> j) => MonthBucket(
        month: j['month'] as String,
        count: (j['count'] as num).toInt(),
      );

  Map<String, dynamic> toJson() => {
        'month': month,
        'count': count,
      };
}

class ImageView {
  final String id;
  final String url;
  final String? thumbUrl;
  final String origName;
  final String title;
  final String description;
  final DateTime? takenAt;
  final int? width;
  final int? height;
  final bool isFavorite;
  final String sha256;
  final int size;
  final String albumId;
  final String albumName;
  final List<String> tags;
  final DateTime createdAt;

  const ImageView({
    required this.id,
    required this.url,
    required this.thumbUrl,
    required this.origName,
    this.title = '',
    this.description = '',
    this.takenAt,
    this.width,
    this.height,
    this.isFavorite = false,
    required this.sha256,
    required this.size,
    required this.albumId,
    required this.albumName,
    required this.tags,
    required this.createdAt,
  });

  String get displayTitle => title.trim().isNotEmpty ? title.trim() : origName;

  DateTime get effectiveDate => takenAt ?? createdAt;

  double? get aspectRatio =>
      (width != null && height != null && height! > 0) ? width! / height! : null;

  ImageView copyWith({
    String? title,
    String? description,
    DateTime? takenAt,
    bool clearTakenAt = false,
    int? width,
    int? height,
    bool? isFavorite,
    String? albumId,
    String? albumName,
    List<String>? tags,
  }) =>
      ImageView(
        id: id,
        url: url,
        thumbUrl: thumbUrl,
        origName: origName,
        title: title ?? this.title,
        description: description ?? this.description,
        takenAt: clearTakenAt ? null : (takenAt ?? this.takenAt),
        width: width ?? this.width,
        height: height ?? this.height,
        isFavorite: isFavorite ?? this.isFavorite,
        sha256: sha256,
        size: size,
        albumId: albumId ?? this.albumId,
        albumName: albumName ?? this.albumName,
        tags: tags ?? this.tags,
        createdAt: createdAt,
      );

  factory ImageView.fromJson(Map<String, dynamic> j) => ImageView(
        id: j['id'] as String,
        url: j['url'] as String,
        thumbUrl: j['thumb_url'] as String?,
        origName: j['orig_name'] as String,
        title: (j['title'] as String?) ?? '',
        description: (j['description'] as String?) ?? '',
        takenAt: j['taken_at'] != null
            ? DateTime.tryParse(j['taken_at'] as String)
            : null,
        width: (j['width'] as num?)?.toInt(),
        height: (j['height'] as num?)?.toInt(),
        isFavorite: (j['is_favorite'] as bool?) ?? false,
        sha256: j['sha256'] as String,
        size: (j['size'] as num).toInt(),
        albumId: j['album_id'] as String,
        albumName: j['album_name'] as String,
        tags: ((j['tags'] as List?) ?? const []).cast<String>(),
        createdAt: DateTime.parse(j['created_at'] as String),
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url,
        'thumb_url': thumbUrl,
        'orig_name': origName,
        'title': title,
        'description': description,
        'taken_at': takenAt?.toIso8601String(),
        'width': width,
        'height': height,
        'is_favorite': isFavorite,
        'sha256': sha256,
        'size': size,
        'album_id': albumId,
        'album_name': albumName,
        'tags': tags,
        'created_at': createdAt.toIso8601String(),
      };
}

class ImageUploadResp {
  final ImageView image;
  final bool deduped;

  const ImageUploadResp({required this.image, required this.deduped});

  factory ImageUploadResp.fromJson(Map<String, dynamic> j) => ImageUploadResp(
        image: ImageView.fromJson(j),
        deduped: (j['deduped'] as bool?) ?? false,
      );
}

class PageData<T> {
  final List<T> items;
  final int total;
  final int page;
  final int perPage;

  const PageData({
    required this.items,
    required this.total,
    required this.page,
    required this.perPage,
  });
}

class ShareBatchResp {
  final AlbumView album;
  final bool albumCreated;
  final int shared;
  final int deduped;
  final List<String> skippedDuplicateNames;
  final int skippedNonImages;
  final List<String> skippedTooLarge;

  const ShareBatchResp({
    required this.album,
    required this.albumCreated,
    required this.shared,
    required this.deduped,
    required this.skippedDuplicateNames,
    required this.skippedNonImages,
    required this.skippedTooLarge,
  });

  factory ShareBatchResp.fromJson(Map<String, dynamic> j) => ShareBatchResp(
        album: AlbumView.fromJson(j['album'] as Map<String, dynamic>),
        albumCreated: (j['album_created'] as bool?) ?? false,
        shared: (j['shared'] as num).toInt(),
        deduped: (j['deduped'] as num).toInt(),
        skippedDuplicateNames:
            ((j['skipped_duplicate_names'] as List?) ?? const []).cast<String>(),
        skippedNonImages: (j['skipped_non_images'] as num).toInt(),
        skippedTooLarge:
            ((j['skipped_too_large'] as List?) ?? const []).cast<String>(),
      );
}

class GuestUploadResp {
  final String url;
  final String origName;
  final String sha256;
  final int size;
  final DateTime expiresAt;
  final bool deduped;
  final String? keyId;
  final String? keyCode;
  final String? keyNote;

  const GuestUploadResp({
    required this.url,
    required this.origName,
    required this.sha256,
    required this.size,
    required this.expiresAt,
    required this.deduped,
    this.keyId,
    this.keyCode,
    this.keyNote,
  });

  factory GuestUploadResp.fromJson(Map<String, dynamic> j) => GuestUploadResp(
        url: j['url'] as String,
        origName: j['orig_name'] as String,
        sha256: j['sha256'] as String,
        size: (j['size'] as num).toInt(),
        expiresAt: DateTime.parse(j['expires_at'] as String),
        deduped: (j['deduped'] as bool?) ?? false,
        keyId: j['key_id'] as String?,
        keyCode: j['key_code'] as String?,
        keyNote: j['key_note'] as String?,
      );
}

class GuestView {
  final String id;
  final String url;
  final String origName;
  final String sha256;
  final int size;
  final String sourceIp;
  final String? keyId;
  final String? keyCode;
  final String? keyNote;
  final DateTime createdAt;
  final DateTime expiresAt;

  const GuestView({
    required this.id,
    required this.url,
    required this.origName,
    required this.sha256,
    required this.size,
    required this.sourceIp,
    this.keyId,
    required this.keyCode,
    this.keyNote,
    required this.createdAt,
    required this.expiresAt,
  });

  factory GuestView.fromJson(Map<String, dynamic> j) => GuestView(
        id: j['id'] as String,
        url: j['url'] as String,
        origName: j['orig_name'] as String,
        sha256: j['sha256'] as String,
        size: (j['size'] as num).toInt(),
        sourceIp: j['source_ip'] as String,
        keyId: j['key_id'] as String?,
        keyCode: j['key_code'] as String?,
        keyNote: j['key_note'] as String?,
        createdAt: DateTime.parse(j['created_at'] as String),
        expiresAt: DateTime.parse(j['expires_at'] as String),
      );
}

class GuestKeyFileView {
  final String id;
  final String url;
  final String origName;
  final int size;
  final DateTime createdAt;
  final DateTime expiresAt;

  const GuestKeyFileView({
    required this.id,
    required this.url,
    required this.origName,
    required this.size,
    required this.createdAt,
    required this.expiresAt,
  });

  factory GuestKeyFileView.fromJson(Map<String, dynamic> j) => GuestKeyFileView(
        id: j['id'] as String,
        url: j['url'] as String,
        origName: j['orig_name'] as String,
        size: (j['size'] as num).toInt(),
        createdAt: DateTime.parse(j['created_at'] as String),
        expiresAt: DateTime.parse(j['expires_at'] as String),
      );
}

class GuestKeyFilesResp {
  final String code;
  final String note;
  final DateTime expiresAt;
  final List<GuestKeyFileView> items;

  const GuestKeyFilesResp({
    required this.code,
    required this.note,
    required this.expiresAt,
    required this.items,
  });

  factory GuestKeyFilesResp.fromJson(Map<String, dynamic> j) => GuestKeyFilesResp(
        code: j['code'] as String,
        note: (j['note'] as String?) ?? '',
        expiresAt: DateTime.parse(j['expires_at'] as String),
        items: ((j['items'] as List?) ?? const [])
            .map((e) => GuestKeyFileView.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

class GuestKeyView {
  final String id;
  final String code;
  final String note;
  final DateTime createdAt;
  final DateTime expiresAt;
  final DateTime? revokedAt;
  final int fileCount;

  const GuestKeyView({
    required this.id,
    required this.code,
    required this.note,
    required this.createdAt,
    required this.expiresAt,
    required this.revokedAt,
    required this.fileCount,
  });

  String get status {
    if (revokedAt != null) return 'revoked';
    return expiresAt.isAfter(DateTime.now()) ? 'active' : 'expired';
  }

  String get statusText {
    switch (status) {
      case 'active':
        return '有效';
      case 'revoked':
        return '已吊销';
      default:
        return '已过期';
    }
  }

  factory GuestKeyView.fromJson(Map<String, dynamic> j) => GuestKeyView(
        id: j['id'] as String,
        code: j['code'] as String,
        note: (j['note'] as String?) ?? '',
        createdAt: DateTime.parse(j['created_at'] as String),
        expiresAt: DateTime.parse(j['expires_at'] as String),
        revokedAt: j['revoked_at'] != null
            ? DateTime.tryParse(j['revoked_at'] as String)
            : null,
        fileCount: (j['file_count'] as num).toInt(),
      );
}

class ExistingImageInfo {
  final String albumId;
  final String albumName;
  final String origName;

  const ExistingImageInfo({
    required this.albumId,
    required this.albumName,
    required this.origName,
  });

  factory ExistingImageInfo.fromJson(Map<String, dynamic> j) =>
      ExistingImageInfo(
        albumId: j['album_id'] as String,
        albumName: j['album_name'] as String,
        origName: j['orig_name'] as String,
      );
}

class ExistingBlobInfo {
  final List<String> privatePaths;
  final List<ExistingImageInfo> images;

  const ExistingBlobInfo({
    required this.privatePaths,
    required this.images,
  });

  bool get isNotEmpty => privatePaths.isNotEmpty || images.isNotEmpty;

  factory ExistingBlobInfo.fromJson(Map<String, dynamic> j) => ExistingBlobInfo(
        privatePaths:
            ((j['private_paths'] as List?) ?? const []).cast<String>(),
        images: ((j['images'] as List?) ?? const [])
            .map((e) => ExistingImageInfo.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

/// 待上传的本地文件条目（支持来自相册、文件选择器、目录遍历或 Android 系统分享）。
class LocalUploadItem {
  final String localPath;
  final String name;
  final String relDir;
  final String rootFolder;
  final int size;
  String sha256;

  LocalUploadItem({
    required this.localPath,
    required this.name,
    this.relDir = '',
    this.rootFolder = '',
    required this.size,
    this.sha256 = '',
  });

  String get relPath => relDir.isEmpty ? name : '$relDir/$name';

  LocalUploadItem withRemappedRoot(Map<String, String> renameMap) {
    if (rootFolder.isEmpty) return this;
    final mapped = renameMap[rootFolder];
    if (mapped == null || mapped.isEmpty || mapped == rootFolder) return this;
    final segs = relDir.split('/');
    segs[0] = mapped;
    return LocalUploadItem(
      localPath: localPath,
      name: name,
      relDir: segs.join('/'),
      rootFolder: mapped,
      size: size,
      sha256: sha256,
    );
  }
}

class SessionView {
  final String id;
  final String ipAddress;
  final String userAgent;
  final DateTime createdAt;
  final DateTime lastSeenAt;
  final DateTime expiresAt;
  final bool isCurrent;

  const SessionView({
    required this.id,
    required this.ipAddress,
    required this.userAgent,
    required this.createdAt,
    required this.lastSeenAt,
    required this.expiresAt,
    required this.isCurrent,
  });

  factory SessionView.fromJson(Map<String, dynamic> j) => SessionView(
        id: j['id'] as String,
        ipAddress: (j['ip_address'] as String?) ?? '',
        userAgent: (j['user_agent'] as String?) ?? '',
        createdAt: DateTime.parse(j['created_at'] as String),
        lastSeenAt: DateTime.parse(j['last_seen_at'] as String),
        expiresAt: DateTime.parse(j['expires_at'] as String),
        isCurrent: (j['is_current'] as bool?) ?? false,
      );
}

class FsSearchHit {
  final String path;
  final String name;
  final bool isDir;
  final int size;
  final DateTime? modified;

  const FsSearchHit({
    required this.path,
    required this.name,
    required this.isDir,
    required this.size,
    required this.modified,
  });

  factory FsSearchHit.fromJson(Map<String, dynamic> j) => FsSearchHit(
        path: j['path'] as String,
        name: j['name'] as String,
        isDir: j['is_dir'] as bool,
        size: (j['size'] as num).toInt(),
        modified: j['modified'] != null
            ? DateTime.tryParse(j['modified'] as String)
            : null,
      );
}

class GalleryShareRef {
  final String id;
  final String albumId;
  final String albumName;
  final String origName;

  const GalleryShareRef({
    required this.id,
    required this.albumId,
    required this.albumName,
    required this.origName,
  });

  factory GalleryShareRef.fromJson(Map<String, dynamic> j) => GalleryShareRef(
        id: j['id'] as String,
        albumId: j['album_id'] as String,
        albumName: j['album_name'] as String,
        origName: j['orig_name'] as String,
      );
}

class GuestShareRef {
  final String id;
  final String url;
  final String origName;
  final String? keyCode;
  final String? keyNote;
  final DateTime expiresAt;

  const GuestShareRef({
    required this.id,
    required this.url,
    required this.origName,
    this.keyCode,
    this.keyNote,
    required this.expiresAt,
  });

  factory GuestShareRef.fromJson(Map<String, dynamic> j) => GuestShareRef(
        id: j['id'] as String,
        url: j['url'] as String,
        origName: j['orig_name'] as String,
        keyCode: j['key_code'] as String?,
        keyNote: j['key_note'] as String?,
        expiresAt: DateTime.parse(j['expires_at'] as String),
      );
}

class FsInfoView {
  final String path;
  final String name;
  final bool isDir;
  final int size;
  final int fileCount;
  final int dirCount;
  final DateTime? modified;
  final String? sha256;
  final List<GalleryShareRef> galleryShares;
  final List<GuestShareRef> guestShares;

  const FsInfoView({
    required this.path,
    required this.name,
    required this.isDir,
    required this.size,
    required this.fileCount,
    required this.dirCount,
    this.modified,
    this.sha256,
    this.galleryShares = const [],
    this.guestShares = const [],
  });

  factory FsInfoView.fromJson(Map<String, dynamic> j) => FsInfoView(
        path: j['path'] as String,
        name: j['name'] as String,
        isDir: j['is_dir'] as bool,
        size: (j['size'] as num).toInt(),
        fileCount: (j['file_count'] as num).toInt(),
        dirCount: (j['dir_count'] as num).toInt(),
        modified: j['modified'] != null
            ? DateTime.tryParse(j['modified'] as String)
            : null,
        sha256: j['sha256'] as String?,
        galleryShares: ((j['gallery_shares'] as List?) ?? const [])
            .map((e) => GalleryShareRef.fromJson(e as Map<String, dynamic>))
            .toList(),
        guestShares: ((j['guest_shares'] as List?) ?? const [])
            .map((e) => GuestShareRef.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

class GuestShareBatchResp {
  final List<GuestUploadResp> items;
  final List<String> skippedUnsupported;
  final List<String> skippedTooLarge;
  final String? keyId;
  final String? keyCode;
  final String? keyNote;

  const GuestShareBatchResp({
    required this.items,
    this.skippedUnsupported = const [],
    this.skippedTooLarge = const [],
    this.keyId,
    this.keyCode,
    this.keyNote,
  });

  factory GuestShareBatchResp.fromJson(Map<String, dynamic> j) =>
      GuestShareBatchResp(
        items: ((j['items'] as List?) ?? const [])
            .map((e) => GuestUploadResp.fromJson(e as Map<String, dynamic>))
            .toList(),
        skippedUnsupported:
            ((j['skipped_unsupported'] as List?) ?? const []).cast<String>(),
        skippedTooLarge:
            ((j['skipped_too_large'] as List?) ?? const []).cast<String>(),
        keyId: j['key_id'] as String?,
        keyCode: j['key_code'] as String?,
        keyNote: j['key_note'] as String?,
      );
}
