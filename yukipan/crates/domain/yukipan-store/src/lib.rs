//! YukiPan 核心域: blob 落盘、指向与去重、配额、会话与登录。
//!
//! 当前实现: 用户 (argon2id 哈希) 与数据库会话 ([`Store`]);
//! blob 内容寻址存储与私有区指向 ([`BlobStore`]); 引用配额账本与磁盘余量闸
//! ([`Space`], 方法在 [`Store`] / [`BlobStore`] 上)。

mod blob;
mod guest;
mod guest_key;
mod image;
mod quota;
mod thumbs;

pub use blob::{BlobStore, IngestOutcome, PrivateRef};
pub use guest::{GuestListFilter, GuestRef, finish_guest_ref_delete, sweep_expired_guests};
pub use guest_key::{CODE_LEN, GuestKey, normalize_code};
pub use image::{
    Album, AlbumDeleteMode, AlbumMetaPatch, AlbumSummary, BatchImagePatch, ImageListFilter,
    ImageMetaPatch, ImageOrientation, ImageRef, ImageSort, MonthBucket, TagSummary,
    normalize_tag_name, parse_month_range,
};
pub use quota::{QuotaReconcileReport, Space, disk_free};
pub use thumbs::{ImageProbe, THUMB_MAX_EDGE, probe_image_meta};

/// 共享 SELECT 常量与过滤条件只拼编译期常量, 用户输入全部走绑定参数 (文档第 5 章),
/// 人工审查无注入面, 用 AssertSqlSafe 向 sqlx 0.9 声明。
pub(crate) fn sql_safe(sql: String) -> sqlx::AssertSqlSafe<String> {
    sqlx::AssertSqlSafe(sql)
}

use argon2::{Argon2, PasswordHasher, PasswordVerifier};
use chrono::{DateTime, Duration, Utc};
use password_hash::rand_core::OsRng;
use password_hash::{Error as PwHashError, PasswordHash, SaltString};
use sqlx::PgPool;
use thiserror::Error;
use uuid::Uuid;

/// 面向 HTTP/CLI 层的存储入口, 包着连接池。
#[derive(Debug, Clone)]
pub struct Store {
    pub(crate) pool: PgPool,
}

/// 用户视图。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct User {
    pub id: Uuid,
    pub username: String,
}

/// 活跃登录会话视图（用于多设备会话管理）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionInfo {
    pub id: Uuid,
    pub ip_address: String,
    pub user_agent: String,
    pub created_at: DateTime<Utc>,
    pub last_seen_at: DateTime<Utc>,
    pub expires_at: DateTime<Utc>,
}

