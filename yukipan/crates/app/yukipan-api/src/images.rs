//! 图床接口 (文档第 3、7 章): 公开读 (相册/墙/标签) + 登录管理 (10 端点)。
//!
//! 组合: store 的相册/图片指向/标签 (库, 列表以库为准) + BlobStore 的 blob 落盘
//! + public/images/ 下的公开 hardlink (server 生成的公开名, 用户输入不进文件名)。
//! 配额走 images 空间 (文档第 6 章: 图床 2G 引用配额 + 20MB 单文件 + 扩展名白名单)。

use std::collections::HashSet;

use axum::Json;
use axum::extract::{Multipart, Query, State};
use axum::http::HeaderMap;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;
use yukipan_fs::{DataRoot, LogicalPath};
use yukipan_store::{ImageRef, Space, normalize_tag_name};

use crate::AppState;
use crate::auth::AuthUser;
use crate::error::ApiError;
use crate::util::{content_length, internal_io, multipart_err};
use crate::wire::Envelope;
use tracing::warn;

/// 公开 url 前缀 (nginx 直出, 文档第 8 章)。
const PUBLIC_URL_PREFIX: &str = "/public/images/";

/// 相册视图 (公开)。
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct AlbumView {
    pub id: Uuid,
    pub name: String,
    pub is_default: bool,
    pub image_count: u64,
    pub cover_url: Option<String>,
}

/// 标签视图 (公开)。
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct TagView {
    pub id: Uuid,
    pub name: String,
    pub count: u64,
}

/// 图片视图 (公开): 不带 user_id 等隐私字段。
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct ImageView {
    pub id: Uuid,
    pub url: String,
    /// 缩略图 url (长边 640 webp); 没生成 (坏图/avif/存量) 为 null, 前端回退 url。
    pub thumb_url: Option<String>,
    pub orig_name: String,
    pub sha256: String,
    pub size: u64,
    pub album_id: Uuid,
    pub album_name: String,
    pub tags: Vec<String>,
    pub created_at: DateTime<Utc>,
}

/// 上传/秒传/分享出参: 图片视图 + 是否复用了墙上已有指向。
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct ImageUploadResp {
    #[serde(flatten)]
    pub image: ImageView,
    pub deduped: bool,
}

/// 分页出参。
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct Page<T> {
    pub items: Vec<T>,
    pub total: u64,
    pub page: u32,
    pub per_page: u32,
}

#[derive(Debug, Deserialize)]
pub struct ListQuery {
    album_id: Option<Uuid>,
    tag: Option<String>,
    page: Option<u32>,
    per_page: Option<u32>,
}

#[derive(Debug, Deserialize)]
pub struct NameReq {
    name: String,
}

#[derive(Debug, Deserialize)]
pub struct IdReq {
    id: Uuid,
}

#[derive(Debug, Deserialize)]
pub struct InstantReq {
    /// 原名 (展示与扩展名判定的依据)。
    name: String,
    sha256: String,
    size: u64,
    album_id: Option<Uuid>,
    tags: Option<Vec<String>>,
}

#[derive(Debug, Deserialize)]
pub struct TagsReq {
    id: Uuid,
    tags: Vec<String>,
}

#[derive(Debug, Deserialize)]
pub struct ShareReq {
    path: String,
    album_id: Option<Uuid>,
}

#[derive(Debug, Deserialize)]
pub struct AlbumFilenamesQuery {
    album_id: Uuid,
}

#[derive(Debug, Deserialize)]
pub struct ShareDirReq {
    pub path: String,
    pub album_id: Option<Uuid>,
    pub album_name: Option<String>,
    pub recursive: Option<bool>,
    pub skip_duplicate_name: Option<bool>,
}

#[derive(Debug, Deserialize)]
pub struct ShareBatchReq {
    pub paths: Vec<String>,
    pub album_id: Option<Uuid>,
    pub album_name: Option<String>,
    pub recursive: Option<bool>,
    pub skip_duplicate_name: Option<bool>,
}

/// 批量/目录分享到图床的汇总结果。
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct ShareBatchResp {
    pub album: AlbumView,
    pub album_created: bool,
    pub shared: u64,
    pub deduped: u64,
    pub skipped_duplicate_names: Vec<String>,
    pub skipped_non_images: u64,
    pub skipped_too_large: Vec<String>,
}

fn image_view(state: &AppState, i: ImageRef) -> ImageView {
    let thumb_url = state.blobs.thumb_url(&i.public_name);
    ImageView {
        id: i.id,
        url: format!("{PUBLIC_URL_PREFIX}{}", i.public_name),
        thumb_url,
        orig_name: i.orig_name,
        sha256: i.sha256,
        size: i.size,
        album_id: i.album_id,
        album_name: i.album_name,
        tags: i.tags,
        created_at: i.created_at,
    }
}

fn album_cover_url(state: &AppState, cover: Option<String>) -> Option<String> {
    cover.map(|c| {
        state
            .blobs
            .thumb_url(&c)
            .unwrap_or_else(|| format!("{PUBLIC_URL_PREFIX}{c}"))
    })
}

/// `GET /api/albums` — 公开, 全部相册带图片数与缩略图封面 (无缩略图时回退原图)。
pub async fn list_albums(
    State(state): State<AppState>,
) -> Result<Json<Envelope<Vec<AlbumView>>>, ApiError> {
    let albums = state
        .store
        .list_albums()
        .await?
        .into_iter()
        .map(|a| AlbumView {
            id: a.id,
            name: a.name,
            is_default: a.is_default,
            image_count: a.image_count,
            cover_url: album_cover_url(&state, a.cover),
        })
        .collect();
    Ok(Json(Envelope::ok(albums)))
}

/// `GET /api/images/list` — 公开, 按 album_id / tag 筛, offset 分页 (per_page 上限 100)。
pub async fn list_images(
    State(state): State<AppState>,
    Query(q): Query<ListQuery>,
) -> Result<Json<Envelope<Page<ImageView>>>, ApiError> {
    let page = q.page.unwrap_or(1).max(1);
    let per_page = q.per_page.unwrap_or(20).clamp(1, 100);
    let tag_norm = q.tag.as_deref().map(normalize_tag_name);
    let tag = tag_norm.as_deref().filter(|t| !t.is_empty());
    let (items, total) = state
        .store
        .list_images(q.album_id, tag, page, per_page)
        .await?;
    Ok(Json(Envelope::ok(Page {
        items: items.into_iter().map(|i| image_view(&state, i)).collect(),
        total,
        page,
        per_page,
    })))
}

