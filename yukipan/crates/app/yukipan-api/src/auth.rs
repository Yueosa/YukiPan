//! 登录/登出/会话查询与鉴权提取器。

use std::time::Duration;

use axum::Json;
use axum::extract::{FromRequestParts, State};
use axum::http::HeaderMap;
use axum::http::request::Parts;
use axum_extra::extract::cookie::{Cookie, CookieJar, SameSite};
use chrono::{DateTime, Duration as ChronoDuration, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;
use yukipan_store::User;

use crate::AppState;
use crate::error::ApiError;
use crate::util::{MaybeConnectInfo, client_ip, too_many};
use crate::wire::Envelope;

/// 会话 cookie 名。
pub const SESSION_COOKIE: &str = "yukipan_session";


/// 登录/会话返回的用户视图。
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct UserInfo {
    pub id: Uuid,
    pub username: String,
}

impl From<User> for UserInfo {
    fn from(u: User) -> Self {
        Self {
            id: u.id,
            username: u.username,
        }
    }
}

/// `POST /api/auth/login` 入参。
#[derive(Debug, Deserialize)]
pub struct LoginReq {
    username: String,
    password: String,
}

/// `POST /api/auth/login` — 成功 Set-Cookie + 用户信息; 失败不区分用户名/密码。
/// 爆破计数 (文档第 5 章): 按 IP 记失败, 超阈值 429, 登录成功清零。
pub async fn login(
    State(state): State<AppState>,
    headers: HeaderMap,
    connect_info: MaybeConnectInfo,
    jar: CookieJar,
    Json(req): Json<LoginReq>,
) -> Result<(CookieJar, Json<Envelope<UserInfo>>), ApiError> {
    if req.username.is_empty() || req.password.is_empty() {
        return Err(ApiError::bad_request("用户名和密码不能为空"));
    }
    let ip = client_ip(&headers, connect_info.0);
    let fail_key = format!("login:fail:{ip}");
    // 「动作后记录, 超阈值拒绝下次尝试」: 先查后验。阈值/窗口走 config [auth]。
    if state.limiter.get(&fail_key).await >= state.config.auth.login_fail_max {
        return Err(too_many(&state.limiter, &fail_key, "失败次数过多").await);
    }
    let user = state
        .store
        .verify_login(&req.username, &req.password)
        .await?;
    let Some(user) = user else {
        state
            .limiter
            .incr(&fail_key, Duration::from_secs(state.config.auth.login_fail_window_secs))
            .await;
        return Err(ApiError::unauthorized("用户名或密码错误"));
    };
    state.limiter.clear(&fail_key).await;
    let ttl = ChronoDuration::hours(state.config.session_ttl_hours as i64);
    let ua = headers
        .get(axum::http::header::USER_AGENT)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .chars()
        .take(256)
        .collect::<String>();
    let token = state
        .store
        .create_session_with_meta(user.id, ttl, &ip.to_string(), &ua)
        .await?;
    let max_age_secs = state.config.session_ttl_hours.saturating_mul(3600);
    // HttpOnly + SameSite=Lax 挡 XSS 取 cookie 与跨站携带; 带 Max-Age 避免关闭浏览器即掉登录。
    let cookie = Cookie::parse(format!(
        "{SESSION_COOKIE}={token}; Path=/api; HttpOnly; Secure; SameSite=Lax; Max-Age={max_age_secs}"
    ))
    .unwrap_or_else(|_| {
        Cookie::build((SESSION_COOKIE, token.to_string()))
            .path("/api")
            .http_only(true)
            .secure(true)
            .same_site(SameSite::Lax)
            .build()
    });
    Ok((jar.add(cookie), Json(Envelope::ok(user.into()))))
}

/// 从请求头提取会话令牌: 优先 Cookie (`yukipan_session`), 其次 `Authorization: Bearer <uuid>`
/// (供原生/移动端客户端直连使用, 走同一张 sessions 表)。
fn extract_session_token(headers: &HeaderMap, jar: &CookieJar) -> Option<Uuid> {
    if let Some(token) = jar
        .get(SESSION_COOKIE)
        .and_then(|c| Uuid::parse_str(c.value()).ok())
    {
        return Some(token);
    }
    headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.strip_prefix("Bearer ").or_else(|| s.strip_prefix("bearer ")))
        .and_then(|raw| Uuid::parse_str(raw.trim()).ok())
}

/// `POST /api/auth/logout` — 有没有会话都成功, 顺带清 cookie。
pub async fn logout(
    State(state): State<AppState>,
    headers: HeaderMap,
    jar: CookieJar,
) -> Result<(CookieJar, Json<Envelope<()>>), ApiError> {
    if let Some(token) = extract_session_token(&headers, &jar) {
        state.store.delete_session(token).await?;
    }
    let removal = Cookie::build((SESSION_COOKIE, "")).path("/api").build();
    Ok((jar.remove(removal), Json(Envelope::ok(()))))
}

/// `GET /api/auth/me` — 要登录。
pub async fn me(user: AuthUser) -> Json<Envelope<UserInfo>> {
    Json(Envelope::ok(user.0.into()))
}

