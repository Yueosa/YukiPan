//! 轻量 SSE 多端实时同步通道 (`GET /api/events`)。
//!
//! 任意写接口（图床/私有/访客/配额变更）完成后通过内存广播总线发一条极轻量 JSON 事件，
//! Web 与 Flutter 客户端收到后静默局部刷新对应视图；未登录客户端仅收到公开 `photos` 事件，
//! 零私有元数据暴露。

use std::convert::Infallible;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use axum::extract::State;
use axum::http::HeaderMap;
use axum::response::IntoResponse;
use axum::response::sse::{Event, KeepAlive, Sse};
use chrono::Utc;
use serde::Serialize;
use tokio::sync::{broadcast, mpsc};
use tokio_stream::wrappers::ReceiverStream;

use crate::AppState;
use crate::auth;

/// 单条同步广播事件。
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct SyncEvent {
    pub seq: u64,
    /// `"photos"` | `"files"` | `"guest"` | `"quota"`
    pub space: &'static str,
    pub action: &'static str,
    pub ts: i64,
}

/// 进程内轻量事件广播总线。
#[derive(Clone)]
pub struct EventBus {
    tx: broadcast::Sender<SyncEvent>,
    seq: Arc<AtomicU64>,
}

impl Default for EventBus {
    fn default() -> Self {
        Self::new()
    }
}

impl EventBus {
    pub fn new() -> Self {
        let (tx, _) = broadcast::channel(256);
        Self {
            tx,
            seq: Arc::new(AtomicU64::new(0)),
        }
    }

    pub fn current_seq(&self) -> u64 {
        self.seq.load(Ordering::Relaxed)
    }

    pub fn emit(&self, space: &'static str, action: &'static str) -> u64 {
        let seq = self.seq.fetch_add(1, Ordering::Relaxed) + 1;
        let _ = self.tx.send(SyncEvent {
            seq,
            space,
            action,
            ts: Utc::now().timestamp(),
        });
        seq
    }

    pub fn subscribe(&self) -> broadcast::Receiver<SyncEvent> {
        self.tx.subscribe()
    }
}

/// `GET /api/events` — SSE 实时同步流 (25s 心跳保活)。
/// 已登录连接接收全空间变更；未登录连接仅接收公开 `photos` 空间事件。
pub async fn stream(State(state): State<AppState>, headers: HeaderMap) -> impl IntoResponse {
    let authed = auth::is_authenticated(&state, &headers).await;
    let mut bcast = state.events.subscribe();
    let initial_seq = state.events.current_seq();
    let events_bus = state.events.clone();

    let (tx, rx) = mpsc::channel::<Result<Event, Infallible>>(64);
    tokio::spawn(async move {
        let ready_payload = serde_json::json!({
            "seq": initial_seq,
            "authed": authed,
        })
        .to_string();
        if tx
            .send(Ok(Event::default().event("ready").data(ready_payload)))
            .await
            .is_err()
        {
            return;
        }
        loop {
            match bcast.recv().await {
                Ok(ev) => {
                    if !authed && ev.space != "photos" {
                        continue;
                    }
                    let Ok(payload) = serde_json::to_string(&ev) else {
                        continue;
                    };
                    let sse_ev = Event::default()
                        .event("sync")
                        .id(ev.seq.to_string())
                        .data(payload);
                    if tx.send(Ok(sse_ev)).await.is_err() {
                        break;
                    }
                }
                Err(broadcast::error::RecvError::Lagged(_)) => {
                    let payload = serde_json::json!({
                        "seq": events_bus.current_seq(),
                    })
                    .to_string();
                    if tx
                        .send(Ok(Event::default().event("resync").data(payload)))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                Err(broadcast::error::RecvError::Closed) => break,
            }
        }
    });

    let sse = Sse::new(ReceiverStream::new(rx)).keep_alive(
        KeepAlive::new()
            .interval(Duration::from_secs(25))
            .text("ping"),
    );
    (
        [(
            axum::http::header::HeaderName::from_static("x-accel-buffering"),
            "no",
        )],
        sse,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn event_bus_increments_seq_and_delivers() {
        let bus = EventBus::new();
        let mut rx = bus.subscribe();
        assert_eq!(bus.current_seq(), 0);
        let s1 = bus.emit("photos", "upload");
        let s2 = bus.emit("files", "mkdir");
        assert_eq!((s1, s2), (1, 2));
        let e1 = rx.recv().await.unwrap();
        let e2 = rx.recv().await.unwrap();
        assert_eq!(e1.seq, 1);
        assert_eq!(e1.space, "photos");
        assert_eq!(e2.seq, 2);
        assert_eq!(e2.space, "files");
    }
}
