//! YukiPan 装配层: 配置、库连接、域名服务、HTTP 监听、管理子命令。

use std::net::SocketAddr;
use std::path::{Path, PathBuf};

use thiserror::Error;
use yukipan_api::{AppState, EventBus};
use yukipan_config::{Config, ConfigError};
use yukipan_db::DbError;
use yukipan_limit::Limiter;
use yukipan_store::{BlobStore, Store, StoreError};
use tracing::{error, info};

/// 装配/运行期错误。
#[derive(Debug, Error)]
pub enum CoreError {
    /// 配置问题。
    #[error(transparent)]
    Config(#[from] ConfigError),
    /// 数据库问题。
    #[error(transparent)]
    Db(#[from] DbError),
    /// 域操作问题。
    #[error(transparent)]
    Store(#[from] StoreError),
    /// 监听/服务 IO 问题。
    #[error("HTTP 服务失败: {0}")]
    Io(#[from] std::io::Error),
    /// user add 两次密码输入不一致。
    #[error("两次输入的密码不一致")]
    PasswordMismatch,
    /// user add 收到空密码。
    #[error("密码不能为空")]
    EmptyPassword,
    /// 用户不存在。
    #[error("用户不存在: {0}")]
    UserNotFound(String),
}

/// 装配并运行, 直到收到 SIGINT/SIGTERM 后优雅退出。
pub async fn run() -> Result<(), CoreError> {
    init_tracing();
    let config = Config::load(config_path())?;
    info!(data_root = %config.data_root.display(), "配置已加载");
    ensure_data_root_layout(&config.data_root)?;
    let pool = yukipan_db::connect(&config.database_url).await?;
    yukipan_db::migrate(&pool).await?;
    info!("数据库迁移完成");
    let state = AppState {
        store: Store::new(pool.clone()),
        blobs: BlobStore::new(pool, &config.data_root),
        // Redis 连不上时 Limiter 内部降级为放行 (防风暴不做单点故障), 详见 yukipan-limit。
        limiter: Limiter::connect(&config.redis_url).await,
        config: config.clone(),
        events: EventBus::new(),
    };
    spawn_background_sweeper(state.clone());
    let app = yukipan_api::router(state);
    let listener = tokio::net::TcpListener::bind(config.listen).await?;
    info!(listen = %config.listen, "HTTP 服务启动");
    axum::serve(
        listener,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(shutdown_signal())
    .await?;
    Ok(())
}

/// 后台清扫任务:
/// - 每 60 秒清扫过期访客指向
/// - 每 10 分钟清扫过期登录会话 + 滞留超过 2 小时的 `tmp/` 上传残留文件
fn spawn_background_sweeper(state: AppState) {
    info!("后台清扫任务已启动 (访客每 60 秒，会话与 tmp 残留每 10 分钟)");
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(std::time::Duration::from_secs(60));
        let mut tick: u64 = 0;
        loop {
            interval.tick().await;
            match yukipan_store::sweep_expired_guests(&state.blobs, &state.store).await {
                Ok(n) if n > 0 => {
                    info!("TTL 清扫: 清掉 {n} 条过期访客指向");
                    state.events.emit("guest", "sweep");
                    state.events.emit("quota", "sweep");
                }
                Ok(_) => {}
                Err(e) => error!("TTL 清扫失败 (下轮重试): {e}"),
            }
            if tick.is_multiple_of(10) {
                match state.store.sweep_expired_sessions().await {
                    Ok(n) if n > 0 => info!("会话清扫: 清掉 {n} 条过期会话"),
                    Ok(_) => {}
                    Err(e) => error!("会话清扫失败: {e}"),
                }
                let cleaned_tmp = cleanup_stale_tmp(
                    state.blobs.data_root(),
                    std::time::Duration::from_secs(7200),
                );
                if cleaned_tmp > 0 {
                    info!("临时文件清扫: 清掉 {cleaned_tmp} 个滞留上传文件");
                }
            }
            tick = tick.wrapping_add(1);
        }
    });
}

fn cleanup_stale_tmp(data_root: &Path, max_age: std::time::Duration) -> u64 {
    let tmp_dir = data_root.join("tmp");
    let Ok(rd) = std::fs::read_dir(&tmp_dir) else {
        return 0;
    };
    let now = std::time::SystemTime::now();
    let mut removed = 0u64;
    for entry in rd.flatten() {
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        let stale = meta
            .modified()
            .ok()
            .and_then(|m| now.duration_since(m).ok())
            .is_some_and(|age| age >= max_age);
        if stale && std::fs::remove_file(entry.path()).is_ok() {
            removed += 1;
        }
    }
    removed
}

/// 数据根子目录布局兜底 (文档第 6 章)。生产由 ops/bootstrap-host.sh 建,
/// 这里 create_dir_all 幂等补建, 让开发/手搓环境启动不踩缺目录的坑。
fn ensure_data_root_layout(data_root: &Path) -> Result<(), CoreError> {
    for sub in [
        "blobs",
        "private",
        "public/images",
        "public/guest",
        "public/thumbs",
        "thumbs_cache",
        "tmp",
    ] {
        std::fs::create_dir_all(data_root.join(sub))?;
    }
    Ok(())
}

/// `yukipan thumbs rebuild [--force]`: 遍历图床指向, 补生成缺失缩略图并回填图片宽高与 EXIF 拍摄时间。
/// 加 `--force` 时强制重算所有缩略图与 EXIF 朝向宽高（适用于升级 EXIF 旋转修复后的存量图）。
pub async fn thumbs_rebuild(force: bool) -> Result<(), CoreError> {
    let config = Config::load(config_path())?;
    let pool = yukipan_db::connect(&config.database_url).await?;
    yukipan_db::migrate(&pool).await?;
    let store = Store::new(pool.clone());
    let blobs = BlobStore::new(pool, &config.data_root);
    let refs = store.list_all_image_refs_for_rebuild().await?;
    let total = refs.len();
    let (mut generated, mut skipped, mut failed, mut probed) = (0u64, 0u64, 0u64, 0u64);
    for (i, (id, public_name, sha256, width, taken_at)) in refs.into_iter().enumerate() {
        let blob_path = blobs.blob_file_path(&sha256);
        if force || width.is_none() || taken_at.is_none() {
            let p = yukipan_store::probe_image_meta(&blob_path).await;
            if p.width.is_some() || p.taken_at.is_some() {
                let _ = store.update_image_probe(id, p.width, p.height, p.taken_at).await;
                probed += 1;
            }
        }
        if !force && blobs.thumb_url(&public_name).is_some() {
            skipped += 1;
            continue;
        }
        let ok = blobs.generate_thumb(&blob_path, &public_name).await;
        if ok {
            generated += 1;
        } else {
            failed += 1;
        }
        println!("[{}/{total}] {public_name}: {}", i + 1, if ok { "已生成" } else { "失败 (跳过)" });
    }
    println!(
        "缩略图重建完成 (force={force}): 共 {total}, 新生成 {generated}, 已存在跳过 {skipped}, 失败 {failed}, 元数据回填 {probed}"
    );
    Ok(())
}

/// `yukipan gc`: 回收滞留 `tmp/` 残留、数据库无引用 blob、磁盘孤儿 blob 与失效私有缩略图缓存。
pub async fn gc() -> Result<(), CoreError> {
    let config = Config::load(config_path())?;
    let pool = yukipan_db::connect(&config.database_url).await?;
    yukipan_db::migrate(&pool).await?;
    let store = Store::new(pool.clone());
    let blobs = BlobStore::new(pool, &config.data_root);

    let tmp_removed = cleanup_stale_tmp(&config.data_root, std::time::Duration::from_secs(3600));
    let sess_removed = store.sweep_expired_sessions().await?;
    let db_blobs_purged = blobs.purge_unreferenced_blobs().await?;
    let live_hashes = blobs.list_all_blob_hashes().await?;

    // 扫描 blobs/{aa}/{sha256} 清理库中已无记录的磁盘孤儿文件
    let mut orphan_disk_blobs = 0u64;
    let now = std::time::SystemTime::now();
    if let Ok(shards) = std::fs::read_dir(config.data_root.join("blobs")) {
        for shard in shards.flatten() {
            if !shard.file_type().is_ok_and(|t| t.is_dir()) {
                continue;
            }
            if let Ok(files) = std::fs::read_dir(shard.path()) {
                for f in files.flatten() {
                    if !f.file_type().is_ok_and(|t| t.is_file()) {
                        continue;
                    }
                    let name = f.file_name().to_string_lossy().to_string();
                    if name.starts_with(".ingest-") {
                        let stale = f
                            .metadata()
                            .ok()
                            .and_then(|m| m.modified().ok())
                            .and_then(|m| now.duration_since(m).ok())
                            .is_some_and(|age| age.as_secs() >= 3600);
                        if stale && std::fs::remove_file(f.path()).is_ok() {
                            orphan_disk_blobs += 1;
                        }
                        continue;
                    }
                    if !live_hashes.contains(&name) && std::fs::remove_file(f.path()).is_ok() {
                        orphan_disk_blobs += 1;
                    }
                }
            }
        }
    }

    // 扫描 thumbs_cache/{aa}/{sha256}.webp 清理孤儿私有缩略图
    let mut orphan_thumbs = 0u64;
    if let Ok(shards) = std::fs::read_dir(config.data_root.join("thumbs_cache")) {
        for shard in shards.flatten() {
            if !shard.file_type().is_ok_and(|t| t.is_dir()) {
                continue;
            }
            if let Ok(files) = std::fs::read_dir(shard.path()) {
                for f in files.flatten() {
                    if !f.file_type().is_ok_and(|t| t.is_file()) {
                        continue;
                    }
                    let name = f.file_name().to_string_lossy().to_string();
                    let sha = name.strip_suffix(".webp").unwrap_or(&name);
                    if !live_hashes.contains(sha) && std::fs::remove_file(f.path()).is_ok() {
                        orphan_thumbs += 1;
                    }
                }
            }
        }
    }

    println!(
        "GC 完成: 滞留 tmp={tmp_removed}, 过期会话={sess_removed}, 无引用 DB blob={db_blobs_purged}, 磁盘孤儿 blob={orphan_disk_blobs}, 孤儿私有缩略图={orphan_thumbs}"
    );
    Ok(())
}

/// `yukipan quota reconcile`: 根据三张指向表重算全部用户的用量账本并修复漂移。
pub async fn quota_reconcile() -> Result<(), CoreError> {
    let config = Config::load(config_path())?;
    let pool = yukipan_db::connect(&config.database_url).await?;
    yukipan_db::migrate(&pool).await?;
    let store = Store::new(pool);
    let reports = store.reconcile_usage().await?;
    for r in &reports {
        println!(
            "{}: private {} -> {}, images {} -> {}, guest {} -> {}",
            r.username,
            r.private_before,
            r.private_after,
            r.images_before,
            r.images_after,
            r.guest_before,
            r.guest_after
        );
    }
    println!("配额账本对账完成: 共校准 {} 个用户", reports.len());
    Ok(())
}

/// `yukipan user add <用户名>`: 交互式输两遍密码, 建用户 (bootstrap 也走这里)。
pub async fn user_add(username: &str) -> Result<(), CoreError> {
    let config = Config::load(config_path())?;
    let pool = yukipan_db::connect(&config.database_url).await?;
    let store = Store::new(pool);
    let password = rpassword::prompt_password("密码: ")?;
    if password.is_empty() {
        return Err(CoreError::EmptyPassword);
    }
    let confirm = rpassword::prompt_password("确认密码: ")?;
    if password != confirm {
        return Err(CoreError::PasswordMismatch);
    }
    store.create_user(username, &password).await?;
    println!("用户 {username} 已创建");
    Ok(())
}

/// `yukipan user passwd <用户名>`: 交互式重置指定用户密码并清空其所有旧会话。
pub async fn user_passwd(username: &str) -> Result<(), CoreError> {
    let config = Config::load(config_path())?;
    let pool = yukipan_db::connect(&config.database_url).await?;
    yukipan_db::migrate(&pool).await?;
    let store = Store::new(pool);
    let password = rpassword::prompt_password("新密码: ")?;
    if password.is_empty() {
        return Err(CoreError::EmptyPassword);
    }
    let confirm = rpassword::prompt_password("确认新密码: ")?;
    if password != confirm {
        return Err(CoreError::PasswordMismatch);
    }
    let found = store.set_password_by_username(username, &password).await?;
    if !found {
        return Err(CoreError::UserNotFound(username.to_string()));
    }
    println!("用户 {username} 密码已重置，所有旧会话已失效");
    Ok(())
}

/// `yukipan user list`: 列出库内全部用户。
pub async fn user_list() -> Result<(), CoreError> {
    let config = Config::load(config_path())?;
    let pool = yukipan_db::connect(&config.database_url).await?;
    let store = Store::new(pool);
    let users = store.list_users().await?;
    if users.is_empty() {
        println!("暂无用户");
        return Ok(());
    }
    for (u, created_at) in users {
        println!("{}\t{}\t{}", u.id, u.username, created_at.to_rfc3339());
    }
    Ok(())
}

/// tracing 初始化: RUST_LOG 环境变量控制级别 (缺省 info), 紧凑单行无颜色
/// (生产走 journal, 颜色与控制字符都是噪音)。
fn init_tracing() {
    let filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info"));
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_ansi(false)
        .compact()
        .init();
}

/// 配置文件位置: `YUKIPAN_CONFIG` 优先, 否则 `/etc/yukipan/config.toml`。
fn config_path() -> PathBuf {
    if let Some(p) = std::env::var_os("YUKIPAN_CONFIG") {
        return PathBuf::from(p);
    }
    PathBuf::from("/etc/yukipan/config.toml")
}

/// SIGINT 或 SIGTERM 任一到达即返回。
async fn shutdown_signal() {
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        .expect("注册 SIGTERM 处理器失败");
    tokio::select! {
        _ = tokio::signal::ctrl_c() => {}
        _ = term.recv() => {}
    }
}