/// `GET /api/tags` — 公开, 墙上筛选用。
pub async fn list_tags(
    State(state): State<AppState>,
) -> Result<Json<Envelope<Vec<TagView>>>, ApiError> {
    let tags = state
        .store
        .list_tags()
        .await?
        .into_iter()
        .map(|t| TagView {
            id: t.id,
            name: t.name,
            count: t.count,
        })
        .collect();
    Ok(Json(Envelope::ok(tags)))
}

/// `POST /api/albums` `{ name }` — 建相册。
pub async fn create_album(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<NameReq>,
) -> Result<Json<Envelope<AlbumView>>, ApiError> {
    let name = req.name.trim();
    if name.is_empty() {
        return Err(ApiError::bad_request("相册名不能为空"));
    }
    let a = state.store.create_album(user.0.id, name).await?;
    Ok(Json(Envelope::ok(AlbumView {
        id: a.id,
        name: a.name,
        is_default: a.is_default,
        image_count: 0,
        cover_url: None,
    })))
}

/// `POST /api/albums/delete` `{ id }` — 非空册或默认册拒绝。
pub async fn delete_album(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<IdReq>,
) -> Result<Json<Envelope<()>>, ApiError> {
    state.store.delete_album(user.0.id, req.id).await?;
    Ok(Json(Envelope::ok(())))
}

/// `POST /api/images/upload` — multipart `file` + 可选 `album_id` / `tags` (任意字段顺序)。
/// 扩展名白名单 + 单文件上限 (流式截断) + 两道配额闸; 同册已有同 hash 直接回旧图。
pub async fn upload(
    user: AuthUser,
    State(state): State<AppState>,
    headers: HeaderMap,
    mut mp: Multipart,
) -> Result<Json<Envelope<ImageUploadResp>>, ApiError> {
    use tokio::io::AsyncWriteExt;

    let uid = user.0.id;
    let limit = state.config.quota.images_limit;
    let max_file = state.config.quota.images_max_file;

    // 带 multipart 开销的粗检: 超出 上限 + 1MB 余量直接拒 (精确档在流式写入时)。
    if let Some(len) = content_length(&headers)
        && len > max_file + 1024 * 1024
    {
        return Err(ApiError::too_large("单文件超过大小上限"));
    }

    let tmp_dir = state.blobs.data_root().join("tmp");
    std::fs::create_dir_all(&tmp_dir).map_err(internal_io)?;
    let tmp = tmp_dir.join(Uuid::new_v4().to_string());

    let mut filename: Option<String> = None;
    let mut album_id: Option<Uuid> = None;
    let mut tags: Option<Vec<String>> = None;

    let parse_res: Result<(), ApiError> = async {
        while let Some(mut field) = mp.next_field().await.map_err(multipart_err)? {
            match field.name() {
                Some("file") => {
                    let fname = field
                        .file_name()
                        .map(str::to_owned)
                        .ok_or_else(|| ApiError::bad_request("file 字段缺少文件名"))?;
                    let mut file = tokio::fs::File::create(&tmp).await.map_err(internal_io)?;
                    let mut written = 0u64;
                    while let Some(chunk) = field.chunk().await.map_err(multipart_err)? {
                        written += chunk.len() as u64;
                        if written > max_file {
                            return Err(ApiError::too_large("单文件超过大小上限"));
                        }
                        file.write_all(&chunk).await.map_err(internal_io)?;
                    }
                    file.flush().await.map_err(internal_io)?;
                    filename = Some(fname);
                }
                Some("album_id") => {
                    let text = field.text().await.map_err(multipart_err)?;
                    let trimmed = text.trim();
                    if !trimmed.is_empty() {
                        album_id = Some(
                            Uuid::parse_str(trimmed)
                                .map_err(|_| ApiError::bad_request("album_id 不合法"))?,
                        );
                    }
                }
                Some("tags") => {
                    let text = field.text().await.map_err(multipart_err)?;
                    let trimmed = text.trim();
                    if !trimmed.is_empty() {
                        tags = Some(
                            serde_json::from_str(trimmed)
                                .map_err(|_| ApiError::bad_request("tags 需为 JSON 数组字符串"))?,
                        );
                    }
                }
                _ => {}
            }
        }
        Ok(())
    }
    .await;

    if let Err(e) = parse_res {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }

    let Some(filename) = filename else {
        let _ = std::fs::remove_file(&tmp);
        return Err(ApiError::bad_request("multipart 缺少 file 字段"));
    };
    let Some(ext) = image_ext(&filename) else {
        let _ = std::fs::remove_file(&tmp);
        return Err(ApiError::bad_request("不是允许的图片格式 (jpg/jpeg/png/gif/webp/avif)"));
    };

    let resp = finish_image_upload(&state, uid, &tmp, &filename, &ext, album_id, tags, limit).await;
    if resp.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    resp.map(|r| Json(Envelope::ok(r)))
}

/// `POST /api/images/instant` — 秒传 (文档第 6 章): 同册已有同 hash 回旧图;
/// 否则要求「库里有此 hash 且用户已持任一指向 (私有或图床)」才挂新指向。
pub async fn instant(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<InstantReq>,
) -> Result<Json<Envelope<ImageUploadResp>>, ApiError> {
    let uid = user.0.id;
    let sha = req.sha256.to_ascii_lowercase();
    if !is_sha256_hex(&sha) {
        return Err(ApiError::bad_request("sha256 不合法"));
    }
    let Some(ext) = image_ext(&req.name) else {
        return Err(ApiError::bad_request("不是允许的图片格式 (jpg/jpeg/png/gif/webp/avif)"));
    };
    validate_tags(&req.tags)?;
    let album = resolve_album(&state, uid, req.album_id).await?;

    // 同册已有同 hash → 直接回那张, 不加配额。
    if let Some(existing) = state
        .store
        .find_image_in_album(uid, album, &sha)
        .await?
    {
        return Ok(Json(Envelope::ok(ImageUploadResp {
            image: image_view(&state, existing),
            deduped: true,
        })));
    }

    // 双条件: 库里有 hash 且用户已持指向; 「不存在」与「不让你传」同回 404 (防探测)。
    let actual = state.blobs.blob_size(&sha).await?;
    let owned = state.blobs.user_has_any_ref(uid, &sha).await?;
    let (Some(actual), true) = (actual, owned) else {
        return Err(ApiError::not_found("内容不存在或不可秒传"));
    };
    if req.size != actual {
        return Err(ApiError::bad_request("声明大小与内容不符"));
    }
    if actual > state.config.quota.images_max_file {
        return Err(ApiError::too_large("单文件超过图床大小上限"));
    }
    let image = hang_image(&state, uid, album, &req.name, &ext, &sha, actual).await?;
    let image = apply_tags_or_rollback(&state, uid, image, req.tags).await?;
    Ok(Json(Envelope::ok(ImageUploadResp {
        image: image_view(&state, image),
        deduped: false,
    })))
}