#[derive(Debug, Deserialize)]
pub struct ChangePasswordReq {
    old_password: String,
    new_password: String,
    revoke_others: Option<bool>,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct ChangePasswordResp {
    pub revoked_others: u64,
}

/// `POST /api/auth/password` — 修改当前登录账号密码（校验旧密码，可选吊销其他设备会话）。
pub async fn change_password(
    sess: AuthSession,
    State(state): State<AppState>,
    Json(req): Json<ChangePasswordReq>,
) -> Result<Json<Envelope<ChangePasswordResp>>, ApiError> {
    if req.old_password.is_empty() {
        return Err(ApiError::bad_request("请输入当前密码"));
    }
    if req.new_password.len() < 6 {
        return Err(ApiError::bad_request("新密码长度至少 6 位"));
    }
    if req.new_password.len() > 256 {
        return Err(ApiError::bad_request("新密码过长"));
    }
    let ok = state
        .store
        .verify_login(&sess.user.username, &req.old_password)
        .await?
        .is_some();
    if !ok {
        return Err(ApiError::bad_request("当前密码不正确"));
    }
    state
        .store
        .update_password(sess.user.id, &req.new_password)
        .await?;
    let revoked_others = if req.revoke_others.unwrap_or(true) {
        state
            .store
            .revoke_other_sessions(sess.user.id, sess.token)
            .await?
    } else {
        0
    };
    Ok(Json(Envelope::ok(ChangePasswordResp { revoked_others })))
}

/// 活跃登录会话视图（前端设备管理用）。
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct SessionView {
    pub id: Uuid,
    pub ip_address: String,
    pub user_agent: String,
    pub created_at: DateTime<Utc>,
    pub last_seen_at: DateTime<Utc>,
    pub expires_at: DateTime<Utc>,
    pub is_current: bool,
}

/// `GET /api/auth/sessions` — 列出当前账号全部未过期登录会话。
pub async fn list_sessions(
    sess: AuthSession,
    State(state): State<AppState>,
) -> Result<Json<Envelope<Vec<SessionView>>>, ApiError> {
    let items = state
        .store
        .list_sessions(sess.user.id)
        .await?
        .into_iter()
        .map(|s| SessionView {
            is_current: s.id == sess.token,
            id: s.id,
            ip_address: s.ip_address,
            user_agent: s.user_agent,
            created_at: s.created_at,
            last_seen_at: s.last_seen_at,
            expires_at: s.expires_at,
        })
        .collect();
    Ok(Json(Envelope::ok(items)))
}

#[derive(Debug, Deserialize)]
pub struct RevokeSessionReq {
    id: Option<Uuid>,
    others_only: Option<bool>,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct RevokeSessionResp {
    pub revoked: u64,
}

/// `POST /api/auth/sessions/revoke` — 注销指定设备会话或除当前外全部其他设备会话。
pub async fn revoke_session(
    sess: AuthSession,
    State(state): State<AppState>,
    Json(req): Json<RevokeSessionReq>,
) -> Result<Json<Envelope<RevokeSessionResp>>, ApiError> {
    if req.others_only.unwrap_or(false) {
        let revoked = state
            .store
            .revoke_other_sessions(sess.user.id, sess.token)
            .await?;
        return Ok(Json(Envelope::ok(RevokeSessionResp { revoked })));
    }
    let Some(id) = req.id else {
        return Err(ApiError::bad_request("请指定要注销的会话"));
    };
    let ok = state.store.revoke_session(sess.user.id, id).await?;
    if !ok {
        return Err(ApiError::not_found("会话不存在或已失效"));
    }
    Ok(Json(Envelope::ok(RevokeSessionResp { revoked: 1 })))
}

/// 可选鉴权检查 (供 SSE `/api/events` 与公开视图判定连接是否已登录，异常一律视作未登录)。
pub async fn is_authenticated(state: &AppState, headers: &HeaderMap) -> bool {
    let jar = CookieJar::from_headers(headers);
    let Some(token) = extract_session_token(headers, &jar) else {
        return false;
    };
    matches!(state.store.resolve_session(token).await, Ok(Some(_)))
}

/// 鉴权提取器（附带当前会话令牌）：供改密、会话列表与远程踢人接口使用。
pub struct AuthSession {
    pub user: User,
    pub token: Uuid,
}

impl FromRequestParts<AppState> for AuthSession {
    type Rejection = ApiError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let jar = CookieJar::from_headers(&parts.headers);
        let token = extract_session_token(&parts.headers, &jar)
            .ok_or_else(|| ApiError::unauthorized("未登录"))?;
        let user = state
            .store
            .resolve_session(token)
            .await?
            .ok_or_else(|| ApiError::unauthorized("未登录或会话已过期"))?;
        Ok(Self { user, token })
    }
}

/// 鉴权提取器: 无 cookie / Bearer 令牌非法 / 会话过期一律 401。
pub struct AuthUser(pub User);

impl FromRequestParts<AppState> for AuthUser {
    type Rejection = ApiError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let sess = AuthSession::from_request_parts(parts, state).await?;
        Ok(Self(sess.user))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderValue;

    #[test]
    fn extract_token_cookie_and_bearer() {
        let u1 = Uuid::new_v4();
        let u2 = Uuid::new_v4();
        let mut h = HeaderMap::new();
        h.insert(
            axum::http::header::AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {u1}")).unwrap(),
        );
        let jar = CookieJar::from_headers(&h);
        assert_eq!(extract_session_token(&h, &jar), Some(u1));

        // Cookie 优先于 Bearer
        h.insert(
            axum::http::header::COOKIE,
            HeaderValue::from_str(&format!("{SESSION_COOKIE}={u2}")).unwrap(),
        );
        let jar2 = CookieJar::from_headers(&h);
        assert_eq!(extract_session_token(&h, &jar2), Some(u2));

        // 非法 Bearer 忽略
        let mut bad = HeaderMap::new();
        bad.insert(
            axum::http::header::AUTHORIZATION,
            HeaderValue::from_static("Bearer not-a-uuid"),
        );
        assert_eq!(extract_session_token(&bad, &CookieJar::new()), None);
    }
}
