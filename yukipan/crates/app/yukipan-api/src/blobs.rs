//! 内容去重批量探测接口: 上传前按 SHA-256 批量查当前用户在私有存储与图床中
//! 是否已存在相同内容，供前端/客户端在上传前弹窗提醒「已存在的文件」。
//!
//! 安全边界: 严格按 `AuthUser` 隔离，只返回当前登录用户自己持有的路径与图床记录，
//! 不暴露全站或其他用户的 blob 存在性。

use std::collections::{HashMap, HashSet};

use axum::Json;
use axum::extract::State;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::AppState;
use crate::auth::AuthUser;
use crate::error::ApiError;
use crate::wire::Envelope;

/// 单次批量查询上限 (防超大 JSON 拖垮查询；客户端超量自行分批)。
const MAX_HASHES_PER_REQ: usize = 500;

#[derive(Debug, Deserialize)]
pub struct CheckBlobsReq {
    pub hashes: Vec<String>,
}

/// 图床中已存在同内容图片的摘要。
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct ExistingImageInfo {
    pub album_id: Uuid,
    pub album_name: String,
    pub orig_name: String,
}

/// 单个 hash 在当前用户各空间已存在的位置。
#[derive(Debug, Serialize, Default, PartialEq, Eq)]
pub struct ExistingBlobInfo {
    pub private_paths: Vec<String>,
    pub images: Vec<ExistingImageInfo>,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct CheckBlobsResp {
    pub matches: HashMap<String, ExistingBlobInfo>,
}

/// `POST /api/blobs/check` `{ hashes: [...] }` — 登录用户批量查询已存在的同内容文件。
pub async fn check(
    user: AuthUser,
    State(state): State<AppState>,
    Json(req): Json<CheckBlobsReq>,
) -> Result<Json<Envelope<CheckBlobsResp>>, ApiError> {
    if req.hashes.len() > MAX_HASHES_PER_REQ {
        return Err(ApiError::bad_request(format!(
            "单次最多查询 {MAX_HASHES_PER_REQ} 个哈希"
        )));
    }
    let mut seen = HashSet::with_capacity(req.hashes.len());
    let mut unique = Vec::with_capacity(req.hashes.len());
    for h in req.hashes {
        let lower = h.to_ascii_lowercase();
        if !is_sha256_hex(&lower) {
            return Err(ApiError::bad_request("sha256 不合法"));
        }
        if seen.insert(lower.clone()) {
            unique.push(lower);
        }
    }
    if unique.is_empty() {
        return Ok(Json(Envelope::ok(CheckBlobsResp {
            matches: HashMap::new(),
        })));
    }

    let uid = user.0.id;
    let (priv_rows, img_rows) = tokio::try_join!(
        state.blobs.find_private_refs_by_hashes(uid, &unique),
        state.store.find_images_by_hashes(uid, &unique),
    )?;

    let mut matches: HashMap<String, ExistingBlobInfo> = HashMap::new();
    for (sha, path) in priv_rows {
        matches.entry(sha).or_default().private_paths.push(path);
    }
    for (sha, album_id, album_name, orig_name) in img_rows {
        matches
            .entry(sha)
            .or_default()
            .images
            .push(ExistingImageInfo {
                album_id,
                album_name,
                orig_name,
            });
    }

    Ok(Json(Envelope::ok(CheckBlobsResp { matches })))
}

fn is_sha256_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_validation() {
        assert!(is_sha256_hex(&"a".repeat(64)));
        assert!(!is_sha256_hex(&"A".repeat(64)));
        assert!(!is_sha256_hex(&"a".repeat(63)));
        assert!(!is_sha256_hex(""));
    }
}