/// `POST /api/images/delete` `{ id }` — 删指向: 库行 → 公开文件 → 减账 → blob 收尾。
/// 图床列表以库为准 (文档第 6 章), 所以先删库行; 公开文件删失败只留孤儿 hardlink,
/// 不挡墙, 只记日志。
pub async fn delete_image(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<IdReq>,
) -> Result<Json<Envelope<()>>, ApiError> {
    let uid = user.0.id;
    let image = state.store.delete_image(uid, req.id).await?;
    let path = public_image_path(&state, &image.public_name);
    if let Err(e) = std::fs::remove_file(&path)
        && e.kind() != std::io::ErrorKind::NotFound
    {
        warn!("删除公开图文件失败 ({}): {e}", image.public_name);
    }
    state.blobs.remove_thumb(&image.public_name);
    if let Err(e) = state
        .store
        .usage_sub(uid, Space::Images, image.size)
        .await
    {
        warn!("删图后减账失败 (账本可能漂移): {e}");
    }
    if let Err(e) = state.blobs.delete_blob_if_unreferenced(&image.sha256).await {
        warn!("删图后清理 blob 失败 ({}): {e}", image.sha256);
    }
    Ok(Json(Envelope::ok(())))
}

/// `POST /api/images/tags` `{ id, tags }` — 全量覆盖标签 (不存在的规范化名自动建)。
pub async fn set_tags(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<TagsReq>,
) -> Result<Json<Envelope<Vec<String>>>, ApiError> {
    for t in &req.tags {
        if normalize_tag_name(t).is_empty() {
            return Err(ApiError::bad_request("标签名不能为空白"));
        }
    }
    let tags = state.store.set_image_tags(user.0.id, req.id, &req.tags).await?;
    Ok(Json(Envelope::ok(tags)))
}

/// `POST /api/images/share` `{ path, album_id? }` — 把私有路径指到图床:
/// 不复制字节, 新公开名 + 新指向 + 按引用加配额 (文档第 2、6 章)。
pub async fn share(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<ShareReq>,
) -> Result<Json<Envelope<ImageUploadResp>>, ApiError> {
    let uid = user.0.id;
    let path = LogicalPath::parse(&req.path)?;
    let name = path
        .file_name()
        .ok_or_else(|| ApiError::bad_request("缺少文件路径"))?;
    let Some(ext) = image_ext(name) else {
        return Err(ApiError::bad_request("不是允许的图片格式 (jpg/jpeg/png/gif/webp/avif)"));
    };
    let Some((sha256, size)) = state.blobs.get_private_ref(uid, &path).await? else {
        return Err(ApiError::not_found("私有路径不存在或不是文件"));
    };
    if size > state.config.quota.images_max_file {
        return Err(ApiError::too_large("单文件超过图床大小上限"));
    }
    let album = resolve_album(&state, uid, req.album_id).await?;
    if let Some(existing) = state.store.find_image_in_album(uid, album, &sha256).await? {
        return Ok(Json(Envelope::ok(ImageUploadResp {
            image: image_view(&state, existing),
            deduped: true,
        })));
    }
    let image = hang_image(&state, uid, album, name, &ext, &sha256, size).await?;
    Ok(Json(Envelope::ok(ImageUploadResp {
        image: image_view(&state, image),
        deduped: false,
    })))
}

/// `GET /api/albums/filenames?album_id=` — 登录: 返回该相册下所有图片的原始文件名 (重名预检用)。
pub async fn list_album_filenames(
    user: AuthUser,
    State(state): State<AppState>,
    Query(q): Query<AlbumFilenamesQuery>,
) -> Result<Json<Envelope<Vec<String>>>, ApiError> {
    let names = state
        .store
        .list_album_orig_names(user.0.id, q.album_id)
        .await?;
    Ok(Json(Envelope::ok(names)))
}

/// `POST /api/images/share-dir` — 把私有存储中的整个目录一键暴露到公开图床相册
/// (不复制字节, 仅建 hardlink 与指向; 默认按目录名复用或新建相册)。
pub async fn share_dir(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<ShareDirReq>,
) -> Result<Json<Envelope<ShareBatchResp>>, ApiError> {
    let path = LogicalPath::parse(&req.path)?;
    let root = private_user_root(&state, user.0.id)?;
    let abs = root.resolve_existing(&path)?;
    let meta = std::fs::metadata(&abs).map_err(internal_io)?;
    if !meta.is_dir() {
        return Err(ApiError::bad_request("指定路径不是目录"));
    }
    let resp = share_paths_impl(
        &state,
        user.0.id,
        &[path],
        req.album_id,
        req.album_name.as_deref(),
        req.recursive.unwrap_or(true),
        req.skip_duplicate_name.unwrap_or(true),
    )
    .await?;
    Ok(Json(Envelope::ok(resp)))
}

/// `POST /api/images/share-batch` — 多选私有文件/目录批量分享到指定(或新建)相册。
pub async fn share_batch(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<ShareBatchReq>,
) -> Result<Json<Envelope<ShareBatchResp>>, ApiError> {
    if req.paths.is_empty() {
        return Err(ApiError::bad_request("请至少选择一个文件或目录"));
    }
    if req.paths.len() > 500 {
        return Err(ApiError::bad_request("单次最多批量分享 500 项"));
    }
    let mut parsed = Vec::with_capacity(req.paths.len());
    for raw in &req.paths {
        parsed.push(LogicalPath::parse(raw)?);
    }
    let resp = share_paths_impl(
        &state,
        user.0.id,
        &parsed,
        req.album_id,
        req.album_name.as_deref(),
        req.recursive.unwrap_or(true),
        req.skip_duplicate_name.unwrap_or(true),
    )
    .await?;
    Ok(Json(Envelope::ok(resp)))
}

