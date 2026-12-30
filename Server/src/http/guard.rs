//! What runs before a handler reads a request's body (docs/protocol.md "Limits"): the credential
//! the headers carry is checked first, so nobody without an account makes the broker buffer a
//! message or a file; the routes that take big bodies are limited in number at once; every
//! request has a deadline; a raw upload streams to disk and is hashed on the way.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use axum::body::Body;
use axum::extract::{MatchedPath, Request, State};
use axum::http::{HeaderMap, Method, StatusCode, header};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use http_body_util::{BodyExt, Limited};
use tower_http::timeout::TimeoutBody;
use ring::rand::{SecureRandom, SystemRandom};
use sha2::{Digest, Sha256};
use tokio::io::AsyncWriteExt;
use tokio::sync::Semaphore;

use super::{
    ADMIN_TOKEN_HEADER, ApiError, AppState, bearer_token, parse_signed_headers, received_at,
    verify_admin_request, verify_bot_token,
};
use crate::store::{Broker, BrokerError, Ciphertext, REQUEST_MAX_TRANSFER_SECONDS, create_private};

/// A request without any credential reads at most this much of its body: the handler refuses it
/// whatever the body says, unless it is one of `PUBLIC_BODY_ROUTES`.
pub(super) const UNAUTHENTICATED_BODY_LIMIT: usize = 64 * 1024;

/// The routes that take a body from anyone: registration (its own checks come first,
/// docs/protocol.md "Invites").
const PUBLIC_BODY_ROUTES: &[(Method, &str)] = &[(Method::POST, "/v1/accounts")];

/// The routes whose bodies are big (messages carry legacy inline attachments; files): at most
/// TAO_LARGE_BODY_CONCURRENCY of them at once, each with the whole transfer time.
pub(super) const LARGE_BODY_ROUTES: &[&str] = &[
    "/v1/messages",
    "/v1/delegated-messages",
    "/v1/groups/{group_id}/messages",
    "/v1/saved-messages",
    "/v1/files",
    "/v1/files/raw/{recipient}",
    "/v1/bot-api/files",
    "/v1/bot-api/files/raw/{recipient}",
    "/v1/bot-api/messages",
];

/// Routes that may run long on the broker's side, past the ordinary deadline: a backup, a walk
/// of the file store, a provider's completion (up to its own 130 s).
pub(super) const SLOW_ROUTES: &[&str] = &[
    "/v1/admin/backup",
    "/v1/server-admin/files/scan",
    // The Server Admin app's `files.scan` command runs the same walk.
    "/v1/mini-apps/{instance_id}/events",
    "/v1/ai/complete",
];

/// TAO_REQUEST_TIMEOUT_SECONDS: an ordinary request's deadline. The longest long poll asks for
/// 60 s (`GET /v1/bot-api/updates?wait=`), the live socket answers its upgrade at once.
pub(super) const DEFAULT_REQUEST_TIMEOUT: Duration = Duration::from_secs(120);
/// TAO_LARGE_BODY_CONCURRENCY: big-body requests at once.
pub(super) const DEFAULT_LARGE_BODY_CONCURRENCY: usize = 16;
/// A big-body request waits this long for its turn, then is told to come back (503).
const LARGE_BODY_QUEUE_WAIT: Duration = Duration::from_secs(30);
/// A body that sends nothing this long (between two of its chunks) is given up.
pub(super) const BODY_IDLE_TIMEOUT: Duration = Duration::from_secs(60);

/// How long a request may take and whether it waits for a big-body slot, by its route.
pub(super) struct RouteLimits {
    request_timeout: Duration,
    large_bodies: Arc<Semaphore>,
    queue_wait: Duration,
}

impl RouteLimits {
    pub(super) fn from_env() -> Self {
        Self::new(
            request_timeout_from_env(),
            large_body_concurrency_from_env(),
            LARGE_BODY_QUEUE_WAIT,
        )
    }

