//! YukiPan HTTP 接口: 路由、wire 类型与鉴权/限流中间件。

mod auth;
pub mod blobs;
mod error;
pub mod events;
pub mod fs;
pub mod guest;
pub mod images;
mod quota;
mod util;
mod wire;
pub mod zip_stream;

use axum::extract::{DefaultBodyLimit, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use yukipan_config::Config;
use yukipan_limit::Limiter;
use yukipan_store::{BlobStore, Store};

pub use auth::AuthUser;
pub use error::ApiError;
pub use events::{EventBus, SyncEvent};
pub use wire::Envelope;

/// 路由共享状态。
#[derive(Clone)]
pub struct AppState {
    pub store: Store,
    pub blobs: BlobStore,
    pub limiter: Limiter,
    pub config: Config,
    pub events: EventBus,
}

/// 全量路由。当前: 探活 + 登录/登出/会话查询 + 私有存储 8 端点。
pub fn router(state: AppState) -> Router {
    Router::new()
        .route("/api/health", get(health))
        .route("/api/events", get(events::stream))
        .route("/api/auth/login", post(auth::login))
        .route("/api/auth/logout", post(auth::logout))
        .route("/api/auth/me", get(auth::me))
        .route("/api/auth/password", post(auth::change_password))
        .route("/api/auth/sessions", get(auth::list_sessions))
        .route("/api/auth/sessions/revoke", post(auth::revoke_session))
        .route("/api/quota", get(quota::quota))
        .route("/api/blobs/check", post(blobs::check))
        .route("/api/fs/list", get(fs::list))
        .route("/api/fs/search", get(fs::search))
        .route("/api/fs/info", get(fs::info))
        .route("/api/fs/mkdir", post(fs::mkdir))
        .route("/api/fs/move", post(fs::move_entry))
        .route("/api/fs/copy", post(fs::copy_entry))
        .route("/api/fs/delete", post(fs::delete))
        .route("/api/fs/zip", post(fs::download_zip))
        // 私有区无单文件上限 (大文件走这里), 摘掉 axum 默认 2MB body 限制;
        // 大小由配额闸与 nginx client_max_body_size 卡。
        .route(
            "/api/fs/upload",
            post(fs::upload).layer(DefaultBodyLimit::disable()),
        )
        .route("/api/fs/instant", post(fs::instant))
        .route("/api/fs/download", get(fs::download))
        .route("/api/fs/preview", get(fs::preview))
        .route("/api/fs/thumb", get(fs::thumb))
        // 图床: 公开读
        .route("/api/albums", get(images::list_albums))
        .route("/api/albums/zip", get(images::download_album_zip))
        .route("/api/images/list", get(images::list_images))
        .route("/api/images/months", get(images::list_months))
        .route("/api/tags", get(images::list_tags))
        // 图床: 登录管理
        .route("/api/albums", post(images::create_album))
        .route("/api/albums/update", post(images::update_album))
        .route("/api/albums/delete", post(images::delete_album))
        .route("/api/albums/filenames", get(images::list_album_filenames))
        .route(
            "/api/images/upload",
            post(images::upload).layer(DefaultBodyLimit::disable()),
        )
        .route("/api/images/instant", post(images::instant))
        .route("/api/images/delete", post(images::delete_image))
        .route("/api/images/batch-delete", post(images::batch_delete_images))
        .route("/api/images/tags", post(images::set_tags))
        .route("/api/images/meta", post(images::update_meta))
        .route("/api/images/batch-meta", post(images::batch_meta))
        .route("/api/images/share", post(images::share))
        .route("/api/images/share-dir", post(images::share_dir))
        .route("/api/images/share-batch", post(images::share_batch))
        .route("/api/tags/rename", post(images::rename_tag))
        .route("/api/tags/delete", post(images::delete_tag))
        // 访客: 匿名上传 (限流走 Limiter, 摘默认 body 限制, 50MB 档在 handler 里卡)
        .route(
            "/api/guest/upload",
            post(guest::upload).layer(DefaultBodyLimit::disable()),
        )
        // 访客: 登录管理
        .route("/api/guest/list", get(guest::list))
        .route("/api/guest/delete", post(guest::delete))
        .route("/api/guest/clear", post(guest::clear))
        .route("/api/guest/share", post(guest::share))
        .route("/api/guest/share-batch", post(guest::share_batch))
        .route("/api/guest/bind-key", post(guest::bind_key))
        .route("/api/guest/save-to-private", post(guest::save_to_private))
        .route("/api/guest/save-to-gallery", post(guest::save_to_gallery))
        .route(
            "/api/guest/admin-upload",
            post(guest::admin_upload).layer(DefaultBodyLimit::disable()),
        )
        // 访客密钥门: verify / key-files 公开 (凭密钥头), keys 管理要登录
        .route("/api/guest/verify", post(guest::verify))
        .route("/api/guest/key-files", get(guest::key_files))
        .route("/api/guest/keys", get(guest::list_keys).post(guest::create_key))
        .route("/api/guest/keys/rename", post(guest::rename_key))
        .route("/api/guest/keys/extend", post(guest::extend_key))
        .route("/api/guest/keys/revoke", post(guest::revoke_key))
        .route("/api/guest/keys/prune", post(guest::prune_keys))
        .with_state(state)
}

/// `GET /api/health` → 真实健康探活 (检查 DB、Redis、磁盘可用空间与版本号; DB 不可达或超时回 503)。
async fn health(State(state): State<AppState>) -> (StatusCode, Json<serde_json::Value>) {
    let db_ok = matches!(
        tokio::time::timeout(std::time::Duration::from_secs(2), state.store.ping()).await,
        Ok(Ok(()))
    );
    let redis_ok = state.limiter.is_connected().await;
    let disk_free = yukipan_store::disk_free(state.blobs.data_root()).ok();
    let status = if db_ok {
        StatusCode::OK
    } else {
        StatusCode::SERVICE_UNAVAILABLE
    };
    (
        status,
        Json(serde_json::json!({
            "ok": db_ok,
            "db": db_ok,
            "redis": redis_ok,
            "disk_free": disk_free,
            "version": "0.3.0"
        })),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::Body;
    use axum::http::{Request, StatusCode};
    use axum::response::Response;
    use tower::ServiceExt;

    /// 懒连接池: 不真正建连, 用于不触库的用例 (无 cookie、入参不合法)。
    fn test_state() -> AppState {
        let pool = sqlx::postgres::PgPoolOptions::new()
            .acquire_timeout(std::time::Duration::from_millis(200))
            .connect_lazy("postgres://127.0.0.1:1/none")
            .expect("懒连接池");
        AppState {
            store: Store::new(pool.clone()),
            blobs: BlobStore::new(pool, "/nonexistent-test-root"),
            limiter: Limiter::degraded(),
            config: Config::parse(r#"database_url = "postgres://x""#).unwrap(),
            events: EventBus::new(),
        }
    }

    async fn json(resp: Response) -> serde_json::Value {
        let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
            .await
            .unwrap();
        serde_json::from_slice(&bytes).unwrap()
    }

    #[tokio::test]
    async fn health_reports_unhealthy_without_db() {
        let resp = router(test_state())
            .oneshot(Request::get("/api/health").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::SERVICE_UNAVAILABLE);
        let v = json(resp).await;
        assert_eq!(v["ok"], false);
        assert_eq!(v["db"], false);
        assert_eq!(v["redis"], false);
        assert_eq!(v["version"], "0.3.0");
    }

    #[tokio::test]
    async fn auth_management_routes_require_login() {
        for (method, uri, body) in [
            ("GET", "/api/auth/sessions", Body::empty()),
            (
                "POST",
                "/api/auth/password",
                Body::from(r#"{"old_password":"a","new_password":"bbbbbb"}"#),
            ),
            (
                "POST",
                "/api/auth/sessions/revoke",
                Body::from(r#"{"others_only":true}"#),
            ),
        ] {
            let mut req = Request::builder().method(method).uri(uri);
            if method == "POST" {
                req = req.header("content-type", "application/json");
            }
            let resp = router(test_state())
                .oneshot(req.body(body).unwrap())
                .await
                .unwrap();
            assert_eq!(resp.status(), StatusCode::UNAUTHORIZED, "{method} {uri}");
        }
    }

    #[tokio::test]
    async fn me_requires_login() {
        let resp = router(test_state())
            .oneshot(Request::get("/api/auth/me").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
        assert_eq!(
            json(resp).await,
            serde_json::json!({"success": false, "data": null, "message": "未登录"})
        );
    }

    #[tokio::test]
    async fn login_rejects_empty_fields() {
        let resp = router(test_state())
            .oneshot(
                Request::post("/api/auth/login")
                    .header("content-type", "application/json")
                    .body(Body::from(r#"{"username":"","password":""}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
        assert_eq!(
            json(resp).await,
            serde_json::json!({"success": false, "data": null, "message": "用户名和密码不能为空"})
        );
    }

    /// 私有区 8 端点无 cookie 一律 401 (鉴权提取器最先跑, 不碰库不碰盘)。
    #[tokio::test]
    async fn quota_requires_login() {
        let resp = router(test_state())
            .oneshot(Request::get("/api/quota").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    /// 访客管理端点无 cookie 一律 401 (upload 是匿名口, 不在此列)。
    #[tokio::test]
    async fn guest_admin_routes_require_login() {
        let cases: Vec<(&str, &str, Body)> = vec![
            ("GET", "/api/guest/list", Body::empty()),
            (
                "POST",
                "/api/guest/delete",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000"}"#),
            ),
            ("POST", "/api/guest/clear", Body::empty()),
            ("POST", "/api/guest/share", Body::from(r#"{"path":"a.txt"}"#)),
            (
                "POST",
                "/api/guest/share-batch",
                Body::from(r#"{"paths":["a.txt"]}"#),
            ),
            (
                "POST",
                "/api/guest/bind-key",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000","key_id":null}"#),
            ),
            (
                "POST",
                "/api/guest/save-to-private",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000"}"#),
            ),
            (
                "POST",
                "/api/guest/save-to-gallery",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000"}"#),
            ),
            ("POST", "/api/guest/admin-upload", Body::empty()),
            ("GET", "/api/guest/keys", Body::empty()),
            ("POST", "/api/guest/keys", Body::from(r#"{"ttl":"1h"}"#)),
            (
                "POST",
                "/api/guest/keys/rename",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000","note":"n"}"#),
            ),
            (
                "POST",
                "/api/guest/keys/extend",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000","ttl":"1h"}"#),
            ),
            (
                "POST",
                "/api/guest/keys/revoke",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000"}"#),
            ),
            ("POST", "/api/guest/keys/prune", Body::empty()),
        ];
        for (method, uri, body) in cases {
            let resp = router(test_state())
                .oneshot(
                    Request::builder()
                        .method(method)
                        .uri(uri)
                        .header("content-type", "application/json")
                        .body(body)
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(resp.status(), StatusCode::UNAUTHORIZED, "{method} {uri}");
        }
    }

    /// 图床管理端点无 cookie 一律 401; 公开端点 (albums/images/tags) 不在此列。
    #[tokio::test]
    async fn image_admin_routes_require_login() {
        let cases: Vec<(&str, &str, Body)> = vec![
            ("POST", "/api/albums", Body::from(r#"{"name":"a"}"#)),
            (
                "POST",
                "/api/albums/update",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000","name":"b"}"#),
            ),
            (
                "POST",
                "/api/albums/delete",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000"}"#),
            ),
            ("POST", "/api/images/upload", Body::empty()),
            (
                "POST",
                "/api/images/instant",
                Body::from(r#"{"name":"a.png","sha256":"x","size":1}"#),
            ),
            (
                "POST",
                "/api/images/delete",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000"}"#),
            ),
            (
                "POST",
                "/api/images/batch-delete",
                Body::from(r#"{"ids":["00000000-0000-0000-0000-000000000000"]}"#),
            ),
            (
                "POST",
                "/api/tags/rename",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000","name":"x"}"#),
            ),
            (
                "POST",
                "/api/tags/delete",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000"}"#),
            ),
            (
                "POST",
                "/api/images/tags",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000","tags":[]}"#),
            ),
            (
                "POST",
                "/api/images/meta",
                Body::from(r#"{"id":"00000000-0000-0000-0000-000000000000","title":"x"}"#),
            ),
            (
                "POST",
                "/api/images/batch-meta",
                Body::from(r#"{"ids":["00000000-0000-0000-0000-000000000000"]}"#),
            ),
            ("POST", "/api/images/share", Body::from(r#"{"path":"a.png"}"#)),
            ("POST", "/api/images/share-dir", Body::from(r#"{"path":"a"}"#)),
            ("POST", "/api/images/share-batch", Body::from(r#"{"paths":["a.png"]}"#)),
            (
                "GET",
                "/api/albums/filenames?album_id=00000000-0000-0000-0000-000000000000",
                Body::empty(),
            ),
            ("POST", "/api/blobs/check", Body::from(r#"{"hashes":[]}"#)),
        ];
        for (method, uri, body) in cases {
            let resp = router(test_state())
                .oneshot(
                    Request::builder()
                        .method(method)
                        .uri(uri)
                        .header("content-type", "application/json")
                        .body(body)
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(resp.status(), StatusCode::UNAUTHORIZED, "{method} {uri}");
        }
    }

    /// 私有区 8 端点无 cookie 一律 401 (鉴权提取器最先跑, 不碰库不碰盘)。
    #[tokio::test]
    async fn fs_routes_require_login() {
        let cases: Vec<(&str, &str, Body)> = vec![
            ("GET", "/api/fs/list?path=", Body::empty()),
            ("GET", "/api/fs/search?q=a", Body::empty()),
            ("GET", "/api/fs/info?path=a", Body::empty()),
            ("POST", "/api/fs/mkdir", Body::from(r#"{"path":"a"}"#)),
            ("POST", "/api/fs/move", Body::from(r#"{"from":"a","to":"b"}"#)),
            ("POST", "/api/fs/copy", Body::from(r#"{"from":"a","to":"b"}"#)),
            ("POST", "/api/fs/delete", Body::from(r#"{"path":"a"}"#)),
            ("POST", "/api/fs/zip", Body::from(r#"{"paths":["a"]}"#)),
            ("POST", "/api/fs/upload?path=", Body::empty()),
            (
                "POST",
                "/api/fs/instant",
                Body::from(r#"{"path":"","name":"a","sha256":"x","size":1}"#),
            ),
            ("GET", "/api/fs/download?path=a", Body::empty()),
            ("GET", "/api/fs/preview?path=a", Body::empty()),
            ("GET", "/api/fs/thumb?path=a", Body::empty()),
        ];
        for (method, uri, body) in cases {
            let mut req = Request::builder().method(method).uri(uri);
            if method == "POST" {
                req = req.header("content-type", "application/json");
            }
            let resp = router(test_state())
                .oneshot(req.body(body).unwrap())
                .await
                .unwrap();
            assert_eq!(
                resp.status(),
                StatusCode::UNAUTHORIZED,
                "{method} {uri}"
            );
        }
    }
}
