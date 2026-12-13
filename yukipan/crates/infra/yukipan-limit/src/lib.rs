//! YukiPan Redis 短时计数: 公开页风暴与登录爆破 (文档第 5 章)。
//!
//! 固定窗口计数: key 首次 INCR 时上 TTL, 窗口从第一次命中算起。
//!
//! 降级策略: Redis 连不上/操作失败时放行 (返回 0 / Ok) 并记日志；
//! 若启动时 Redis 尚未就绪，后台按 30s 冷却自动懒重连，恢复后立即生效。

use std::sync::Arc;
use std::time::{Duration, Instant};

use redis::aio::ConnectionManager;
use thiserror::Error;
use tokio::sync::RwLock;
use tracing::{info, warn};

/// 限流层错误。仅在显式需要时透出; 正常流程走降级放行, 不抛给调用方。
#[derive(Debug, Error)]
pub enum LimitError {
    /// Redis 操作失败。
    #[error("Redis 错误: {0}")]
    Redis(#[from] redis::RedisError),
}

/// INCR + 首次命中上 TTL 的原子 Lua (避免 INCR 后崩溃留下永不过期的 key, 且 0 增量不重置窗口)。
const INCR_LUA: &str = r#"
local delta = tonumber(ARGV[1])
if delta == 0 then
    local cur = redis.call('GET', KEYS[1])
    return cur and tonumber(cur) or 0
end
local c = redis.call('INCRBY', KEYS[1], delta)
if redis.call('PTTL', KEYS[1]) < 0 then
    redis.call('PEXPIRE', KEYS[1], ARGV[2])
end
return c
"#;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(3);
const RECONNECT_COOLDOWN: Duration = Duration::from_secs(30);

#[derive(Debug)]
struct Inner {
    redis_url: Option<String>,
    state: RwLock<ConnState>,
}

#[derive(Debug)]
struct ConnState {
    conn: Option<ConnectionManager>,
    last_attempt: Option<Instant>,
}

/// 固定窗口计数器。Clone 廉价 (内部共享 Arc + ConnectionManager)。
#[derive(Debug, Clone)]
pub struct Limiter {
    inner: Arc<Inner>,
}

impl Limiter {
    /// 连 Redis; 连不上进入降级模式 (warn 告警) 并允许后续按 30s 冷却自动恢复。
    pub async fn connect(redis_url: &str) -> Self {
        let conn = try_connect(redis_url).await;
        Self {
            inner: Arc::new(Inner {
                redis_url: Some(redis_url.to_string()),
                state: RwLock::new(ConnState {
                    conn,
                    last_attempt: Some(Instant::now()),
                }),
            }),
        }
    }

    /// 构造一个永久降级 (全放行) 实例, 测试与无 Redis 环境用。
    pub fn degraded() -> Self {
        Self {
            inner: Arc::new(Inner {
                redis_url: None,
                state: RwLock::new(ConnState {
                    conn: None,
                    last_attempt: None,
                }),
            }),
        }
    }

    async fn get_conn(&self) -> Option<ConnectionManager> {
        {
            let guard = self.inner.state.read().await;
            if let Some(c) = &guard.conn {
                return Some(c.clone());
            }
            if self.inner.redis_url.is_none() {
                return None;
            }
            if let Some(ts) = guard.last_attempt
                && ts.elapsed() < RECONNECT_COOLDOWN
            {
                return None;
            }
        }
        let url = self.inner.redis_url.as_deref()?;
        let mut guard = self.inner.state.write().await;
        if let Some(c) = &guard.conn {
            return Some(c.clone());
        }
        if let Some(ts) = guard.last_attempt
            && ts.elapsed() < RECONNECT_COOLDOWN
        {
            return None;
        }
        guard.last_attempt = Some(Instant::now());
        guard.conn = try_connect(url).await;
        guard.conn.clone()
    }

    /// 探活 Redis 当前是否可用（用于 `/api/health`）。
    pub async fn is_connected(&self) -> bool {
        let Some(mut conn) = self.get_conn().await else {
            return false;
        };
        redis::cmd("PING")
            .query_async::<String>(&mut conn)
            .await
            .is_ok()
    }

    /// 动作前计数 +1, 返回窗口内当前计数; 调用方与阈值比较决定 429。
    pub async fn incr(&self, key: &str, window: Duration) -> u64 {
        self.incr_by(key, 1, window).await
    }