    pub(super) fn new(request_timeout: Duration, large_bodies: usize, queue_wait: Duration) -> Self {
        Self {
            request_timeout,
            large_bodies: Arc::new(Semaphore::new(large_bodies.max(1))),
            queue_wait,
        }
    }

    /// The deadline of a request to `route` (its template).
    pub(super) fn deadline(&self, route: Option<&str>) -> Duration {
        match route {
            Some(route) if LARGE_BODY_ROUTES.contains(&route) || SLOW_ROUTES.contains(&route) => {
                Duration::from_secs(REQUEST_MAX_TRANSFER_SECONDS as u64)
            }
            _ => self.request_timeout,
        }
    }
}

/// TAO_REQUEST_TIMEOUT_SECONDS in effect: whole seconds from 1, else the default.
pub(super) fn request_timeout_from_env() -> Duration {
    positive_env("TAO_REQUEST_TIMEOUT_SECONDS")
        .map(Duration::from_secs)
        .unwrap_or(DEFAULT_REQUEST_TIMEOUT)
}

/// TAO_LARGE_BODY_CONCURRENCY in effect: a whole number from 1, else the default.
pub(super) fn large_body_concurrency_from_env() -> usize {
    positive_env("TAO_LARGE_BODY_CONCURRENCY")
        .map(|value| value as usize)
        .unwrap_or(DEFAULT_LARGE_BODY_CONCURRENCY)
}

fn positive_env(name: &str) -> Option<u64> {
    std::env::var(name)
        .ok()
        .and_then(|value| value.trim().parse::<u64>().ok())
        .filter(|value| *value > 0)
}

fn route_of(request: &Request) -> Option<&str> {
    request
        .extensions()
        .get::<MatchedPath>()
        .map(MatchedPath::as_str)
}

/// The deadline, and for a big body its turn. Runs inside `authenticate_before_body`, so a
/// request without a working credential never takes a turn.
pub(super) async fn limit_route(
    State(limits): State<Arc<RouteLimits>>,
    request: Request,
    next: Next,
) -> Response {
    let route = route_of(&request).map(str::to_string);
    let deadline = limits.deadline(route.as_deref());
    let has_body = request
        .extensions()
        .get::<BodyPresence>()
        .map_or_else(|| has_body(&request), |presence| presence.0);
    let large = route
        .as_deref()
        .is_some_and(|route| LARGE_BODY_ROUTES.contains(&route))
        && has_body;
    let _turn = if large {
        match tokio::time::timeout(limits.queue_wait, limits.large_bodies.clone().acquire_owned())
            .await
        {
            Ok(Ok(turn)) => Some(turn),
            _ => {
                return ApiError {
                    status: StatusCode::SERVICE_UNAVAILABLE,
                    message: "server busy".to_string(),
                    extra: None,
                }
                .with("retry_after", serde_json::Value::from(5))
                .into_response();
            }
        }
    } else {
        None
    };
    match tokio::time::timeout(deadline, next.run(request)).await {
        Ok(response) => response,
        Err(_) => ApiError {
            status: StatusCode::REQUEST_TIMEOUT,
            message: "request timed out".to_string(),
            extra: None,
        }
        .into_response(),
    }
}

/// What `authenticate_before_body` saw before it wrapped the body (a wrapped body no longer says
/// whether it is empty).
#[derive(Clone, Copy)]
struct BodyPresence(bool);

/// Whether the request may carry a body: anything but one known to be empty.
fn has_body(request: &Request) -> bool {
    use axum::body::HttpBody;
    request.body().size_hint().exact() != Some(0)
}

/// The credential a request's headers carry, in the order the handlers look for them.
#[derive(Debug, PartialEq, Eq)]
enum Credential {
    /// `x-tao-admin-token`: the admin token routes, and the routes that take it beside a
    /// signature (the Server Admin routes, `GET /v1/server-info/stats`).
    Admin,
    /// The signed request headers (docs/protocol.md "Signed Requests").
    Signed,
    /// A bot's bearer token (docs/protocol.md "Bot API").
    Bot,
    None,
}