async fn share_paths_impl(
    state: &AppState,
    uid: Uuid,
    paths: &[LogicalPath],
    album_id: Option<Uuid>,
    album_name: Option<&str>,
    recursive: bool,
    skip_duplicate_name: bool,
) -> Result<ShareBatchResp, ApiError> {
    let root = private_user_root(state, uid)?;

    // 先校验并收集候选私有文件 (按逻辑路径去重, 设单次展开上限防误选万图超时),
    // 确认路径均合法后再解析/新建相册, 避免失败留空相册。
    const MAX_EXPAND: usize = 1000;
    let mut seen_paths = HashSet::new();
    let mut candidates: Vec<(String, String, u64)> = Vec::new();
    for path in paths {
        let abs = root.resolve_existing(path)?;
        let meta = std::fs::metadata(&abs).map_err(internal_io)?;
        if meta.is_dir() {
            let refs = if path.is_root() {
                let mut all = Vec::new();
                for entry in root.list_dir(path)? {
                    let child = LogicalPath::parse(&entry.name)?;
                    if entry.is_dir {
                        if recursive {
                            all.extend(state.blobs.list_private_refs_under(uid, &child).await?);
                        }
                    } else if let Some((sha, size)) = state.blobs.get_private_ref(uid, &child).await? {
                        all.push(yukipan_store::PrivateRef {
                            path: child.to_string(),
                            sha256: sha,
                            size,
                        });
                    }
                }
                all
            } else {
                state.blobs.list_private_refs_under(uid, path).await?
            };
            for r in refs {
                if !recursive && !is_direct_child(path, &r.path) {
                    continue;
                }
                if seen_paths.insert(r.path.clone()) {
                    if candidates.len() >= MAX_EXPAND {
                        return Err(ApiError::bad_request(format!(
                            "单次最多批量分享 {MAX_EXPAND} 个文件"
                        )));
                    }
                    candidates.push((r.path, r.sha256, r.size));
                }
            }
        } else {
            let key = path.to_string();
            if seen_paths.insert(key.clone()) {
                let Some((sha256, size)) = state.blobs.get_private_ref(uid, path).await? else {
                    continue;
                };
                if candidates.len() >= MAX_EXPAND {
                    return Err(ApiError::bad_request(format!(
                        "单次最多批量分享 {MAX_EXPAND} 个文件"
                    )));
                }
                candidates.push((key, sha256, size));
            }
        }
    }

    let (target_album_id, album_created) = match album_id {
        Some(id) => (resolve_album(state, uid, Some(id)).await?, false),
        None => match album_name.map(str::trim).filter(|s| !s.is_empty()) {
            Some(name) => {
                let (album, created) = state.store.find_or_create_album(uid, name).await?;
                (album.id, created)
            }
            None => (resolve_album(state, uid, None).await?, false),
        },
    };

    let mut existing_names: HashSet<String> = state
        .store
        .list_album_orig_names(uid, target_album_id)
        .await?
        .into_iter()
        .collect();
    let max_file = state.config.quota.images_max_file;

    let mut shared = 0u64;
    let mut deduped = 0u64;
    let mut skipped_non_images = 0u64;
    let mut skipped_duplicate_names = Vec::new();
    let mut skipped_too_large = Vec::new();

    for (rel_path, sha256, size) in candidates {
        let orig_name = rel_path.rsplit('/').next().unwrap_or(&rel_path);
        let Some(ext) = image_ext(orig_name) else {
            skipped_non_images += 1;
            continue;
        };
        if size > max_file {
            skipped_too_large.push(orig_name.to_string());
            continue;
        }
        if state
            .store
            .find_image_in_album(uid, target_album_id, &sha256)
            .await?
            .is_some()
        {
            deduped += 1;
            continue;
        }
        if skip_duplicate_name && existing_names.contains(orig_name) {
            skipped_duplicate_names.push(orig_name.to_string());
            continue;
        }
        hang_image(state, uid, target_album_id, orig_name, &ext, &sha256, size).await?;
        existing_names.insert(orig_name.to_string());
        shared += 1;
    }

    let summary = state
        .store
        .get_album_summary(target_album_id)
        .await?
        .ok_or_else(|| ApiError::not_found("相册不存在"))?;
    Ok(ShareBatchResp {
        album: AlbumView {
            id: summary.id,
            name: summary.name,
            is_default: summary.is_default,
            image_count: summary.image_count,
            cover_url: album_cover_url(state, summary.cover),
        },
        album_created,
        shared,
        deduped,
        skipped_duplicate_names,
        skipped_non_images,
        skipped_too_large,
    })
}

fn private_user_root(state: &AppState, uid: Uuid) -> Result<DataRoot, ApiError> {
    let dir = state
        .blobs
        .data_root()
        .join("private")
        .join(uid.to_string());
    std::fs::create_dir_all(&dir).map_err(internal_io)?;
    Ok(DataRoot::new(dir)?)
}

fn is_direct_child(dir: &LogicalPath, full_path: &str) -> bool {
    if dir.is_root() {
        !full_path.contains('/')
    } else {
        let prefix = format!("{dir}/");
        full_path
            .strip_prefix(&prefix)
            .is_some_and(|rest| !rest.contains('/'))
    }
}

/// upload 的收编链: 先校验相册与标签 → 配额闸 → ingest → 同册判重 → 挂图 → 打标签(带回滚)。
async fn finish_image_upload(
    state: &AppState,
    uid: Uuid,
    tmp: &std::path::Path,
    orig_name: &str,
    ext: &str,
    album_id: Option<Uuid>,
    tags: Option<Vec<String>>,
    limit: u64,
) -> Result<ImageUploadResp, ApiError> {
    validate_tags(&tags)?;
    let album = resolve_album(state, uid, album_id).await?;
    let size = std::fs::metadata(tmp).map_err(internal_io)?.len();
    state.store.check_quota(uid, Space::Images, size, limit).await?;
    state.blobs.check_disk_reserve(state.config.quota.reserve)?;
    let outcome = state.blobs.ingest_blob(tmp, None).await?;

    // 同册已有同 hash: 直接回旧图, 不新建不加配额 (与 instant/share 语义一致)。
    if let Some(existing) = state
        .store
        .find_image_in_album(uid, album, &outcome.sha256)
        .await?
    {
        return Ok(ImageUploadResp {
            image: image_view(state, existing),
            deduped: true,
        });
    }

    let image = hang_image(state, uid, album, orig_name, ext, &outcome.sha256, outcome.size).await?;
    let image = apply_tags_or_rollback(state, uid, image, tags).await?;
    Ok(ImageUploadResp {
        image: image_view(state, image),
        deduped: false,
    })
}

