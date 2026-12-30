//! The routes of docs/protocol.md "Account transfer v2": the device with the account opens, reads,
//! seals and cancels its rendezvous with signed requests; the new device, which has no account yet,
//! joins and fetches unsigned. Refusals on the two unsigned routes are limited per caller's address
//! and for all callers together: that guards the open routes, it is not a quota.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use axum::Json;
use axum::body::Bytes;
use axum::Extension;
use axum::extract::{ConnectInfo, OriginalUri, Path, Query, State};
use axum::http::{HeaderMap, Method, StatusCode};
use serde_json::{Value, json};

use super::{ApiError, AppState, verify_active_signed_request};
use crate::store::{TransferJoin, TransferSeal};

/// Refusals one address may get in a window.
const REFUSALS_PER_ADDRESS: u32 = 20;
/// Refusals all callers together may get in a window.
const REFUSALS_IN_ALL: u32 = 600;
const REFUSAL_WINDOW: Duration = Duration::from_secs(60);

/// A fixed window of refused unsigned transfer requests, per address and in all.
pub(super) struct TransferAttempts {
    per_address: u32,
    in_all: u32,
    window: Duration,
    state: Mutex<AttemptWindow>,
}

struct AttemptWindow {
    started: Instant,
    by_address: HashMap<String, u32>,
    total: u32,
}

impl TransferAttempts {
    pub(super) fn new() -> Self {
        Self::with_limits(REFUSALS_PER_ADDRESS, REFUSALS_IN_ALL, REFUSAL_WINDOW)
    }

    fn with_limits(per_address: u32, in_all: u32, window: Duration) -> Self {
        Self {
            per_address,
            in_all,
            window,
            state: Mutex::new(AttemptWindow { started: Instant::now(), by_address: HashMap::new(), total: 0 }),
        }
    }

    fn current(&self, now: Instant) -> std::sync::MutexGuard<'_, AttemptWindow> {
        let mut state = self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if now.duration_since(state.started) >= self.window {
            *state = AttemptWindow { started: now, by_address: HashMap::new(), total: 0 };
        }
        state
    }

    /// `Some(seconds to wait)` when `address`, or everybody, has had all its refusals this window.
    fn waits(&self, address: &str, now: Instant) -> Option<u64> {
        let state = self.current(now);
        let full = state.total >= self.in_all || state.by_address.get(address).copied().unwrap_or(0) >= self.per_address;
        full.then(|| (self.window.saturating_sub(now.duration_since(state.started))).as_secs().max(1))
    }

    fn refused(&self, address: &str, now: Instant) {
        let mut state = self.current(now);
        state.total += 1;
        *state.by_address.entry(address.to_string()).or_insert(0) += 1;
    }
}

/// The caller's address: the last hop of `X-Forwarded-For` (the one the broker's proxy adds), else
/// the connection's peer.
fn caller_address(headers: &HeaderMap, peer: Option<SocketAddr>) -> String {
    headers
        .get("x-forwarded-for")
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.rsplit(',').map(str::trim).find(|hop| !hop.is_empty()))
        .map(str::to_string)
        .or_else(|| peer.map(|peer| peer.ip().to_string()))
        .unwrap_or_else(|| "unknown".to_string())
}

/// Runs an unsigned route for `address` under the limit: a refusal counts, a success does not.
fn limited<T>(state: &AppState, address: &str, run: impl FnOnce() -> Result<T, ApiError>) -> Result<T, ApiError> {
    if let Some(retry_after) = state.transfer_attempts.waits(address, Instant::now()) {
        return Err(ApiError {
            status: StatusCode::TOO_MANY_REQUESTS,
            message: "too_many_attempts".to_string(),
            extra: None,
        }
        .with("retry_after", Value::from(retry_after)));
    }
    let result = run();
    if let Err(error) = &result
        && matches!(
            error.status,
            StatusCode::BAD_REQUEST | StatusCode::FORBIDDEN | StatusCode::NOT_FOUND | StatusCode::CONFLICT | StatusCode::GONE
        )
    {
        state.transfer_attempts.refused(address, Instant::now());
    }
    result
}

