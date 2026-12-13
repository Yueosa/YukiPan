//! 私有存储接口 (文档第 7 章): 8 个端点, 全部要登录。
//!
//! 组合两层底座: fs 目录树 (唯一真源是磁盘, 目录以文件系统为准) +
//! store 指向/账本 (private_refs 落盘指向, usage 按引用计账)。
//! 防护 (文档第 5 章): 所有 path 过 LogicalPath, 响应不含真实磁盘路径,
//! 上传流式落 tmp 不整读内存。

use std::collections::HashSet;
use std::path::PathBuf;

use axum::Json;
use axum::body::Body;
use axum::extract::{Multipart, Query, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::Response;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;
use yukipan_fs::{DataRoot, LogicalPath};
use yukipan_store::Space;

use crate::auth::AuthUser;
use crate::util::{TempFileGuard, content_length, internal_io, sanitize_orig_name, stream_to_tmp};
use crate::zip_stream::{ZipEntrySpec, dedup_archive_path, stream_zip_response};
use tracing::{error, warn};
use crate::error::ApiError;
use crate::wire::Envelope;
use crate::AppState;

/// `GET /api/fs/list` 出参条目。
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct FsEntry {
    pub name: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified: Option<DateTime<Utc>>,
}

/// 上传/秒传出参 (文档第 7 章: 逻辑路径、大小、hash、是否秒传)。
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct UploadResp {
    pub path: String,
    pub size: u64,
    pub sha256: String,
    pub deduped: bool,
}

#[derive(Debug, Deserialize)]
pub struct ListQuery {
    path: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct MkdirReq {
    path: String,
    /// false (默认): 目录或同名文件已存在报 409; true: 幂等递归建目录 (供文件夹批量上传用)。
    exist_ok: Option<bool>,
}

#[derive(Debug, Deserialize)]
pub struct MoveReq {
    from: String,
    to: String,
}

#[derive(Debug, Deserialize)]
pub struct DeleteReq {
    path: String,
    recursive: Option<bool>,
}

#[derive(Debug, Deserialize)]
pub struct UploadQuery {
    /// 目标目录 (文件名取 multipart 里的 file_name)。
    path: Option<String>,
    sha256: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct InstantReq {
    /// 目标目录。
    path: String,
    /// 文件名 (单分量)。
    name: String,
    sha256: String,
    size: u64,
}

#[derive(Debug, Deserialize)]
pub struct FileQuery {
    path: Option<String>,
    /// dev 环境 (vite 无 nginx): 带 `?direct=1` 时后端直接流式回文件,
    /// 不回 X-Accel-Redirect。生产 nginx 出文件, 前端不带此参数。
    direct: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct SearchQuery {
    q: String,
    path: Option<String>,
    limit: Option<i64>,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct SearchHit {
    pub path: String,
    pub name: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified: Option<DateTime<Utc>>,
}

#[derive(Debug, Deserialize)]
pub struct CopyReq {
    from: String,
    to: String,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct CopyResp {
    pub copied_files: u64,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct GalleryShareRef {
    pub id: Uuid,
    pub album_id: Uuid,
    pub album_name: String,
    pub orig_name: String,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct GuestShareRef {
    pub id: Uuid,
    pub url: String,
    pub orig_name: String,
    pub key_code: Option<String>,
    pub key_note: Option<String>,
    pub expires_at: DateTime<Utc>,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct FsInfoResp {
    pub path: String,
    pub name: String,
    pub is_dir: bool,
    pub size: u64,
    pub file_count: u64,
    pub dir_count: u64,
    pub modified: Option<DateTime<Utc>>,
    pub sha256: Option<String>,
    pub gallery_shares: Vec<GalleryShareRef>,
    pub guest_shares: Vec<GuestShareRef>,
}

#[derive(Debug, Deserialize)]
pub struct ZipReq {
    paths: Vec<String>,
    name: Option<String>,
}

/// `GET /api/fs/list?path=` — 不递归, 目录在前。
pub async fn list(
    user: AuthUser,
    State(state): State<AppState>,
    Query(q): Query<ListQuery>,
) -> Result<Json<Envelope<Vec<FsEntry>>>, ApiError> {
    let path = parse_path(q.path.as_deref())?;
    let root = user_root(&state, user.0.id)?;
    let entries = root
        .list_dir(&path)?
        .into_iter()
        .map(|e| FsEntry {
            name: e.name,
            is_dir: e.is_dir,
            size: e.size,
            modified: e.modified.map(DateTime::from),
        })
        .collect();
    Ok(Json(Envelope::ok(entries)))
}

/// `POST /api/fs/mkdir` `{ path, exist_ok? }` — 默认严格建目录 (已存在报 409),
/// 传 `exist_ok: true` 时幂等按层创建。
pub async fn mkdir(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<MkdirReq>,
) -> Result<Json<Envelope<()>>, ApiError> {
    let path = LogicalPath::parse(&req.path)?;
    let root = user_root(&state, user.0.id)?;
    if req.exist_ok.unwrap_or(false) {
        root.create_dir_all(&path)?;
    } else {
        root.create_dir_strict(&path)?;
    }
    state.events.emit("files", "mkdir");
    Ok(Json(Envelope::ok(())))
}

/// `POST /api/fs/move` `{ from, to }` — to 含新名字, 中间目录不代建。
///
/// 先动盘上 (真源), 再把指向路径同步过去: from 是文件改一行, 是目录
/// 其下所有指向按前缀平移 (store::rename_private_refs)。若指向同步失败,
/// 盘上已移动完成, 报错并留日志 — 盘上是真源, 指向可对账重建。
pub async fn move_entry(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<MoveReq>,
) -> Result<Json<Envelope<()>>, ApiError> {
    let from = LogicalPath::parse(&req.from)?;
    let to = LogicalPath::parse(&req.to)?;
    user_root(&state, user.0.id)?.move_entry(&from, &to)?;
    state
        .blobs
        .rename_private_refs(user.0.id, &from, &to)
        .await?;
    state.events.emit("files", "move");
    Ok(Json(Envelope::ok(())))
}

/// `POST /api/fs/delete` `{ path, recursive }` — 文件与目录统一走前缀语义:
/// 先删盘上 (真源), 再删指向、减账、引用计数归 0 的 blob 一并清掉 (文档第 6 章)。
///
/// 收尾步骤失败 (账本/指向/blob) 只记日志不回滚盘上删除 — 盘上是用户看到的真相,
/// 残留指向会让 blob 多活一会, 由后续 TTL 清扫兜底。
pub async fn delete(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<DeleteReq>,
) -> Result<Json<Envelope<()>>, ApiError> {
    let path = LogicalPath::parse(&req.path)?;
    let recursive = req.recursive.unwrap_or(false);
    let uid = user.0.id;
    user_root(&state, uid)?.remove_entry(&path, recursive)?;
    // 原子删除并返回真实被删行的 (sha256, size), 消除删前快照竞态。
    let refs = state
        .blobs
        .delete_private_refs_under_returning(uid, &path)
        .await?;
    let total: u64 = refs.iter().map(|r| r.size).sum();
    if total > 0
        && let Err(e) = state.store.usage_sub(uid, Space::Private, total).await
    {
        warn!("删除后减账失败 (账本可能漂移): {e}");
    }
    let mut hashes: Vec<&str> = refs.iter().map(|r| r.sha256.as_str()).collect();
    hashes.sort_unstable();
    hashes.dedup();
    for sha in hashes {
        if let Err(e) = state.blobs.delete_blob_if_unreferenced(sha).await {
            warn!("删除后清理 blob 失败 ({sha}): {e}");
        }
    }
    state.events.emit("files", "delete");
    state.events.emit("quota", "delete");
    Ok(Json(Envelope::ok(())))
}

/// `POST /api/fs/upload?path=&sha256=` — multipart `file` 流式收, 先落 tmp 再收编。
///
/// 顺序: Content-Length 预检 → 流式落 tmp → 两道配额闸 (引用配额 + 磁盘余量,
/// 文档第 6 章) → ingest (算 hash/去重) → 记账 → 建 hardlink → 写指向。
/// 任一步失败都回滚已做的部分, tmp 由 ingest 负责清 (成功失败都清)。
/// 目标已存在按 409 拒绝 — 文档未明说覆盖语义, 选不覆盖 (防误删已有文件)。
pub async fn upload(
    user: AuthUser,
    State(state): State<AppState>,
    Query(q): Query<UploadQuery>,
    headers: HeaderMap,
    mut mp: Multipart,
) -> Result<Json<Envelope<UploadResp>>, ApiError> {
    let dir = parse_path(q.path.as_deref())?;
    let uid = user.0.id;
    let limit = state.config.quota.private_limit;

    // 有 Content-Length 就先挡一刀, 不必收完才发现超限。
    if let Some(len) = content_length(&headers) {
        state.store.check_quota(uid, Space::Private, len, limit).await?;
    }
    state
        .blobs
        .check_disk_reserve(state.config.quota.reserve)?;

    // 流式落 tmp (文档第 2 章: 上传不要把整文件读进后端内存); RAII 守卫确保任意路径/断连自动清理。
    let tmp_dir = state.blobs.data_root().join("tmp");
    std::fs::create_dir_all(&tmp_dir).map_err(internal_io)?;
    let mut tmp_guard = TempFileGuard::new(tmp_dir.join(Uuid::new_v4().to_string()));
    let Some(filename) = stream_to_tmp(&mut mp, tmp_guard.path(), None).await? else {
        return Err(ApiError::bad_request("multipart 缺少 file 字段"));
    };
    let clean_name = sanitize_orig_name(&filename);
    let logical = join_logical(&dir, &clean_name)?;

    let resp = finish_upload(
        &state,
        uid,
        &tmp_guard.path().to_path_buf(),
        &logical,
        q.sha256.as_deref(),
        limit,
    )
    .await?;
    tmp_guard.disarm();
    state.events.emit("files", "upload");
    state.events.emit("quota", "upload");
    Ok(Json(Envelope::ok(resp)))
}

/// `POST /api/fs/instant` `{ path, name, sha256, size }` — 秒传 (文档第 6 章):
/// 仅当库里有此 hash 且该用户已持有至少一条指向该 hash 的私有指向才放行
/// (只知道 hash 不能秒传, 防猜到私有文件 hash 挂出来)。
/// 「不存在」与「不让你传」回同一个 404, 不区分, 免得变成探测口。
pub async fn instant(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<InstantReq>,
) -> Result<Json<Envelope<UploadResp>>, ApiError> {
    let uid = user.0.id;
    let sha = req.sha256.to_ascii_lowercase();
    if !is_sha256_hex(&sha) {
        return Err(ApiError::bad_request("sha256 不合法"));
    }
    let dir = LogicalPath::parse(&req.path)?;
    let logical = join_logical(&dir, &req.name)?;

    let actual = state.blobs.blob_size(&sha).await?;
    let owned = state.blobs.user_has_private_ref(uid, &sha).await?;
    let (Some(actual), true) = (actual, owned) else {
        return Err(ApiError::not_found("内容不存在或不可秒传"));
    };
    if req.size != actual {
        return Err(ApiError::bad_request("声明大小与内容不符"));
    }

    let root = user_root(&state, uid)?;
    let limit = state.config.quota.private_limit;
    state.store.check_quota(uid, Space::Private, actual, limit).await?;
    // 秒传不写新字节但仍走引用配额 (文档第 6 章)。
    state
        .store
        .usage_add(uid, Space::Private, actual, limit)
        .await?;

    if let Err(e) = root.link_file(&logical, &state.blobs.blob_file_path(&sha)) {
        rollback_usage(&state, uid, actual).await;
        return Err(e.into());
    }
    if let Err(e) = state.blobs.add_private_ref(uid, &logical, &sha).await {
        let _ = root.remove_entry(&logical, false);
        rollback_usage(&state, uid, actual).await;
        return Err(e.into());
    }
    state.events.emit("files", "instant");
    state.events.emit("quota", "instant");
    Ok(Json(Envelope::ok(UploadResp {
        path: logical.to_string(),
        size: actual,
        sha256: sha,
        deduped: true,
    })))
}

/// `GET /api/fs/download?path=` — 鉴权后内部重定向, 附件下载 (文档第 7 章)。
/// `?direct=1` (仅 dev): 后端直接流式回文件体 (支持 HTTP Range)。
pub async fn download(
    user: AuthUser,
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<FileQuery>,
) -> Result<Response, ApiError> {
    serve_file(&state, user.0.id, q.path.as_deref(), false, is_direct(&q), &headers).await
}

/// `GET /api/fs/preview?path=` — 页内预览。Content-Type 按扩展名安全映射:
/// 图片/视频/pdf 给真类型, 其余 (含 html/svg/js) 一律 text/plain + nosniff,
/// 浏览器只当文本看, 不当页面执行 (文档第 5 章)。`?direct=1` 支持 HTTP Range 拖动播放。
pub async fn preview(
    user: AuthUser,
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<FileQuery>,
) -> Result<Response, ApiError> {
    serve_file(&state, user.0.id, q.path.as_deref(), true, is_direct(&q), &headers).await
}

/// `GET /api/fs/thumb?path=` — 私有图片轻量缩略图 (400px webp, 按 sha256 缓存共享)。
/// 供 Web/App 文件列表与卡片网格秒开缩略图, 缩略图不可生成时返回 404 由前端回退图标，
/// 不再经 Rust 回退直出数 MB 原图。
pub async fn thumb(
    user: AuthUser,
    State(state): State<AppState>,
    Query(q): Query<FileQuery>,
) -> Result<Response, ApiError> {
    let path = parse_path(q.path.as_deref())?;
    if path.is_root() {
        return Err(ApiError::bad_request("缺少文件路径"));
    }
    let uid = user.0.id;
    let Some((sha256, _)) = state.blobs.get_private_ref(uid, &path).await? else {
        return Err(ApiError::not_found("文件不存在"));
    };
    let Some(thumb_path) = state.blobs.ensure_private_thumb(&sha256).await else {
        return Err(ApiError::not_found("该文件不支持缩略图"));
    };
    let meta = std::fs::metadata(&thumb_path).map_err(internal_io)?;
    let body = direct_body_range(&thumb_path, 0, meta.len()).await?;
    Ok(Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "image/webp")
        .header(header::CONTENT_LENGTH, meta.len())
        .header(header::CACHE_CONTROL, "private, max-age=86400")
        .header("X-Content-Type-Options", "nosniff")
        .body(body)
        .expect("响应构造失败"))
}

/// `GET /api/fs/search?q=&path=` — 递归搜索私有文件与子目录（可选限定目录范围）。
pub async fn search(
    user: AuthUser,
    State(state): State<AppState>,
    Query(q): Query<SearchQuery>,
) -> Result<Json<Envelope<Vec<SearchHit>>>, ApiError> {
    let needle = q.q.trim();
    if needle.is_empty() {
        return Ok(Json(Envelope::ok(Vec::new())));
    }
    let uid = user.0.id;
    let base = parse_path(q.path.as_deref())?;
    let root = user_root(&state, uid)?;
    let limit = q.limit.unwrap_or(100).clamp(1, 200);
    let prefix_opt = if base.is_root() {
        None
    } else {
        Some(base.as_str())
    };

    // 1. 搜索目录名 (磁盘真源，上限 50 条防深树耗时)
    let mut hits: Vec<SearchHit> = Vec::new();
    let needle_lower = needle.to_lowercase();
    if let Ok(abs_base) = root.resolve_existing(&base) {
        let mut dir_hits = Vec::new();
        collect_matching_dirs(&abs_base, base.as_str(), &needle_lower, &mut dir_hits, 50, 0);
        hits.extend(dir_hits);
    }

    // 2. 搜索文件 (private_refs 索引)
    let refs = state
        .blobs
        .search_private_refs(uid, prefix_opt, needle, limit)
        .await?;
    for r in refs {
        let name = r.path.rsplit('/').next().unwrap_or(&r.path).to_string();
        let modified = LogicalPath::parse(&r.path)
            .ok()
            .and_then(|lp| root.resolve_existing(&lp).ok())
            .and_then(|abs| std::fs::metadata(abs).ok())
            .and_then(|m| m.modified().ok())
            .map(DateTime::from);
        hits.push(SearchHit {
            path: r.path,
            name,
            is_dir: false,
            size: r.size,
            modified,
        });
    }
    Ok(Json(Envelope::ok(hits)))
}

fn collect_matching_dirs(
    abs_dir: &std::path::Path,
    logical_prefix: &str,
    needle_lower: &str,
    out: &mut Vec<SearchHit>,
    cap: usize,
    depth: usize,
) {
    if out.len() >= cap || depth > 16 {
        return;
    }
    let Ok(rd) = std::fs::read_dir(abs_dir) else {
        return;
    };
    for entry in rd.flatten() {
        if out.len() >= cap {
            break;
        }
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if !ft.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        let child_logical = if logical_prefix.is_empty() {
            name.clone()
        } else {
            format!("{logical_prefix}/{name}")
        };
        if name.to_lowercase().contains(needle_lower) {
            let modified = entry
                .metadata()
                .ok()
                .and_then(|m| m.modified().ok())
                .map(DateTime::from);
            out.push(SearchHit {
                path: child_logical.clone(),
                name,
                is_dir: true,
                size: 0,
                modified,
            });
        }
        collect_matching_dirs(&entry.path(), &child_logical, needle_lower, out, cap, depth + 1);
    }
}

/// `POST /api/fs/copy` `{ from, to }` — 零字节 hardlink 复制文件或递归目录（记引用配额）。
pub async fn copy_entry(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<CopyReq>,
) -> Result<Json<Envelope<CopyResp>>, ApiError> {
    let uid = user.0.id;
    let from = LogicalPath::parse(&req.from)?;
    let to = LogicalPath::parse(&req.to)?;
    if from.is_root() || to.is_root() {
        return Err(ApiError::bad_request("不能复制根目录"));
    }
    if from == to {
        return Err(ApiError::conflict("目标路径与源路径相同"));
    }
    let root = user_root(&state, uid)?;
    let abs_from = root.resolve_existing(&from)?;
    let meta = std::fs::metadata(&abs_from).map_err(internal_io)?;
    let limit = state.config.quota.private_limit;

    if !meta.is_dir() {
        let Some((sha256, size)) = state.blobs.get_private_ref(uid, &from).await? else {
            return Err(ApiError::not_found("源文件不存在"));
        };
        state.store.check_quota(uid, Space::Private, size, limit).await?;
        state
            .store
            .usage_add(uid, Space::Private, size, limit)
            .await?;
        if let Err(e) = root.link_file(&to, &state.blobs.blob_file_path(&sha256)) {
            rollback_usage(&state, uid, size).await;
            return Err(e.into());
        }
        if let Err(e) = state.blobs.add_private_ref(uid, &to, &sha256).await {
            let _ = root.remove_entry(&to, false);
            rollback_usage(&state, uid, size).await;
            return Err(e.into());
        }
        state.events.emit("files", "copy");
        state.events.emit("quota", "copy");
        return Ok(Json(Envelope::ok(CopyResp { copied_files: 1 })));
    }

    // 防止把目录复制到自己内部
    let from_prefix = format!("{from}/");
    if to.as_str().starts_with(&from_prefix) {
        return Err(ApiError::bad_request("不能将目录复制到自身内部"));
    }

    let refs = state.blobs.list_private_refs_under(uid, &from).await?;
    let total_size: u64 = refs.iter().map(|r| r.size).sum();
    if total_size > 0 {
        state
            .store
            .check_quota(uid, Space::Private, total_size, limit)
            .await?;
    }

    // 目标目录严格新建 (已存在报 409)
    root.create_dir_strict(&to)?;

    // 补建空子目录结构
    let mut subdirs = Vec::new();
    collect_relative_subdirs(&abs_from, "", &mut subdirs, 0);
    for rel in subdirs {
        let dst = LogicalPath::parse(&format!("{to}/{rel}"))?;
        let _ = root.create_dir_all(&dst);
    }

    let mut copied = 0u64;
    for r in refs {
        let Some(rel) = r.path.strip_prefix(&from_prefix) else {
            continue;
        };
        let dst = LogicalPath::parse(&format!("{to}/{rel}"))?;
        if let Some(parent_str) = dst.as_str().rsplit_once('/').map(|(p, _)| p) {
            let parent_lp = LogicalPath::parse(parent_str)?;
            root.create_dir_all(&parent_lp)?;
        }
        state
            .store
            .usage_add(uid, Space::Private, r.size, limit)
            .await?;
        if let Err(e) = root.link_file(&dst, &state.blobs.blob_file_path(&r.sha256)) {
            rollback_usage(&state, uid, r.size).await;
            return Err(e.into());
        }
        if let Err(e) = state.blobs.add_private_ref(uid, &dst, &r.sha256).await {
            let _ = root.remove_entry(&dst, false);
            rollback_usage(&state, uid, r.size).await;
            return Err(e.into());
        }
        copied += 1;
    }
    state.events.emit("files", "copy");
    if copied > 0 {
        state.events.emit("quota", "copy");
    }
    Ok(Json(Envelope::ok(CopyResp {
        copied_files: copied,
    })))
}

fn collect_relative_subdirs(
    abs: &std::path::Path,
    rel: &str,
    out: &mut Vec<String>,
    depth: usize,
) {
    if depth > 24 {
        return;
    }
    let Ok(rd) = std::fs::read_dir(abs) else {
        return;
    };
    for entry in rd.flatten() {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if !ft.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        let next = if rel.is_empty() {
            name
        } else {
            format!("{rel}/{name}")
        };
        out.push(next.clone());
        collect_relative_subdirs(&entry.path(), &next, out, depth + 1);
    }
}

/// `GET /api/fs/info?path=` — 返回文件/目录详细属性（SHA-256、目录递归统计、图床/访客已分享反查）。
pub async fn info(
    user: AuthUser,
    State(state): State<AppState>,
    Query(q): Query<ListQuery>,
) -> Result<Json<Envelope<FsInfoResp>>, ApiError> {
    let uid = user.0.id;
    let path = parse_path(q.path.as_deref())?;
    let root = user_root(&state, uid)?;
    let abs = root.resolve_existing(&path)?;
    let meta = std::fs::metadata(&abs).map_err(internal_io)?;
    let modified = meta.modified().ok().map(DateTime::from);
    let name = if path.is_root() {
        "/".to_string()
    } else {
        path.file_name().unwrap_or("").to_string()
    };

    if meta.is_dir() {
        let mut size = 0u64;
        let mut file_count = 0u64;
        let mut dir_count = 0u64;
        walk_dir_stats(&abs, &mut size, &mut file_count, &mut dir_count, 0);
        return Ok(Json(Envelope::ok(FsInfoResp {
            path: path.to_string(),
            name,
            is_dir: true,
            size,
            file_count,
            dir_count,
            modified,
            sha256: None,
            gallery_shares: Vec::new(),
            guest_shares: Vec::new(),
        })));
    }

    let (sha256, size) = match state.blobs.get_private_ref(uid, &path).await? {
        Some((sha, sz)) => (Some(sha), sz),
        None => (None, meta.len()),
    };
    let (gallery_shares, guest_shares) = if let Some(ref sha) = sha256 {
        let gal = state
            .store
            .find_image_refs_by_sha256(uid, sha)
            .await?
            .into_iter()
            .map(|(id, album_id, album_name, orig_name)| GalleryShareRef {
                id,
                album_id,
                album_name,
                orig_name,
            })
            .collect();
        let gst = state
            .blobs
            .find_guest_refs_by_sha256(sha)
            .await?
            .into_iter()
            .map(|g| GuestShareRef {
                id: g.id,
                url: format!("/public/guest/{}", g.public_name),
                orig_name: g.orig_name,
                key_code: g.key_code,
                key_note: g.key_note,
                expires_at: g.expires_at,
            })
            .collect();
        (gal, gst)
    } else {
        (Vec::new(), Vec::new())
    };

    Ok(Json(Envelope::ok(FsInfoResp {
        path: path.to_string(),
        name,
        is_dir: false,
        size,
        file_count: 1,
        dir_count: 0,
        modified,
        sha256,
        gallery_shares,
        guest_shares,
    })))
}

fn walk_dir_stats(
    abs: &std::path::Path,
    size: &mut u64,
    files: &mut u64,
    dirs: &mut u64,
    depth: usize,
) {
    if depth > 24 || (*files + *dirs) >= 20_000 {
        return;
    }
    let Ok(rd) = std::fs::read_dir(abs) else {
        return;
    };
    for entry in rd.flatten() {
        if (*files + *dirs) >= 20_000 {
            break;
        }
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        if meta.is_dir() {
            *dirs += 1;
            walk_dir_stats(&entry.path(), size, files, dirs, depth + 1);
        } else if meta.is_file() {
            *files += 1;
            *size = size.saturating_add(meta.len());
        }
    }
}

/// `POST /api/fs/zip` `{ paths, name? }` — 流式打包下载选中的私有文件/目录为 ZIP。
pub async fn download_zip(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<ZipReq>,
) -> Result<Response, ApiError> {
    if req.paths.is_empty() {
        return Err(ApiError::bad_request("请至少选择一个文件或目录"));
    }
    if req.paths.len() > 500 {
        return Err(ApiError::bad_request("单次最多选择 500 项打包"));
    }
    const MAX_ZIP_FILES: usize = 2000;
    let uid = user.0.id;
    let root = user_root(&state, uid)?;

    let mut seen = HashSet::new();
    let mut entries: Vec<ZipEntrySpec> = Vec::new();
    let mut single_label: Option<String> = None;

    for raw in &req.paths {
        let lp = LogicalPath::parse(raw)?;
        let abs = root.resolve_existing(&lp)?;
        let meta = std::fs::metadata(&abs).map_err(internal_io)?;
        let label = lp.file_name().unwrap_or("yukipan").to_string();
        if single_label.is_none() && req.paths.len() == 1 {
            single_label = Some(label.clone());
        }
        if meta.is_dir() {
            let base_prefix = if lp.is_root() {
                String::new()
            } else {
                label
            };
            collect_zip_dir_entries(&abs, &base_prefix, &mut seen, &mut entries, MAX_ZIP_FILES, 0);
        } else if meta.is_file() {
            if entries.len() >= MAX_ZIP_FILES {
                return Err(ApiError::bad_request(format!(
                    "单次打包最多包含 {MAX_ZIP_FILES} 个文件"
                )));
            }
            entries.push(ZipEntrySpec {
                archive_path: dedup_archive_path(&label, &mut seen),
                disk_path: abs,
            });
        }
    }
    if entries.is_empty() {
        return Err(ApiError::bad_request("所选目录内没有可打包的文件"));
    }
    let raw_zip_name = req
        .name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| single_label.map(|s| format!("{s}.zip")))
        .unwrap_or_else(|| "yukipan-files.zip".to_string());
    let zip_name = if raw_zip_name.to_ascii_lowercase().ends_with(".zip") {
        sanitize_orig_name(&raw_zip_name)
    } else {
        format!("{}.zip", sanitize_orig_name(&raw_zip_name))
    };
    Ok(stream_zip_response(&zip_name, entries))
}

fn collect_zip_dir_entries(
    abs_dir: &std::path::Path,
    archive_prefix: &str,
    seen: &mut HashSet<String>,
    out: &mut Vec<ZipEntrySpec>,
    cap: usize,
    depth: usize,
) {
    if out.len() >= cap || depth > 24 {
        return;
    }
    let Ok(rd) = std::fs::read_dir(abs_dir) else {
        return;
    };
    let mut children: Vec<_> = rd.flatten().collect();
    children.sort_by_key(|e| e.file_name());
    for entry in children {
        if out.len() >= cap {
            break;
        }
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        let name = entry.file_name().to_string_lossy().to_string();
        let next = if archive_prefix.is_empty() {
            name
        } else {
            format!("{archive_prefix}/{name}")
        };
        if ft.is_dir() {
            collect_zip_dir_entries(&entry.path(), &next, seen, out, cap, depth + 1);
        } else if ft.is_file() {
            out.push(ZipEntrySpec {
                archive_path: dedup_archive_path(&next, seen),
                disk_path: entry.path(),
            });
        }
    }
}

fn is_direct(q: &FileQuery) -> bool {
    q.direct.as_deref() == Some("1")
}

/// 解析单段 HTTP `Range: bytes=start-end` 头。
fn parse_byte_range(header_val: &str, total: u64) -> Option<(u64, u64)> {
    if total == 0 {
        return None;
    }
    let rest = header_val.trim().strip_prefix("bytes=")?;
    // 仅处理单段 Range (多段不常见，交由常规处理或 416)
    let part = rest.split(',').next()?.trim();
    let (start_s, end_s) = part.split_once('-')?;
    if start_s.is_empty() {
        let suffix: u64 = end_s.parse().ok()?;
        if suffix == 0 {
            return None;
        }
        let start = total.saturating_sub(suffix);
        return Some((start, total - 1));
    }
    let start: u64 = start_s.parse().ok()?;
    if start >= total {
        return None;
    }
    let end = if end_s.is_empty() {
        total - 1
    } else {
        end_s.parse::<u64>().ok()?.min(total - 1)
    };
    if end < start {
        return None;
    }
    Some((start, end))
}

/// download/preview 共用: 鉴权过 → X-Accel-Redirect 到 nginx 的 /protected/,
/// body 由 nginx 直出, 不过后端内存 (文档第 2、8 章)。
/// direct=1 时改走后端流式直出 (dev 无 nginx / App 后端直出场景), 支持 HTTP Range 分块断点续传与视频拖动。
async fn serve_file(
    state: &AppState,
    uid: Uuid,
    raw_path: Option<&str>,
    inline: bool,
    direct: bool,
    req_headers: &HeaderMap,
) -> Result<Response, ApiError> {
    let path = parse_path(raw_path)?;
    if path.is_root() {
        return Err(ApiError::bad_request("缺少文件路径"));
    }
    let root = user_root(state, uid)?;
    let abs = root.resolve_existing(&path)?;
    let meta = std::fs::metadata(&abs).map_err(|e| {
        error!("读文件元数据失败: {e}");
        ApiError::Internal("内部错误".into())
    })?;
    if meta.is_dir() {
        return Err(ApiError::bad_request("不能下载目录"));
    }
    let name = path.file_name().expect("非根路径必有文件名");
    let (content_type, disposition) = if inline {
        (preview_content_type(name), "inline".to_string())
    } else {
        ("application/octet-stream", content_disposition("attachment", name))
    };
    let mut builder = Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, content_type)
        .header("Content-Disposition", disposition);
    if inline {
        builder = builder.header("X-Content-Type-Options", "nosniff");
    }
    if direct {
        let total = meta.len();
        builder = builder.header(header::ACCEPT_RANGES, "bytes");
        if let Some(range_raw) = req_headers.get(header::RANGE).and_then(|v| v.to_str().ok()) {
            let Some((start, end)) = parse_byte_range(range_raw, total) else {
                return Ok(Response::builder()
                    .status(StatusCode::RANGE_NOT_SATISFIABLE)
                    .header(header::CONTENT_RANGE, format!("bytes */{total}"))
                    .body(Body::empty())
                    .expect("响应构造失败"));
            };
            let len = end - start + 1;
            let body = direct_body_range(&abs, start, len).await?;
            return Ok(builder
                .status(StatusCode::PARTIAL_CONTENT)
                .header(header::CONTENT_RANGE, format!("bytes {start}-{end}/{total}"))
                .header(header::CONTENT_LENGTH, len)
                .body(body)
                .expect("响应构造失败"));
        }
        let body = direct_body_range(&abs, 0, total).await?;
        return Ok(builder
            .header(header::CONTENT_LENGTH, total)
            .body(body)
            .expect("响应构造失败"));
    }
    // 路径逐分量百分号编码: 中文等非 ASCII 名字不能直接进响应头。
    let redirect = format!("/protected/{uid}/{}", encode_logical_path(&path));
    Ok(builder
        .header("X-Accel-Redirect", redirect)
        .body(Body::empty())
        .expect("响应构造失败"))
}

/// direct 直出: tokio seek + 分块读文件, 经有界通道喂给 Body (背压: 通道满则读盘挂起),
/// 全程不整读内存。支持从指定字节偏移起读定长字节以支持 HTTP Range。
async fn direct_body_range(abs: &PathBuf, offset: u64, size: u64) -> Result<Body, ApiError> {
    use tokio::io::AsyncSeekExt;
    let mut file = tokio::fs::File::open(abs).await.map_err(|e| {
        error!("direct 打开文件失败: {e}");
        ApiError::Internal("内部错误".into())
    })?;
    if offset > 0 {
        file.seek(std::io::SeekFrom::Start(offset))
            .await
            .map_err(internal_io)?;
    }
    let (tx, rx) = tokio::sync::mpsc::channel::<std::io::Result<axum::body::Bytes>>(2);
    tokio::spawn(async move {
        use tokio::io::AsyncReadExt;
        let mut buf = vec![0u8; 64 * 1024];
        let mut left = size;
        while left > 0 {
            let want = buf.len().min(left as usize);
            match file.read(&mut buf[..want]).await {
                Ok(0) => break,
                Ok(n) => {
                    left -= n as u64;
                    if tx.send(Ok(axum::body::Bytes::copy_from_slice(&buf[..n]))).await.is_err() {
                        break; // 客户端断开, 停止读盘
                    }
                }
                Err(e) => {
                    let _ = tx.send(Err(e)).await;
                    break;
                }
            }
        }
    });
    Ok(Body::from_stream(tokio_stream::wrappers::ReceiverStream::new(rx)))
}

/// ingest 之后的收尾链: 记账 → 建链接 → 写指向, 步步带反向回滚。
async fn finish_upload(
    state: &AppState,
    uid: Uuid,
    tmp: &PathBuf,
    logical: &LogicalPath,
    expected_sha: Option<&str>,
    limit: u64,
) -> Result<UploadResp, ApiError> {
    // 两道闸的第二道在收完后按真实大小复核 (第一道是 Content-Length 预检)。
    let size = std::fs::metadata(tmp).map_err(internal_io)?.len();
    state.store.check_quota(uid, Space::Private, size, limit).await?;
    state
        .blobs
        .check_disk_reserve(state.config.quota.reserve)?;

    let root = user_root(state, uid)?;
    let expected_lower = expected_sha.map(str::to_ascii_lowercase);
    let outcome = state
        .blobs
        .ingest_blob(tmp, expected_lower.as_deref())
        .await?;

    // 秒传省盘不省账 (文档第 6 章: 去重省磁盘, 账本按引用走)。
    if let Err(e) = state
        .store
        .usage_add(uid, Space::Private, outcome.size, limit)
        .await
    {
        rollback_blob(state, &outcome.sha256).await;
        return Err(e.into());
    }
    if let Err(e) = root.link_file(logical, &state.blobs.blob_file_path(&outcome.sha256)) {
        rollback_usage(state, uid, outcome.size).await;
        rollback_blob(state, &outcome.sha256).await;
        return Err(e.into());
    }
    if let Err(e) = state.blobs.add_private_ref(uid, logical, &outcome.sha256).await {
        let _ = root.remove_entry(logical, false);
        rollback_usage(state, uid, outcome.size).await;
        rollback_blob(state, &outcome.sha256).await;
        return Err(e.into());
    }
    Ok(UploadResp {
        path: logical.to_string(),
        size: outcome.size,
        sha256: outcome.sha256,
        deduped: outcome.deduped,
    })
}

/// 每用户一个私有根, 首次访问懒建 (避免启动时扫用户表建目录)。
pub(crate) fn user_root(state: &AppState, uid: Uuid) -> Result<DataRoot, ApiError> {
    let dir = state
        .blobs
        .data_root()
        .join("private")
        .join(uid.to_string());
    std::fs::create_dir_all(&dir).map_err(internal_io)?;
    Ok(DataRoot::new(dir)?)
}

/// path 入参统一入口: 缺省为根, 其余过 LogicalPath 规范化 (`..`/反斜杠/控制字符全拒)。
fn parse_path(raw: Option<&str>) -> Result<LogicalPath, ApiError> {
    Ok(LogicalPath::parse(raw.unwrap_or(""))?)
}

/// 目录 + 单分量文件名 → 完整逻辑路径。名字含分隔符/`..` 一律拒。
pub(crate) fn join_logical(dir: &LogicalPath, name: &str) -> Result<LogicalPath, ApiError> {
    if name.is_empty() || name.contains(['/', '\\']) || name == "." || name == ".." {
        return Err(ApiError::bad_request("文件名不合法"));
    }
    let full = if dir.is_root() {
        name.to_string()
    } else {
        format!("{dir}/{name}")
    };
    Ok(LogicalPath::parse(&full)?)
}

fn is_sha256_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

/// 预览 Content-Type 安全映射 (文档第 5 章): 只有图片、视频与 pdf 给真类型。
fn preview_content_type(name: &str) -> &'static str {
    if !name.contains('.') || name.rfind('.') == Some(0) {
        return "text/plain; charset=utf-8";
    }
    let ext = name.rsplit('.').next().unwrap_or("").to_ascii_lowercase();
    match ext.as_str() {
        "jpg" | "jpeg" => "image/jpeg",
        "png" => "image/png",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "avif" => "image/avif",
        // 前端 <video> 页内播放; 浏览器对这两类容器 sniff 也安全
        "mp4" => "video/mp4",
        "webm" => "video/webm",
        "pdf" => "application/pdf",
        _ => "text/plain; charset=utf-8",
    }
}

/// RFC 5987 Content-Disposition: ASCII 兜底名 + filename* 原名。
fn content_disposition(kind: &str, name: &str) -> String {
    let fallback: String = name
        .chars()
        .map(|c| {
            if c.is_ascii() && c != '"' && c != '\\' {
                c
            } else {
                '_'
            }
        })
        .collect();
    format!("{kind}; filename=\"{fallback}\"; filename*=UTF-8''{}", pct_encode(name))
}

/// 逻辑路径 → URI 路径: 逐分量百分号编码, `/` 保留。
fn encode_logical_path(path: &LogicalPath) -> String {
    path.components()
        .map(pct_encode)
        .collect::<Vec<_>>()
        .join("/")
}

/// 百分号编码, 只保留 RFC 3986 unreserved。
fn pct_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~') {
            out.push(*b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// 减账回滚: 失败只记日志 (账本漂移由对账兜底, 不遮主错误)。
async fn rollback_usage(state: &AppState, uid: Uuid, size: u64) {
    if let Err(e) = state.store.usage_sub(uid, Space::Private, size).await {
        warn!("回滚减账失败: {e}");
    }
}

/// 清 blob 回滚: 仅当没有任何指向时才真删 (新建失败场景下它必然无指向;
/// deduped 场景下还有别人的指向, delete_blob_if_unreferenced 自己会判断)。
async fn rollback_blob(state: &AppState, sha256: &str) {
    if let Err(e) = state.blobs.delete_blob_if_unreferenced(sha256).await {
        warn!("回滚清 blob 失败: {e}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn join_logical_validates_name() {
        let root = LogicalPath::root();
        assert_eq!(join_logical(&root, "a.txt").unwrap().as_str(), "a.txt");
        let dir = LogicalPath::parse("docs").unwrap();
        assert_eq!(join_logical(&dir, "a.txt").unwrap().as_str(), "docs/a.txt");
        for bad in ["", "a/b", "a\\b", ".", ".."] {
            assert!(join_logical(&dir, bad).is_err(), "{bad}");
        }
        assert!(join_logical(&dir, "a\nb").is_err());
    }

    #[test]
    fn preview_content_type_mapping() {
        assert_eq!(preview_content_type("a.JPG"), "image/jpeg");
        assert_eq!(preview_content_type("a.png"), "image/png");
        assert_eq!(preview_content_type("a.avif"), "image/avif");
        assert_eq!(preview_content_type("a.pdf"), "application/pdf");
        assert_eq!(preview_content_type("a.mp4"), "video/mp4");
        assert_eq!(preview_content_type("a.WEBM"), "video/webm");
        // html/svg/js 一律纯文本 (文档第 5 章)
        for n in ["a.html", "a.svg", "a.js", "a.txt", "noext"] {
            assert_eq!(preview_content_type(n), "text/plain; charset=utf-8", "{n}");
        }
    }

    #[test]
    fn pct_encode_rules() {
        assert_eq!(pct_encode("a-b.txt"), "a-b.txt");
        assert_eq!(pct_encode("中文.txt"), "%E4%B8%AD%E6%96%87.txt");
        assert_eq!(pct_encode("a b"), "a%20b");
        assert_eq!(pct_encode("a/b"), "a%2Fb");
    }

    #[test]
    fn content_disposition_encodes() {
        let d = content_disposition("attachment", "报告 1.txt");
        assert!(d.starts_with("attachment; filename=\"__ 1.txt\"; filename*=UTF-8''"));
        assert!(d.contains("%E6%8A%A5%E5%91%8A%201.txt"));
    }

    #[test]
    fn encode_path_keeps_slashes() {
        let p = LogicalPath::parse("docs/中文/a.txt").unwrap();
        assert_eq!(encode_logical_path(&p), "docs/%E4%B8%AD%E6%96%87/a.txt");
    }
}

/// 触真库全流程: `YUKIPAN_TEST_DB_URL=postgres://... cargo test -p yukipan-api -- --ignored`
#[cfg(test)]
mod db_tests {
    use axum::body::Body;
    use axum::http::{Request, StatusCode};
    use axum::response::Response;
    use axum::Router;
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
            events: crate::EventBus::new(),
        };
        let app = crate::router(state.clone());
        Fixture {
            _tmp: tmp,
            app,
            state,
        }
    }

    async fn login(app: &Router, username: &str, password: &str) -> String {
        let resp = app
            .clone()
            .oneshot(
                Request::post("/api/auth/login")
                    .header("content-type", "application/json")
                    .body(Body::from(format!(
                        r#"{{"username":"{username}","password":"{password}"}}"#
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

    fn multipart(filename: &str, content: &[u8]) -> (String, Vec<u8>) {
        let boundary = "TESTBOUNDARY";
        let mut body = Vec::new();
        body.extend_from_slice(
            format!(
                "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{filename}\"\r\nContent-Type: application/octet-stream\r\n\r\n"
            )
            .as_bytes(),
        );
        body.extend_from_slice(content);
        body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
        (format!("multipart/form-data; boundary={boundary}"), body)
    }

    async fn upload(
        app: &Router,
        cookie: &str,
        dir: &str,
        filename: &str,
        content: &[u8],
    ) -> (StatusCode, Value) {
        let (ct, body) = multipart(filename, content);
        let uri = format!("/api/fs/upload?path={dir}");
        let resp = call(app, "POST", &uri, Some(cookie), Some(&ct), Body::from(body)).await;
        let status = resp.status();
        let v = json_body(resp).await;
        (status, v)
    }

    #[tokio::test]
    #[ignore = "需要真实 PostgreSQL, 设 YUKIPAN_TEST_DB_URL 后加 --ignored 跑"]
    async fn private_fs_full_flow() {
        let f = fixture("").await;
        let tag = Uuid::new_v4();
        let u1 = f
            .state
            .store
            .create_user(&format!("t1-{tag}"), "pw1")
            .await
            .unwrap();
        let u2 = f
            .state
            .store
            .create_user(&format!("t2-{tag}"), "pw2")
            .await
            .unwrap();
        let c1 = login(&f.app, &format!("t1-{tag}"), "pw1").await;
        let c2 = login(&f.app, &format!("t2-{tag}"), "pw2").await;

        // 上传: 新内容 deduped=false (内容带 run 唯一后缀: dev 库持久,
        // 历史 run 的残留行不能影响本次 ingest 的判重与落盘)
        let content = format!("hello yukipan {tag}").into_bytes();
        let (st, v) = upload(&f.app, &c1, "", "hello.txt", &content).await;
        assert_eq!(st, StatusCode::OK, "{v}");
        assert_eq!(v["data"]["deduped"], false);
        assert_eq!(v["data"]["path"], "hello.txt");
        assert_eq!(v["data"]["size"], content.len());
        let sha = v["data"]["sha256"].as_str().unwrap().to_string();

        // 列表能看到
        let resp = call(&f.app, "GET", "/api/fs/list?path=", Some(&c1), None, Body::empty()).await;
        let v = json_body(resp).await;
        assert!(v["data"].as_array().unwrap().iter().any(|e| e["name"] == "hello.txt"));

        // 同内容再传: deduped=true, 但账上加一份
        let (st, v) = upload(&f.app, &c1, "", "copy.txt", &content).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["data"]["deduped"], true);

        // 秒传: 已持有指向 → 放行
        let (st, v) = {
            let body = json!({"path": "", "name": "inst.txt", "sha256": sha, "size": content.len()}).to_string();
            let resp = call(&f.app, "POST", "/api/fs/instant", Some(&c1), Some("application/json"), Body::from(body)).await;
            (resp.status(), json_body(resp).await)
        };
        assert_eq!(st, StatusCode::OK, "{v}");
        assert_eq!(v["data"]["deduped"], true);

        // 秒传防猜: 别的用户没指向 → 404; 瞎编的 hash → 404; 大小不符 → 400
        let bogus = "0".repeat(64);
        for (cookie, hash, size, expect) in [
            (c2.as_str(), sha.as_str(), content.len() as u64, StatusCode::NOT_FOUND),
            (c1.as_str(), bogus.as_str(), content.len() as u64, StatusCode::NOT_FOUND),
            (c1.as_str(), sha.as_str(), 999u64, StatusCode::BAD_REQUEST),
        ] {
            let body = json!({"path": "", "name": "x.txt", "sha256": hash, "size": size}).to_string();
            let resp = call(&f.app, "POST", "/api/fs/instant", Some(cookie), Some("application/json"), Body::from(body)).await;
            assert_eq!(resp.status(), expect);
        }

        // download 头部断言
        let resp = call(&f.app, "GET", "/api/fs/download?path=hello.txt", Some(&c1), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        assert_eq!(
            resp.headers().get("x-accel-redirect").unwrap(),
            &format!("/protected/{}/hello.txt", u1.id)
        );
        let disp = resp.headers().get("content-disposition").unwrap().to_str().unwrap();
        assert!(disp.starts_with("attachment") && disp.contains("filename*=UTF-8''hello.txt"));

        // preview 头部断言: txt → 纯文本 + nosniff
        let resp = call(&f.app, "GET", "/api/fs/preview?path=hello.txt", Some(&c1), None, Body::empty()).await;
        assert_eq!(
            resp.headers().get("content-type").unwrap(),
            "text/plain; charset=utf-8"
        );
        assert_eq!(resp.headers().get("x-content-type-options").unwrap(), "nosniff");

        // 路径穿越: `..` 与 %2e%2e → 400; 绝对路径折叠成根内 → 404
        for (uri, expect) in [
            ("/api/fs/list?path=../etc", StatusCode::BAD_REQUEST),
            ("/api/fs/list?path=%2e%2e/etc", StatusCode::BAD_REQUEST),
            ("/api/fs/list?path=/etc/passwd", StatusCode::NOT_FOUND),
            ("/api/fs/download?path=..%2fsecret", StatusCode::BAD_REQUEST),
        ] {
            let resp = call(&f.app, "GET", uri, Some(&c1), None, Body::empty()).await;
            assert_eq!(resp.status(), expect, "{uri}");
        }

        // 覆盖拒绝: copy.txt 已存在 → 409
        let (st, _) = upload(&f.app, &c1, "", "copy.txt", &content).await;
        assert_eq!(st, StatusCode::CONFLICT);

        // mkdir + move 文件: 指向路径跟着改
        let resp = call(&f.app, "POST", "/api/fs/mkdir", Some(&c1), Some("application/json"), Body::from(r#"{"path":"docs"}"#)).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let resp = call(&f.app, "POST", "/api/fs/move", Some(&c1), Some("application/json"), Body::from(r#"{"from":"hello.txt","to":"docs/renamed.txt"}"#)).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let resp = call(&f.app, "GET", "/api/fs/download?path=docs/renamed.txt", Some(&c1), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let resp = call(&f.app, "GET", "/api/fs/download?path=hello.txt", Some(&c1), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);

        // move 目录: 其下指向按前缀平移
        let content3 = format!("inner file content {tag}").into_bytes();
        let (st, _) = upload(&f.app, &c1, "docs", "inner.txt", &content3).await;
        assert_eq!(st, StatusCode::OK);
        let resp = call(&f.app, "POST", "/api/fs/move", Some(&c1), Some("application/json"), Body::from(r#"{"from":"docs","to":"docs2"}"#)).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let resp = call(&f.app, "GET", "/api/fs/download?path=docs2/inner.txt", Some(&c1), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let resp = call(&f.app, "GET", "/api/fs/download?path=docs2/renamed.txt", Some(&c1), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let resp = call(&f.app, "GET", "/api/fs/download?path=docs/inner.txt", Some(&c1), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);

        // 中文文件名: redirect 百分号编码
        let content2 = format!("中文内容 {tag}").into_bytes();
        let (st, _) = upload(&f.app, &c1, "", "中文.txt", &content2).await;
        assert_eq!(st, StatusCode::OK);
        let resp = call(&f.app, "GET", "/api/fs/download?path=%E4%B8%AD%E6%96%87.txt", Some(&c1), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        assert_eq!(
            resp.headers().get("x-accel-redirect").unwrap(),
            &format!("/protected/{}/%E4%B8%AD%E6%96%87.txt", u1.id)
        );

        // 删除 + 账本对账: 当前 refs = docs2/renamed + copy + inst (各 content 长)
        //                  + docs2/inner + 中文.txt
        let l1 = content.len() as u64;
        let l2 = content2.len() as u64;
        let l3 = content3.len() as u64;
        let used = f.state.store.usage_get(u1.id, Space::Private).await.unwrap();
        assert_eq!(used, 3 * l1 + l2 + l3, "当前账本 {used}");

        // 删 copy.txt 与 inst.txt: blob C 还剩 docs2/renamed.txt 一条指向, 不消失
        let resp = call(&f.app, "POST", "/api/fs/delete", Some(&c1), Some("application/json"), Body::from(r#"{"path":"copy.txt","recursive":false}"#)).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let resp = call(&f.app, "POST", "/api/fs/delete", Some(&c1), Some("application/json"), Body::from(r#"{"path":"inst.txt","recursive":false}"#)).await;
        assert_eq!(resp.status(), StatusCode::OK);
        assert!(f.state.blobs.blob_file_path(&sha).exists());
        assert_eq!(f.state.blobs.blob_ref_count(&sha).await.unwrap(), 1);

        // 递归删目录: docs2 下两条指向 (renamed.txt 与 inner.txt) 一起收尾,
        // renamed 是 blob C 最后一条指向 → 引用归 0, blob 行与盘上文件都消失
        let resp = call(&f.app, "POST", "/api/fs/delete", Some(&c1), Some("application/json"), Body::from(r#"{"path":"docs2","recursive":true}"#)).await;
        assert_eq!(resp.status(), StatusCode::OK);
        assert_eq!(f.state.blobs.blob_ref_count(&sha).await.unwrap(), 0);
        assert!(!f.state.blobs.blob_file_path(&sha).exists());

        // 账本最终只剩 中文.txt 一份
        let used = f.state.store.usage_get(u1.id, Space::Private).await.unwrap();
        assert_eq!(used, l2, "收尾账本 {used}");
        // 另一用户账本独立
        assert_eq!(f.state.store.usage_get(u2.id, Space::Private).await.unwrap(), 0);
    }

    #[tokio::test]
    #[ignore = "需要真实 PostgreSQL, 设 YUKIPAN_TEST_DB_URL 后加 --ignored 跑"]
    async fn upload_quota_gate() {
        let f = fixture("private_limit = 1024").await;
        let tag = Uuid::new_v4();
        f.state
            .store
            .create_user(&format!("tq-{tag}"), "pw")
            .await
            .unwrap();
        let c = login(&f.app, &format!("tq-{tag}"), "pw").await;

        // 明显超限: Content-Length 预检直接 413
        let big = vec![b'x'; 5000];
        let (st, _) = upload(&f.app, &c, "", "big.bin", &big).await;
        assert_eq!(st, StatusCode::PAYLOAD_TOO_LARGE);

        // 小文件过闸; 再来一个把账本顶爆 → 413 (内容带 run 唯一后缀, 防历史行干扰)
        let a = tag.to_string().repeat(30).into_bytes();
        let b = format!("b{tag}").repeat(30).into_bytes();
        let (st, v) = upload(&f.app, &c, "", "a.bin", &a[..900]).await;
        assert_eq!(st, StatusCode::OK, "{v}");
        let (st, _) = upload(&f.app, &c, "", "b.bin", &b[..900]).await;
        assert_eq!(st, StatusCode::PAYLOAD_TOO_LARGE);
    }

    #[tokio::test]
    #[ignore = "需要真实 PostgreSQL, 设 YUKIPAN_TEST_DB_URL 后加 --ignored 跑"]
    async fn download_preview_direct_streams_bytes() {
        let f = fixture("").await;
        let tag = Uuid::new_v4();
        f.state
            .store
            .create_user(&format!("td-{tag}"), "pw")
            .await
            .unwrap();
        let c = login(&f.app, &format!("td-{tag}"), "pw").await;

        // 造一个 > 64KB 的文件, 跨 direct 的分块边界 (内容带 run 唯一后缀)
        let mut content = Vec::new();
        while content.len() < 200_000 {
            content.extend_from_slice(tag.to_string().as_bytes());
        }
        let (st, v) = upload(&f.app, &c, "", "big.txt", &content).await;
        assert_eq!(st, StatusCode::OK, "{v}");

        // direct 下载: 无 X-Accel 头, 字节流原样回来, Content-Length/Disposition 不变
        let resp = call(&f.app, "GET", "/api/fs/download?path=big.txt&direct=1", Some(&c), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        assert!(resp.headers().get("x-accel-redirect").is_none());
        assert_eq!(
            resp.headers().get("content-length").unwrap().to_str().unwrap(),
            content.len().to_string()
        );
        let disp = resp.headers().get("content-disposition").unwrap().to_str().unwrap();
        assert!(disp.starts_with("attachment") && disp.contains("filename*=UTF-8''big.txt"));
        let body = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
        assert_eq!(&body[..], &content[..]);

        // direct 预览: Content-Type/nosniff 规则不变, 字节一致
        let resp = call(&f.app, "GET", "/api/fs/preview?path=big.txt&direct=1", Some(&c), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        assert!(resp.headers().get("x-accel-redirect").is_none());
        assert_eq!(
            resp.headers().get("content-type").unwrap(),
            "text/plain; charset=utf-8"
        );
        assert_eq!(resp.headers().get("x-content-type-options").unwrap(), "nosniff");
        let body = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
        assert_eq!(&body[..], &content[..]);

        // 不带 direct: 仍是 X-Accel 内部重定向 (生产路径不受影响)
        let resp = call(&f.app, "GET", "/api/fs/download?path=big.txt", Some(&c), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        assert!(resp.headers().get("x-accel-redirect").is_some());
        // direct 值不是 1 也走 X-Accel
        let resp = call(&f.app, "GET", "/api/fs/download?path=big.txt&direct=0", Some(&c), None, Body::empty()).await;
        assert!(resp.headers().get("x-accel-redirect").is_some());

        // direct Range 断点续传/视频拖动断言
        let resp = f.app.clone().oneshot(
            Request::get("/api/fs/preview?path=big.txt&direct=1")
                .header("cookie", &c)
                .header("range", "bytes=10-109")
                .body(Body::empty())
                .unwrap(),
        ).await.unwrap();
        assert_eq!(resp.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(
            resp.headers().get("content-range").unwrap().to_str().unwrap(),
            format!("bytes 10-109/{}", content.len())
        );
        let partial = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
        assert_eq!(&partial[..], &content[10..110]);

        // 搜索 + 零字节复制 + 属性反查 + 流式 ZIP 打包
        let resp = call(&f.app, "POST", "/api/fs/copy", Some(&c), Some("application/json"), Body::from(r#"{"from":"big.txt","to":"big-copy.txt"}"#)).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let resp = call(&f.app, "GET", "/api/fs/search?q=big-copy", Some(&c), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let v = json_body(resp).await;
        assert!(v["data"].as_array().unwrap().iter().any(|e| e["path"] == "big-copy.txt"));
        let resp = call(&f.app, "GET", "/api/fs/info?path=big-copy.txt", Some(&c), None, Body::empty()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let v = json_body(resp).await;
        assert_eq!(v["data"]["size"], content.len());
        assert!(v["data"]["sha256"].as_str().unwrap().len() == 64);
        let resp = call(&f.app, "POST", "/api/fs/zip", Some(&c), Some("application/json"), Body::from(r#"{"paths":["big.txt","big-copy.txt"],"name":"pack"}"#)).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let zip_bytes = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
        assert!(zip_bytes.starts_with(b"PK\x03\x04"));
    }
}