/// 挂一张图上墙: 记账 → 公开 hardlink → 插指向, 步步带反向回滚。
async fn hang_image(
    state: &AppState,
    uid: Uuid,
    album_id: Uuid,
    orig_name: &str,
    ext: &str,
    sha256: &str,
    size: u64,
) -> Result<ImageRef, ApiError> {
    let limit = state.config.quota.images_limit;
    state
        .store
        .usage_add(uid, Space::Images, size, limit)
        .await?;
    // 公开名 server 生成: <uuid>.<ext>, 用户输入不进公开文件名。
    let public_name = format!("{}.{}", Uuid::new_v4(), ext);
    let target = public_image_path(state, &public_name);
    if let Err(e) = std::fs::hard_link(state.blobs.blob_file_path(sha256), &target) {
        rollback_usage(state, uid, size).await;
        rollback_blob(state, sha256).await;
        return Err(internal_io(e));
    }
    match state.store.insert_image(album_id, &public_name, orig_name, sha256).await {
        Ok(image) => {
            // 缩略图尽力而为: 失败 (avif/坏图) 不挡挂图, thumb_url 置空前端回退原图。
            state
                .blobs
                .generate_thumb(&state.blobs.blob_file_path(sha256), &public_name)
                .await;
            Ok(image)
        }
        Err(e) => {
            let _ = std::fs::remove_file(&target);
            rollback_usage(state, uid, size).await;
            rollback_blob(state, sha256).await;
            Err(e.into())
        }
    }
}

fn validate_tags(tags: &Option<Vec<String>>) -> Result<(), ApiError> {
    if let Some(list) = tags {
        for t in list {
            if normalize_tag_name(t).is_empty() {
                return Err(ApiError::bad_request("标签名不能为空白"));
            }
        }
    }
    Ok(())
}

/// 打标签失败时反向回滚刚挂上的图片指向、公开文件、缩略图、配额与无引用 blob。
async fn apply_tags_or_rollback(
    state: &AppState,
    uid: Uuid,
    image: ImageRef,
    tags: Option<Vec<String>>,
) -> Result<ImageRef, ApiError> {
    let Some(tags) = tags else { return Ok(image) };
    if tags.is_empty() {
        return Ok(image);
    }
    if let Err(e) = state.store.set_image_tags(uid, image.id, &tags).await {
        let _ = state.store.delete_image(uid, image.id).await;
        let _ = std::fs::remove_file(public_image_path(state, &image.public_name));
        state.blobs.remove_thumb(&image.public_name);
        rollback_usage(state, uid, image.size).await;
        rollback_blob(state, &image.sha256).await;
        return Err(e.into());
    }
    Ok(state
        .store
        .get_image(image.id)
        .await?
        .expect("刚挂的图必然存在"))
}

/// 相册入参解析: 给了就校验归属, 没给懒建默认册。
async fn resolve_album(state: &AppState, uid: Uuid, album_id: Option<Uuid>) -> Result<Uuid, ApiError> {
    match album_id {
        Some(id) => {
            if state.store.album_owned(uid, id).await? {
                Ok(id)
            } else {
                Err(ApiError::not_found("相册不存在"))
            }
        }
        None => Ok(state.store.ensure_default_album(uid).await?.id),
    }
}

fn public_image_path(state: &AppState, public_name: &str) -> std::path::PathBuf {
    state
        .blobs
        .data_root()
        .join("public/images")
        .join(public_name)
}

/// 扩展名白名单判定 (文档第 6 章): 按原名后缀小写归一。
/// html/svg 不在白名单, 天然被挡 (文档第 5 章)。
fn image_ext(name: &str) -> Option<String> {
    let ext = name.rsplit('.').next()?.to_ascii_lowercase();
    if name.rfind('.') == Some(0) || !name.contains('.') {
        return None; // 无扩展名或纯点文件 (.png 这种没名字的)
    }
    match ext.as_str() {
        "jpg" | "jpeg" | "png" | "gif" | "webp" | "avif" => Some(ext),
        _ => None,
    }
}

fn is_sha256_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

async fn rollback_usage(state: &AppState, uid: Uuid, size: u64) {
    if let Err(e) = state.store.usage_sub(uid, Space::Images, size).await {
        warn!("回滚减账失败: {e}");
    }
}