fn credential(headers: &HeaderMap) -> Credential {
    if headers.contains_key(ADMIN_TOKEN_HEADER) {
        Credential::Admin
    } else if headers.contains_key("x-tao-account-id") || headers.contains_key("x-tao-signature") {
        Credential::Signed
    } else if bearer_token(headers).is_ok() {
        Credential::Bot
    } else {
        Credential::None
    }
}

/// docs/protocol.md "Limits": a request with a body is refused on its headers alone when they
/// cannot be right — a signed request whose account is unknown or deleted, whose device is not
/// active or whose clock is off, a bot token or admin token that is wrong — before a byte of
/// the body is read, with the answer the handler would have given. The signature, which covers
/// the body, is still checked by the handler once the body is in. A request with no credential
/// at all reads at most `UNAUTHENTICATED_BODY_LIMIT` of it (`413` past that), but on the public
/// routes. Every body is given up when it stalls for `BODY_IDLE_TIMEOUT`.
pub(super) async fn authenticate_before_body(
    State(state): State<AppState>,
    mut request: Request,
    next: Next,
) -> Response {
    let present = has_body(&request);
    request.extensions_mut().insert(BodyPresence(present));
    if !present {
        return next.run(request).await;
    }
    let request = request.map(|body| Body::new(TimeoutBody::new(BODY_IDLE_TIMEOUT, body)));
    let route = route_of(&request);
    let public = route.is_some_and(|route| {
        PUBLIC_BODY_ROUTES
            .iter()
            .any(|(method, template)| method == request.method() && *template == route)
    });
    if public {
        return next.run(request).await;
    }
    let headers = request.headers();
    let checked = match credential(headers) {
        Credential::Admin => verify_admin_request(&state, headers),
        Credential::Signed => precheck_signed(&state, &request),
        Credential::Bot => verify_bot_token(&state, headers).map(|_| ()),
        Credential::None => {
            let request =
                request.map(|body| Body::new(Limited::new(body, UNAUTHENTICATED_BODY_LIMIT)));
            return next.run(request).await;
        }
    };
    match checked {
        Ok(()) => next.run(request).await,
        Err(error) => error.into_response(),
    }
}

fn precheck_signed(state: &AppState, request: &Request) -> Result<(), ApiError> {
    let signed = parse_signed_headers(request.headers())?;
    // `POST /v1/devices` adds the very device it is signed for, which is not active yet.
    let adds_device =
        request.method() == Method::POST && route_of(request) == Some("/v1/devices");
    state
        .broker
        .precheck_signed_request(&signed, !adds_device, received_at(request.headers()))?;
    Ok(())
}

/// A raw upload's body on disk (docs/protocol.md "Opaque file transport"): written to the staging
/// directory as it arrives, counted and hashed on the way, never held whole. Dropped — refused,
/// failed, cancelled or stored — it deletes its file; a stored blob is a hard link of its own.
pub(super) struct StagedBody {
    path: PathBuf,
    size: usize,
    sha256: String,
}

impl StagedBody {
    pub(super) fn sha256(&self) -> &str {
        &self.sha256
    }

    pub(super) fn ciphertext(&self) -> Ciphertext<'_> {
        Ciphertext::Staged {
            path: &self.path,
            size: self.size,
            sha256: &self.sha256,
        }
    }
}

impl Drop for StagedBody {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

fn declared_length(headers: &HeaderMap) -> Option<u64> {
    headers
        .get(header::CONTENT_LENGTH)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.trim().parse().ok())
}