/// 域操作错误。
#[derive(Debug, Error)]
pub enum StoreError {
    /// 底层数据库错误。
    #[error("数据库错误: {0}")]
    Db(#[from] sqlx::Error),
    /// 密码哈希计算失败。
    #[error("密码哈希错误: {0}")]
    Hash(#[from] PwHashError),
    /// 建用户时用户名撞车。
    #[error("用户名已存在")]
    UsernameTaken,
    /// 文件系统读写失败 (blob 落盘/删除、临时文件)。
    #[error("文件系统错误: {0}")]
    Io(#[from] std::io::Error),
    /// 上传内容算出的 SHA-256 与客户端声明不符。
    #[error("内容哈希与声明不符")]
    HashMismatch,
    /// 指向引用了不存在的 blob (或读取时库里没有该 hash)。
    #[error("blob 不存在")]
    BlobNotFound,
    /// 引用配额超限 (文档第 6 章第一道闸)。
    #[error("空间配额不足")]
    QuotaExceeded,
    /// 减账会减成负数, 账本拒绝。
    #[error("用量账本不能减成负数")]
    UsageUnderflow,
    /// 盘上可用空间低于余量红线 (文档第 6 章第二道闸)。
    #[error("磁盘可用空间不足 (可用 {free} 字节, 红线 {reserve} 字节)")]
    DiskReserve {
        /// 当前可用字节数。
        free: u64,
        /// 配置的余量红线。
        reserve: u64,
    },
    /// 文件大小超出数据库 BIGINT 可表达范围 (实际不可能达到, 兜底)。
    #[error("文件大小超出可存储范围")]
    TooLarge,
    /// 建相册时重名 (每用户名唯一)。
    #[error("相册名已存在")]
    AlbumNameTaken,
    /// 相册不存在 (或不属于当前用户)。
    #[error("相册不存在")]
    AlbumNotFound,
    /// 删相册时册里还有图。
    #[error("相册非空")]
    AlbumNotEmpty,
    /// 默认相册不允许删除。
    #[error("默认相册不允许删除")]
    DefaultAlbumForbidden,
    /// 图片指向不存在 (或不属于当前用户)。
    #[error("图片不存在")]
    ImageNotFound,
    /// 密钥不存在。
    #[error("密钥不存在")]
    GuestKeyNotFound,
    /// 密钥已吊销。
    #[error("密钥已吊销")]
    GuestKeyRevoked,
}

type Result<T> = std::result::Result<T, StoreError>;

impl Store {
    pub fn new(pool: PgPool) -> Self {
        Self { pool }
    }

    /// 探活数据库连接 (`GET /api/health` 用)。
    pub async fn ping(&self) -> Result<()> {
        sqlx::query_scalar::<_, i32>("SELECT 1")
            .fetch_one(&self.pool)
            .await?;
        Ok(())
    }

    /// 列出全部用户（CLI `user list` 用）。
    pub async fn list_users(&self) -> Result<Vec<(User, DateTime<Utc>)>> {
        let rows = sqlx::query_as::<_, (Uuid, String, DateTime<Utc>)>(
            "SELECT id, username, created_at FROM users ORDER BY created_at ASC",
        )
        .fetch_all(&self.pool)
        .await?;
        Ok(rows
            .into_iter()
            .map(|(id, username, ts)| (User { id, username }, ts))
            .collect())
    }

    /// 修改密码（Argon2id 哈希落库）。
    pub async fn update_password(&self, user_id: Uuid, new_password: &str) -> Result<()> {
        let hash = hash_password(new_password).await?;
        sqlx::query("UPDATE users SET password_hash = $2 WHERE id = $1")
            .bind(user_id)
            .bind(hash)
            .execute(&self.pool)
            .await?;
        Ok(())
    }

    /// 按用户名重置密码（CLI `user passwd` 用），返回用户是否存在。
    pub async fn set_password_by_username(
        &self,
        username: &str,
        new_password: &str,
    ) -> Result<bool> {
        let hash = hash_password(new_password).await?;
        let n = sqlx::query("UPDATE users SET password_hash = $2 WHERE username = $1")
            .bind(username)
            .bind(hash)
            .execute(&self.pool)
            .await?
            .rows_affected();
        Ok(n > 0)
    }

    /// 建用户, 密码以 argon2id 哈希落库。
    pub async fn create_user(&self, username: &str, password: &str) -> Result<User> {
        let hash = hash_password(password).await?;
        let (id, username) = sqlx::query_as::<_, (Uuid, String)>(
            "INSERT INTO users (username, password_hash) VALUES ($1, $2) RETURNING id, username",
        )
        .bind(username)
        .bind(hash)
        .fetch_one(&self.pool)
        .await
        .map_err(|e| {
            if let sqlx::Error::Database(db) = &e
                && db.is_unique_violation()
            {
                return StoreError::UsernameTaken;
            }
            StoreError::Db(e)
        })?;
        Ok(User { id, username })
    }

    /// 校验登录。成功返回用户; 失败一律 `Ok(None)`, 不区分用户名错还是密码错。
    pub async fn verify_login(&self, username: &str, password: &str) -> Result<Option<User>> {
        let row = sqlx::query_as::<_, (Uuid, String, String)>(
            "SELECT id, username, password_hash FROM users WHERE username = $1",
        )
        .bind(username)
        .fetch_optional(&self.pool)
        .await?;
        let Some((id, username, hash)) = row else {
            // 用户不存在也走一遍同等成本的哈希, 抹掉时间侧信道。
            let _ = hash_password(password).await;
            return Ok(None);
        };
        if verify_password(&hash, password).await? {
            Ok(Some(User { id, username }))
        } else {
            Ok(None)
        }
    }

    /// 开会话, 返回会话 id (即 cookie 里的令牌)。
    pub async fn create_session(&self, user_id: Uuid, ttl: Duration) -> Result<Uuid> {
        self.create_session_with_meta(user_id, ttl, "", "").await
    }

    /// 开会话并记录客户端 IP 与 User-Agent（多设备会话管理用）。
    pub async fn create_session_with_meta(
        &self,
        user_id: Uuid,
        ttl: Duration,
        ip_address: &str,
        user_agent: &str,
    ) -> Result<Uuid> {
        let expires_at = Utc::now() + ttl;
        let ua: String = user_agent.chars().take(240).collect();
        let (id,): (Uuid,) = sqlx::query_as(
            "INSERT INTO sessions (user_id, expires_at, ip_address, user_agent, last_seen_at)
             VALUES ($1, $2, $3, $4, now())
             RETURNING id",
        )
        .bind(user_id)
        .bind(expires_at)
        .bind(ip_address)
        .bind(&ua)
        .fetch_one(&self.pool)
        .await?;
        Ok(id)
    }

    /// 按令牌取会话用户; 不存在或已过期返回 `Ok(None)`, 过期行顺带删除;
    /// 有效会话按 60s 节流刷新 `last_seen_at`。
    pub async fn resolve_session(&self, token: Uuid) -> Result<Option<User>> {
        let row = sqlx::query_as::<_, (Uuid, String, DateTime<Utc>, DateTime<Utc>)>(
            "SELECT u.id, u.username, s.expires_at, s.last_seen_at
             FROM sessions s JOIN users u ON u.id = s.user_id
             WHERE s.id = $1",
        )
        .bind(token)
        .fetch_optional(&self.pool)
        .await?;
        let Some((id, username, expires_at, last_seen_at)) = row else {
            return Ok(None);
        };
        let now = Utc::now();
        if expires_at <= now {
            self.delete_session(token).await?;
            return Ok(None);
        }
        if (now - last_seen_at).num_seconds() >= 60 {
            let _ = sqlx::query("UPDATE sessions SET last_seen_at = now() WHERE id = $1")
                .bind(token)
                .execute(&self.pool)
                .await;
        }
        Ok(Some(User { id, username }))
    }

    /// 列出用户当前有效会话（最近活跃在前）。
    pub async fn list_sessions(&self, user_id: Uuid) -> Result<Vec<SessionInfo>> {
        let rows = sqlx::query_as::<
            _,
            (Uuid, String, String, DateTime<Utc>, DateTime<Utc>, DateTime<Utc>),
        >(
            "SELECT id, ip_address, user_agent, created_at, last_seen_at, expires_at
             FROM sessions
             WHERE user_id = $1 AND expires_at > now()
             ORDER BY last_seen_at DESC, created_at DESC",
        )
        .bind(user_id)
        .fetch_all(&self.pool)
        .await?;
        Ok(rows
            .into_iter()
            .map(|r| SessionInfo {
                id: r.0,
                ip_address: r.1,
                user_agent: r.2,
                created_at: r.3,
                last_seen_at: r.4,
                expires_at: r.5,
            })
            .collect())
    }

    /// 踢下线单个指定会话（限本人）。
    pub async fn revoke_session(&self, user_id: Uuid, session_id: Uuid) -> Result<bool> {
        let n = sqlx::query("DELETE FROM sessions WHERE id = $1 AND user_id = $2")
            .bind(session_id)
            .bind(user_id)
            .execute(&self.pool)
            .await?
            .rows_affected();
        Ok(n > 0)
    }

    /// 踢下线除当前会话外的全部其他设备会话。
    pub async fn revoke_other_sessions(&self, user_id: Uuid, keep_session_id: Uuid) -> Result<u64> {
        let n = sqlx::query("DELETE FROM sessions WHERE user_id = $1 AND id <> $2")
            .bind(user_id)
            .bind(keep_session_id)
            .execute(&self.pool)
            .await?
            .rows_affected();
        Ok(n)
    }

    /// 清理全部已过期会话行（后台清扫任务与 GC 用）。
    pub async fn sweep_expired_sessions(&self) -> Result<u64> {
        let n = sqlx::query("DELETE FROM sessions WHERE expires_at <= now()")
            .execute(&self.pool)
            .await?
            .rows_affected();
        Ok(n)
    }

    /// 删会话 (登出)。
    pub async fn delete_session(&self, token: Uuid) -> Result<()> {
        sqlx::query("DELETE FROM sessions WHERE id = $1")
            .bind(token)
            .execute(&self.pool)
            .await?;
        Ok(())
    }
}

/// argon2 哈希是阻塞 CPU 的活, 丢进阻塞线程池, 不占 reactor。
async fn hash_password(password: &str) -> Result<String> {
    let password = password.to_owned();
    let hashed =
        tokio::task::spawn_blocking(move || -> std::result::Result<String, PwHashError> {
            let salt = SaltString::generate(&mut OsRng);
            Ok(Argon2::default()
                .hash_password(password.as_bytes(), &salt)?
                .to_string())
        })
        .await
        .expect("哈希线程 panic")?;
    Ok(hashed)
}

async fn verify_password(hash: &str, password: &str) -> Result<bool> {
    let hash = hash.to_owned();
    let password = password.to_owned();
    tokio::task::spawn_blocking(move || -> std::result::Result<bool, PwHashError> {
        let parsed = PasswordHash::new(&hash)?;
        Ok(Argon2::default()
            .verify_password(password.as_bytes(), &parsed)
            .is_ok())
    })
    .await
    .expect("哈希线程 panic")
    .map_err(StoreError::from)
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn store() -> Store {
        let url = std::env::var("YUKIPAN_TEST_DB_URL").expect("缺少 YUKIPAN_TEST_DB_URL");
        let pool = yukipan_db::connect(&url).await.unwrap();
        yukipan_db::migrate(&pool).await.unwrap();
        Store::new(pool)
    }

    /// `YUKIPAN_TEST_DB_URL=postgres://... cargo test -p yukipan-store -- --ignored`
    #[tokio::test]
    #[ignore = "需要真实 PostgreSQL, 设 YUKIPAN_TEST_DB_URL 后加 --ignored 跑"]
    async fn user_and_session_lifecycle() {
        let store = store().await;
        let username = format!("test-{}", Uuid::new_v4());
        let user = store.create_user(&username, "s3cret").await.unwrap();
        assert_eq!(user.username, username);

        // 重名拒绝
        assert!(matches!(
            store.create_user(&username, "x").await,
            Err(StoreError::UsernameTaken)
        ));

        // 登录: 密码对 / 密码错 / 用户不存在
        assert!(
            store
                .verify_login(&username, "s3cret")
                .await
                .unwrap()
                .is_some()
        );
        assert!(
            store
                .verify_login(&username, "wrong")
                .await
                .unwrap()
                .is_none()
        );
        assert!(store.verify_login("nobody", "x").await.unwrap().is_none());

        // 会话: 建 / 取 / 删
        let token = store
            .create_session(user.id, Duration::hours(1))
            .await
            .unwrap();
        let got = store.resolve_session(token).await.unwrap().unwrap();
        assert_eq!(got.id, user.id);
        store.delete_session(token).await.unwrap();
        assert!(store.resolve_session(token).await.unwrap().is_none());
    }

    #[tokio::test]
    #[ignore = "需要真实 PostgreSQL, 设 YUKIPAN_TEST_DB_URL 后加 --ignored 跑"]
    async fn expired_session_is_rejected_and_swept() {
        let store = store().await;
        let username = format!("test-{}", Uuid::new_v4());
        let user = store.create_user(&username, "pw").await.unwrap();
        let token = store
            .create_session(user.id, Duration::seconds(-1))
            .await
            .unwrap();
        assert!(store.resolve_session(token).await.unwrap().is_none());
        // 过期行已被顺带删掉
        let (n,): (i64,) = sqlx::query_as("SELECT COUNT(*) FROM sessions WHERE id = $1")
            .bind(token)
            .fetch_one(&store.pool)
            .await
            .unwrap();
        assert_eq!(n, 0);
    }
}