async fn rollback_blob(state: &AppState, sha256: &str) {
    if let Err(e) = state.blobs.delete_blob_if_unreferenced(sha256).await {
        warn!("回滚清 blob 失败: {e}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn direct_child_check() {
        let root = LogicalPath::root();
        assert!(is_direct_child(&root, "a.jpg"));
        assert!(!is_direct_child(&root, "sub/a.jpg"));
        let dir = LogicalPath::parse("trip/2026").unwrap();
        assert!(is_direct_child(&dir, "trip/2026/a.jpg"));
        assert!(!is_direct_child(&dir, "trip/2026/sub/a.jpg"));
        assert!(!is_direct_child(&dir, "trip/20260/a.jpg"));
    }

    #[test]
    fn image_ext_whitelist() {
        for ok in ["a.jpg", "a.JPEG", "a.png", "a.gif", "a.WEBP", "a.avif", "x.y.png"] {
            assert!(image_ext(ok).is_some(), "{ok}");
        }
        assert_eq!(image_ext("a.JPG").unwrap(), "jpg");
        // html/svg/js 与无扩展名都被挡 (文档第 5、6 章)
        for bad in ["a.html", "a.svg", "a.js", "a.txt", "noext", ".png", "a."] {
            assert!(image_ext(bad).is_none(), "{bad}");
        }
    }
}

/// 触真库全流程: `YUKIPAN_TEST_DB_URL=postgres://... cargo test -p yukipan-api -- --ignored`
#[cfg(test)]
mod db_tests {
    use axum::Router;
    use axum::body::Body;
    use axum::http::{Request, StatusCode};
    use axum::response::Response;
    use serde_json::{Value, json};
    use tempfile::TempDir;
    use tower::ServiceExt;
    use yukipan_config::Config;
    use yukipan_limit::Limiter;
    use yukipan_store::{BlobStore, Space, Store};

    use super::*;

    struct Fixture {
        _tmp: TempDir,
        app: Router,
        state: AppState,
    }

    async fn fixture(extra_config: &str) -> Fixture {
        let url = std::env::var("YUKIPAN_TEST_DB_URL").expect("缺少 YUKIPAN_TEST_DB_URL");
        let pool = yukipan_db::connect(&url).await.unwrap();
        yukipan_db::migrate(&pool).await.unwrap();
        let tmp = TempDir::new().unwrap();
        let data_root = tmp.path().join("data");
        for sub in ["blobs", "private", "public/images", "public/guest", "tmp"] {
            std::fs::create_dir_all(data_root.join(sub)).unwrap();
        }
        let config = Config::parse(&format!(
            "database_url = \"{url}\"\n[quota]\nreserve = 0\n{extra_config}"
        ))
        .unwrap();
        let state = AppState {
            store: Store::new(pool.clone()),
            blobs: BlobStore::new(pool, &data_root),
            limiter: Limiter::degraded(),
            config,
        };
        let app = crate::router(state.clone());
        Fixture {
            _tmp: tmp,
            app,
            state,
        }
    }

    async fn make_user(state: &AppState, tag: Uuid, name: &str) -> (Uuid, String) {
        let username = format!("{name}-{tag}");
        let u = state.store.create_user(&username, "pw").await.unwrap();
        (u.id, username)
    }

    async fn login(app: &Router, username: &str) -> String {
        let resp = app
            .clone()
            .oneshot(
                Request::post("/api/auth/login")
                    .header("content-type", "application/json")
                    .body(Body::from(format!(
                        r#"{{"username":"{username}","password":"pw"}}"#
                    )))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        resp.headers()
            .get("set-cookie")
            .unwrap()
            .to_str()
            .unwrap()
            .split(';')
            .next()
            .unwrap()
            .to_string()
    }

    async fn call(
        app: &Router,
        method: &str,
        uri: &str,
        cookie: Option<&str>,
        content_type: Option<&str>,
        body: Body,
    ) -> Response {
        let mut req = Request::builder().method(method).uri(uri);
        if let Some(c) = cookie {
            req = req.header("cookie", c);
        }
        if let Some(ct) = content_type {
            req = req.header("content-type", ct);
        }
        app.clone().oneshot(req.body(body).unwrap()).await.unwrap()
    }

    async fn json_body(resp: Response) -> Value {
        let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
            .await
            .unwrap();
        serde_json::from_slice(&bytes).unwrap()
    }

    async fn post_json(app: &Router, uri: &str, cookie: Option<&str>, body: Value) -> (StatusCode, Value) {
        let resp = call(
            app,
            "POST",
            uri,
            cookie,
            Some("application/json"),
            Body::from(body.to_string()),
        )
        .await;
        let status = resp.status();
        (status, json_body(resp).await)
    }

    /// multipart: file 字段在前, 可选文本字段 (album_id/tags) 在后。
    fn multipart(filename: &str, content: &[u8], extras: &[(&str, &str)]) -> (String, Vec<u8>) {
        let boundary = "TESTBOUNDARY";
        let mut body = Vec::new();
        body.extend_from_slice(
            format!(
                "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{filename}\"\r\nContent-Type: application/octet-stream\r\n\r\n"
            )
            .as_bytes(),
        );
        body.extend_from_slice(content);
        body.extend_from_slice(b"\r\n");
        for (name, value) in extras {
            body.extend_from_slice(
                format!("--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n")
                    .as_bytes(),
            );
        }
        body.extend_from_slice(format!("--{boundary}--\r\n").as_bytes());
        (format!("multipart/form-data; boundary={boundary}"), body)
    }

    /// 造一张真实 png (缩略图断言用; 文本内容喂给解码器会失败, 走 thumb 缺失回退)。
    fn make_png(w: u32, h: u32) -> Vec<u8> {
        let img = image::RgbImage::from_fn(w, h, |x, y| {
            image::Rgb([(x % 256) as u8, (y % 256) as u8, 96])
        });
        let mut buf = std::io::Cursor::new(Vec::new());
        img.write_to(&mut buf, image::ImageFormat::Png).unwrap();
        buf.into_inner()
    }

    async fn upload_image(
        app: &Router,
        cookie: &str,
        filename: &str,
        content: &[u8],
        extras: &[(&str, &str)],
    ) -> (StatusCode, Value) {
        let (ct, body) = multipart(filename, content, extras);
        let resp = call(app, "POST", "/api/images/upload", Some(cookie), Some(&ct), Body::from(body)).await;
        let status = resp.status();
        (status, json_body(resp).await)
    }

    #[tokio::test]
    #[ignore = "需要真实 PostgreSQL, 设 YUKIPAN_TEST_DB_URL 后加 --ignored 跑"]
    async fn images_full_flow() {
        let f = fixture("").await;
        let tag = Uuid::new_v4();
        let (u1, name1) = make_user(&f.state, tag, "i1").await;
        let (_u2, name2) = make_user(&f.state, tag, "i2").await;
        let c1 = login(&f.app, &name1).await;
        let c2 = login(&f.app, &name2).await;

        // 建册
        let (st, v) = post_json(&f.app, "/api/albums", Some(&c1), json!({"name": "风景"})).await;
        assert_eq!(st, StatusCode::OK, "{v}");
        let album_scenery = v["data"]["id"].as_str().unwrap().to_string();
        // 重名 → 409
        let (st, _) = post_json(&f.app, "/api/albums", Some(&c1), json!({"name": "风景"})).await;
        assert_eq!(st, StatusCode::CONFLICT);

        // 传图 (不带相册 → 懒建默认册)
        let img1 = format!("first image {tag}").into_bytes();
        let l1 = img1.len() as u64;
        let (st, v) = upload_image(&f.app, &c1, "a.JPG", &img1, &[]).await;
        assert_eq!(st, StatusCode::OK, "{v}");
        assert_eq!(v["data"]["deduped"], false);
        assert_eq!(v["data"]["album_name"], "默认相册");
        // 文本内容不是真图: 缩略图解码失败, thumb_url 置空 (前端回退原图)
        assert_eq!(v["data"]["thumb_url"], Value::Null);
        assert!(v["data"]["url"].as_str().unwrap().starts_with("/public/images/"));
        assert!(v["data"]["url"].as_str().unwrap().ends_with(".jpg"));
        let sha1 = v["data"]["sha256"].as_str().unwrap().to_string();
        let id1 = v["data"]["id"].as_str().unwrap().to_string();
        let public1 = v["data"]["url"].as_str().unwrap().trim_start_matches("/public/images/").to_string();
        // 盘上公开文件已建
        assert!(f.state.blobs.data_root().join("public/images").join(&public1).exists());

        // 公开端点无 cookie 可用。注意: 同一测试二进制里多个用例并行, 公开列表是
        // 全局的 — 按本用例的封面 url 定位默认册, 断言不依赖全局总数。
        let resp = call(&f.app, "GET", "/api/albums", None, None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let v = json_body(resp).await;
        let albums = v["data"].as_array().unwrap();
        let default_album = albums
            .iter()
            .find(|a| {
                a["is_default"] == true
                    && a["cover_url"].as_str().unwrap_or("").ends_with(&public1)
            })
            .unwrap();
        assert_eq!(default_album["image_count"], 1);
        let default_album_id = default_album["id"].as_str().unwrap().to_string();
        // 公开视图不泄露 user_id
        assert!(default_album.get("user_id").is_none());

        // 按相册筛 (用户隔离, 不受并行用例干扰)
        let resp = call(&f.app, "GET", &format!("/api/images/list?album_id={default_album_id}"), None, None, Body::empty()).await;
        let v = json_body(resp).await;
        assert_eq!(v["data"]["total"], 1);
        assert_eq!(v["data"]["items"][0]["orig_name"], "a.JPG");
        let resp = call(&f.app, "GET", &format!("/api/images/list?album_id={album_scenery}"), None, None, Body::empty()).await;
        let v = json_body(resp).await;
        assert_eq!(v["data"]["total"], 0);
        // per_page 上限 100
        let resp = call(&f.app, "GET", "/api/images/list?per_page=500", None, None, Body::empty()).await;
        let v = json_body(resp).await;
        assert_eq!(v["data"]["per_page"], 100);

        // 同 hash 重传: 回旧图, 不加配额
        let (st, v) = upload_image(&f.app, &c1, "b.png", &img1, &[]).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["data"]["deduped"], true);
        assert_eq!(v["data"]["id"], id1);
        assert_eq!(f.state.store.usage_get(u1, Space::Images).await.unwrap(), l1);

        // 秒传换册再挂: 新指向, 配额加一份
        let (st, v) = post_json(&f.app, "/api/images/instant", Some(&c1), json!({
            "name": "c.png", "sha256": sha1, "size": l1, "album_id": album_scenery
        })).await;
        assert_eq!(st, StatusCode::OK, "{v}");
        assert_eq!(v["data"]["deduped"], false);
        assert_eq!(v["data"]["album_id"].as_str().unwrap(), album_scenery);
        let id2 = v["data"]["id"].as_str().unwrap().to_string();
        assert_eq!(f.state.store.usage_get(u1, Space::Images).await.unwrap(), 2 * l1);
        // 同册再秒传: 回旧图不加配额
        let (st, v) = post_json(&f.app, "/api/images/instant", Some(&c1), json!({
            "name": "c.png", "sha256": sha1, "size": l1, "album_id": album_scenery
        })).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["data"]["deduped"], true);
        assert_eq!(v["data"]["id"], id2);
        assert_eq!(f.state.store.usage_get(u1, Space::Images).await.unwrap(), 2 * l1);

        // 秒传防猜: 瞎编 hash 404 / 别的用户没指向 404 / 大小不符 400 / 非图扩展名 400。
        // 大小校验只发生在「挂新指向」路径, 所以用空册 (默认册/风景册已有同 hash, 会直接回旧图)。
        let (st, v) = post_json(&f.app, "/api/albums", Some(&c1), json!({"name": "校验"})).await;
        assert_eq!(st, StatusCode::OK);
        let album_check = v["data"]["id"].as_str().unwrap().to_string();
        let bogus = "0".repeat(64);
        for (cookie, body, expect) in [
            (&c1, json!({"name": "x.png", "sha256": bogus, "size": l1}), StatusCode::NOT_FOUND),
            (&c2, json!({"name": "x.png", "sha256": sha1, "size": l1}), StatusCode::NOT_FOUND),
            (&c1, json!({"name": "x.png", "sha256": sha1, "size": 999, "album_id": album_check}), StatusCode::BAD_REQUEST),
            (&c1, json!({"name": "x.svg", "sha256": sha1, "size": l1}), StatusCode::BAD_REQUEST),
        ] {
            let (st, _) = post_json(&f.app, "/api/images/instant", Some(cookie), body).await;
            assert_eq!(st, expect);
        }

        // 非白名单扩展名上传 → 400
        let (st, _) = upload_image(&f.app, &c1, "evil.svg", b"<svg></svg>", &[]).await;
        assert_eq!(st, StatusCode::BAD_REQUEST);

        // 打标签 (规范化去重) → 公开 tags → 按标签筛
        let (st, v) = post_json(&f.app, "/api/images/tags", Some(&c1), json!({
            "id": id1, "tags": ["风景", "  旅行  2024 ", "风景"]
        })).await;
        assert_eq!(st, StatusCode::OK, "{v}");
        assert_eq!(v["data"], json!(["风景", "旅行 2024"]));
        let resp = call(&f.app, "GET", "/api/tags", None, None, Body::empty()).await;
        let v = json_body(resp).await;
        let tags = v["data"].as_array().unwrap();
        assert!(tags.iter().any(|t| t["name"] == "风景" && t["count"].as_u64().unwrap() >= 1));
        // 标签筛选是全局的 (单用户应用), 历史 run 残留图也会命中 — 断言包含本图即可
        let resp = call(&f.app, "GET", "/api/images/list?tag=%E9%A3%8E%E6%99%AF", None, None, Body::empty()).await;
        let v = json_body(resp).await;
        assert!(v["data"]["items"].as_array().unwrap().iter().any(|i| i["id"] == id1));
        // 折叠空白后的规范化名也能筛中
        let resp = call(&f.app, "GET", "/api/images/list?tag=%E6%97%85%E8%A1%8C%20%20%202024", None, None, Body::empty()).await;
        let v = json_body(resp).await;
        assert!(v["data"]["items"].as_array().unwrap().iter().any(|i| i["id"] == id1));

        // 私有区传图再分享到图床
        let img2 = format!("private photo {tag}").into_bytes();
        let l2 = img2.len() as u64;
        let (ct, body) = multipart("photo.png", &img2, &[]);
        let resp = call(&f.app, "POST", "/api/fs/upload?path=", Some(&c1), Some(&ct), Body::from(body)).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let (st, v) = post_json(&f.app, "/api/images/share", Some(&c1), json!({"path": "photo.png"})).await;
        assert_eq!(st, StatusCode::OK, "{v}");
        assert_eq!(v["data"]["deduped"], false);
        let id3 = v["data"]["id"].as_str().unwrap().to_string();
        let sha2 = v["data"]["sha256"].as_str().unwrap().to_string();
        // 同册重复分享 → 回旧图
        let (st, v) = post_json(&f.app, "/api/images/share", Some(&c1), json!({"path": "photo.png"})).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["data"]["deduped"], true);
        assert_eq!(v["data"]["id"], id3);
        // 分享不存在的路径 → 404; 非图 → 400
        let (st, _) = post_json(&f.app, "/api/images/share", Some(&c1), json!({"path": "missing.png"})).await;
        assert_eq!(st, StatusCode::NOT_FOUND);
        let (ct, body) = multipart("note.txt", format!("text {tag}").as_bytes(), &[]);
        let resp = call(&f.app, "POST", "/api/fs/upload?path=", Some(&c1), Some(&ct), Body::from(body)).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let (st, _) = post_json(&f.app, "/api/images/share", Some(&c1), json!({"path": "note.txt"})).await;
        assert_eq!(st, StatusCode::BAD_REQUEST);

        // 账本: C1 两条图床指向 + C2 一条 = 2*l1 + l2
        assert_eq!(f.state.store.usage_get(u1, Space::Images).await.unwrap(), 2 * l1 + l2);

        // 默认册删除 → 400; 非空册 (风景有 instant 图) → 409
        let (st, _) = post_json(&f.app, "/api/albums/delete", Some(&c1), json!({"id": default_album_id})).await;
        assert_eq!(st, StatusCode::BAD_REQUEST);
        let (st, _) = post_json(&f.app, "/api/albums/delete", Some(&c1), json!({"id": album_scenery})).await;
        assert_eq!(st, StatusCode::CONFLICT);

        // 删图: 先删默认册那张 C1 → blob C1 还在 (风景册还有指向), 公开文件没了
        let (st, _) = post_json(&f.app, "/api/images/delete", Some(&c1), json!({"id": id1})).await;
        assert_eq!(st, StatusCode::OK);
        assert!(f.state.blobs.blob_file_path(&sha1).exists());
        assert!(!f.state.blobs.data_root().join("public/images").join(&public1).exists());
        assert_eq!(f.state.store.usage_get(u1, Space::Images).await.unwrap(), l1 + l2);
        // 再删风景册那张 → C1 引用归 0, blob 消失
        let (st, _) = post_json(&f.app, "/api/images/delete", Some(&c1), json!({"id": id2})).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(f.state.blobs.blob_ref_count(&sha1).await.unwrap(), 0);
        assert!(!f.state.blobs.blob_file_path(&sha1).exists());
        // 空册可删
        let (st, _) = post_json(&f.app, "/api/albums/delete", Some(&c1), json!({"id": album_scenery})).await;
        assert_eq!(st, StatusCode::OK);

        // 删分享图 → blob C2 因私有指向还在而保留
        let (st, _) = post_json(&f.app, "/api/images/delete", Some(&c1), json!({"id": id3})).await;
        assert_eq!(st, StatusCode::OK);
        assert!(f.state.blobs.blob_file_path(&sha2).exists());
        assert_eq!(f.state.store.usage_get(u1, Space::Images).await.unwrap(), 0);
        // 收尾: 删私有文件 → C2 引用归 0 消失
        let (st, _) = post_json(&f.app, "/api/fs/delete", Some(&c1), json!({"path": "photo.png", "recursive": false})).await;
        assert_eq!(st, StatusCode::OK);
        assert!(!f.state.blobs.blob_file_path(&sha2).exists());

        // 缩略图: 真 png 上传 → 生成 640 长边 webp, list 带 thumb_url, 删除连带清
        let png = make_png(1000, 500);
        let (st, v) = upload_image(&f.app, &c1, "real.png", &png, &[]).await;
        assert_eq!(st, StatusCode::OK, "{v}");
        let thumb_url = v["data"]["thumb_url"].as_str().unwrap().to_string();
        assert!(thumb_url.starts_with("/public/thumbs/") && thumb_url.ends_with(".webp"));
        let real_id = v["data"]["id"].as_str().unwrap().to_string();
        let real_public = v["data"]["url"].as_str().unwrap().trim_start_matches("/public/images/").to_string();
        let thumb_path = f.state.blobs.data_root().join("public/thumbs")
            .join(thumb_url.trim_start_matches("/public/thumbs/"));
        assert!(thumb_path.exists());
        // 长边缩到 640
        let decoded = image::open(&thumb_path).unwrap();
        assert_eq!((decoded.width(), decoded.height()), (640, 320));
        // list 里同一张图带 thumb_url
        let resp = call(&f.app, "GET", "/api/images/list", None, None, Body::empty()).await;
        let v = json_body(resp).await;
        let item = v["data"]["items"].as_array().unwrap().iter().find(|i| i["id"] == real_id).unwrap();
        assert_eq!(item["thumb_url"].as_str().unwrap(), thumb_url);
        // 删除指向 → 缩略图连带消失
        let (st, _) = post_json(&f.app, "/api/images/delete", Some(&c1), json!({"id": real_id})).await;
        assert_eq!(st, StatusCode::OK);
        assert!(!thumb_path.exists());
        let _ = real_public;
    }

    #[tokio::test]
    #[ignore = "需要真实 PostgreSQL, 设 YUKIPAN_TEST_DB_URL 后加 --ignored 跑"]
    async fn images_size_and_quota_gates() {
        let f = fixture("images_max_file = 1024\nimages_limit = 1000").await;
        let tag = Uuid::new_v4();
        let (_u, name) = make_user(&f.state, tag, "iq").await;
        let c = login(&f.app, &name).await;

        // 单文件超 1KB: 流式截断 → 413
        let big = vec![b'x'; 2000];
        let (st, _) = upload_image(&f.app, &c, "big.png", &big, &[]).await;
        assert_eq!(st, StatusCode::PAYLOAD_TOO_LARGE);

        // 900B 过闸; 再来一张 900B 顶爆 1000B 引用配额 → 413
        let a = tag.to_string().repeat(30).into_bytes();
        let (st, v) = upload_image(&f.app, &c, "a.png", &a[..900], &[]).await;
        assert_eq!(st, StatusCode::OK, "{v}");
        let b = format!("b{tag}").repeat(30).into_bytes();
        let (st, _) = upload_image(&f.app, &c, "b.png", &b[..900], &[]).await;
        assert_eq!(st, StatusCode::PAYLOAD_TOO_LARGE);
    }
}