/// `POST /v1/transfers`.
pub(super) async fn open_transfer(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<Value>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let opened = state.broker.open_transfer(&signed.account_id, &signed.device_id)?;
    Ok(Json(json!(opened)))
}

/// `GET /v1/transfers/{id}`.
pub(super) async fn read_transfer(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(transfer_id): Path<String>,
    body: Bytes,
) -> Result<Json<Value>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let status = state.broker.transfer_status(&signed.account_id, &signed.device_id, &transfer_id)?;
    Ok(Json(json!(status)))
}

/// `DELETE /v1/transfers/{id}`.
pub(super) async fn cancel_transfer(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(transfer_id): Path<String>,
    body: Bytes,
) -> Result<Json<Value>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    state.broker.cancel_transfer(&signed.account_id, &signed.device_id, &transfer_id)?;
    Ok(Json(json!({"state": "cancelled"})))
}

/// `PUT /v1/transfers/{id}/payload`.
pub(super) async fn seal_transfer(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(transfer_id): Path<String>,
    body: Bytes,
) -> Result<Json<Value>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let seal: TransferSeal = serde_json::from_slice(&body)?;
    state.broker.seal_transfer(&signed.account_id, &signed.device_id, &transfer_id, seal)?;
    Ok(Json(json!({"state": "sealed"})))
}

/// `POST /v1/transfers/{id}/join`, unsigned.
pub(super) async fn join_transfer(
    State(state): State<AppState>,
    peer: Option<Extension<ConnectInfo<SocketAddr>>>,
    headers: HeaderMap,
    Path(transfer_id): Path<String>,
    body: Bytes,
) -> Result<Json<Value>, ApiError> {
    let address = caller_address(&headers, peer.map(|Extension(ConnectInfo(peer))| peer));
    limited(&state, &address, || {
        let join: TransferJoin = serde_json::from_slice(&body)?;
        Ok(Json(json!(state.broker.join_transfer(&transfer_id, join)?)))
    })
}

/// `GET /v1/transfers/{id}/payload?token=`, unsigned.
pub(super) async fn fetch_transfer_payload(
    State(state): State<AppState>,
    peer: Option<Extension<ConnectInfo<SocketAddr>>>,
    headers: HeaderMap,
    Path(transfer_id): Path<String>,
    Query(query): Query<HashMap<String, String>>,
) -> Result<Json<Value>, ApiError> {
    let address = caller_address(&headers, peer.map(|Extension(ConnectInfo(peer))| peer));
    limited(&state, &address, || {
        let payload = state.broker.fetch_transfer_payload(&transfer_id, query.get("token").map(String::as_str))?;
        Ok(Json(json!(payload)))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_address_is_the_proxys_last_hop_else_the_peer() {
        let mut headers = HeaderMap::new();
        let peer: SocketAddr = "192.0.2.1:4000".parse().unwrap();
        assert_eq!(caller_address(&headers, Some(peer)), "192.0.2.1");
        assert_eq!(caller_address(&headers, None), "unknown");
        headers.insert("x-forwarded-for", "203.0.113.9, 198.51.100.2 ".parse().unwrap());
        assert_eq!(caller_address(&headers, Some(peer)), "198.51.100.2");
    }

    #[test]
    fn everybody_together_has_a_limit_too() {
        let attempts = TransferAttempts::with_limits(20, 3, Duration::from_secs(60));
        let now = Instant::now();
        for address in ["a", "b", "c"] {
            assert_eq!(attempts.waits(address, now), None);
            attempts.refused(address, now);
        }
        assert!(attempts.waits("d", now).is_some());
        // A new window starts over.
        assert_eq!(attempts.waits("d", now + Duration::from_secs(61)), None);
    }
}