    /// 字节桶: 动作前/后加 amount, 返回窗口内当前总量。
    pub async fn incr_by(&self, key: &str, amount: u64, window: Duration) -> u64 {
        let Some(mut conn) = self.get_conn().await else { return 0 };
        let script = redis::Script::new(INCR_LUA);
        let result: Result<u64, _> = script
            .key(key)
            .arg(amount)
            .arg(window.as_millis() as u64)
            .invoke_async(&mut conn)
            .await;
        match result {
            Ok(n) => n,
            Err(e) => {
                warn!("Redis 计数失败 ({e}), 本次放行");
                0
            }
        }
    }

    /// 只读当前计数 (登录爆破「超阈值拒绝下次尝试」的前置检查)。
    pub async fn get(&self, key: &str) -> u64 {
        let Some(mut conn) = self.get_conn().await else { return 0 };
        match redis::cmd("GET")
            .arg(key)
            .query_async::<Option<String>>(&mut conn)
            .await
        {
            Ok(Some(s)) => s.parse().unwrap_or(0),
            Ok(None) => 0,
            Err(e) => {
                warn!("Redis 读计数失败 ({e}), 本次放行");
                0
            }
        }
    }

    /// key 的剩余生存期 (PTTL); key 不存在/没有 TTL/降级/失败一律 None。
    pub async fn ttl(&self, key: &str) -> Option<Duration> {
        let Some(mut conn) = self.get_conn().await else { return None };
        match redis::cmd("PTTL")
            .arg(key)
            .query_async::<i64>(&mut conn)
            .await
        {
            Ok(ms) if ms > 0 => Some(Duration::from_millis(ms as u64)),
            Ok(_) => None,
            Err(e) => {
                warn!("Redis 读 TTL 失败 ({e})");
                None
            }
        }
    }

    /// 清零 (登录成功后清掉该 IP 的失败计数)。
    pub async fn clear(&self, key: &str) {
        let Some(mut conn) = self.get_conn().await else { return };
        if let Err(e) = redis::cmd("DEL")
            .arg(key)
            .query_async::<()>(&mut conn)
            .await
        {
            warn!("Redis 清计数失败 ({e})");
        }
    }
}

async fn try_connect(redis_url: &str) -> Option<ConnectionManager> {
    match redis::Client::open(redis_url) {
        Ok(client) => match tokio::time::timeout(CONNECT_TIMEOUT, client.get_connection_manager()).await {
            Err(_) => {
                warn!("Redis 连接超时 ({CONNECT_TIMEOUT:?}), 限流暂降级为放行");
                None
            }
            Ok(Err(e)) => {
                warn!("Redis 连接失败 ({e}), 限流暂降级为放行");
                None
            }
            Ok(Ok(conn)) => {
                info!("Redis 已连接, 限流计数生效");
                Some(conn)
            }
        },
        Err(e) => {
            warn!("Redis URL 不合法 ({e}), 限流降级为放行");
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration as D;

    #[tokio::test]
    async fn degraded_passes_through() {
        let l = Limiter::degraded();
        assert!(!l.is_connected().await);
        assert_eq!(l.incr("k", D::from_secs(60)).await, 0);
        assert_eq!(l.incr_by("k", 100, D::from_secs(60)).await, 0);
        assert_eq!(l.get("k").await, 0);
        l.clear("k").await;
    }

    #[tokio::test]
    #[ignore = "需要真实 Redis, 设 YUKIPAN_TEST_REDIS_URL 后加 --ignored 跑"]
    async fn incr_and_window() {
        let url = std::env::var("YUKIPAN_TEST_REDIS_URL").expect("缺少 YUKIPAN_TEST_REDIS_URL");
        let l = Limiter::connect(&url).await;
        assert!(l.is_connected().await);
        let key = format!("test:{}", uuid::Uuid::new_v4());
        assert_eq!(l.incr(&key, D::from_secs(60)).await, 1);
        assert_eq!(l.incr(&key, D::from_secs(60)).await, 2);
        assert_eq!(l.incr_by(&key, 8, D::from_secs(60)).await, 10);
        assert_eq!(l.get(&key).await, 10);
        let ttl = l.ttl(&key).await.expect("key 有 TTL");
        assert!(ttl.as_secs() <= 60 && ttl.as_millis() > 0);
        l.clear(&key).await;
        assert_eq!(l.get(&key).await, 0);
        assert_eq!(l.ttl(&key).await, None);
    }
}