/// Streams `body` to a new staged file: `413` as soon as it is (or says it will be) longer than
/// the broker's file maximum, `400` when it breaks off.
pub(super) async fn stage_body(
    broker: &Broker,
    headers: &HeaderMap,
    body: Body,
) -> Result<StagedBody, ApiError> {
    let limit = broker.raw_file_body_limit();
    if declared_length(headers).is_some_and(|length| length > limit as u64) {
        return Err(ApiError::broker(BrokerError::FileTooLarge));
    }
    let mut name = [0u8; 16];
    SystemRandom::new()
        .fill(&mut name)
        .map_err(|_| ApiError::broker(BrokerError::Storage("no randomness".to_string())))?;
    let name: String = name.iter().map(|byte| format!("{byte:02x}")).collect();
    let path = broker.staging_directory()?.join(format!("{name}.tmp"));
    let file = create_private(&path)?;
    // From here on the file is deleted however this ends.
    let mut staged = StagedBody {
        path,
        size: 0,
        sha256: String::new(),
    };
    let storage = |error: std::io::Error| ApiError::broker(BrokerError::Storage(error.to_string()));
    let mut file = tokio::fs::File::from_std(file);
    let mut hasher = Sha256::new();
    let mut body = body;
    while let Some(frame) = body.frame().await {
        let frame = frame.map_err(|_| ApiError {
            status: StatusCode::BAD_REQUEST,
            message: "the request body could not be read".to_string(),
            extra: None,
        })?;
        let Ok(data) = frame.into_data() else {
            continue;
        };
        staged.size += data.len();
        if staged.size > limit {
            return Err(ApiError::broker(BrokerError::FileTooLarge));
        }
        hasher.update(&data);
        file.write_all(&data).await.map_err(storage)?;
    }
    file.flush().await.map_err(storage)?;
    file.sync_all().await.map_err(storage)?;
    drop(file);
    staged.sha256 = hasher
        .finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    Ok(staged)
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::{Credential, LARGE_BODY_ROUTES, RouteLimits, SLOW_ROUTES, credential};

    #[test]
    fn every_listed_route_exists() {
        // The lists name routes by template: one that drifted from the router would silently
        // lose its limits.
        let router = include_str!("../http.rs");
        for route in LARGE_BODY_ROUTES.iter().chain(SLOW_ROUTES) {
            assert!(router.contains(&format!("\"{route}\"")), "{route} is not a route");
        }
    }

    #[test]
    fn a_request_known_to_be_empty_has_no_body() {
        use axum::body::Body;
        use axum::http::Request;
        assert!(!super::has_body(&Request::new(Body::empty())));
        assert!(super::has_body(&Request::new(Body::from("x"))));
    }

    #[test]
    fn big_bodies_and_slow_routes_get_the_transfer_time() {
        let limits = RouteLimits::new(Duration::from_secs(120), 4, Duration::from_secs(1));
        assert_eq!(limits.deadline(Some("/v1/files/raw/{recipient}")), Duration::from_secs(3600));
        assert_eq!(limits.deadline(Some("/v1/admin/backup")), Duration::from_secs(3600));
        assert_eq!(limits.deadline(Some("/v1/inbox/{device_id}")), Duration::from_secs(120));
        assert_eq!(limits.deadline(None), Duration::from_secs(120));
    }

    #[test]
    fn the_credential_is_read_in_the_handlers_order() {
        let headers = |pairs: &[(&'static str, &'static str)]| {
            let mut map = axum::http::HeaderMap::new();
            for (name, value) in pairs {
                map.insert(*name, value.parse().unwrap());
            }
            map
        };
        assert_eq!(credential(&headers(&[])), Credential::None);
        assert_eq!(credential(&headers(&[("authorization", "Basic abc")])), Credential::None);
        assert_eq!(credential(&headers(&[("authorization", "Bearer abc")])), Credential::Bot);
        assert_eq!(credential(&headers(&[("x-tao-account-id", "a")])), Credential::Signed);
        assert_eq!(
            credential(&headers(&[("x-tao-admin-token", "t"), ("x-tao-account-id", "a")])),
            Credential::Admin
        );
    }
}
