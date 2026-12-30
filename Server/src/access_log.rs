//! Access logging that keeps what matters and counts what does not.
//!
//! Almost every request this broker sees is a timer: each bot asks for pending subscriptions about
//! once a second, each client polls its inbox every 1.5 s. A line per request buries the lines that
//! matter — a message accepted, a registration, anything that failed — under millions of identical
//! polls. So a successful poll is counted instead, and one summary line reports the polls every
//! TAO_ACCESS_SUMMARY_SECONDS (300 by default; 0 writes it after every poll). Everything else keeps
//! its line: every write, every answer that is not a success, every read that is not on a timer.
//! WebSocket upgrades are not requests worth a line either. Only the method, the route and the
//! status are written — never a query string, header or body. The route is the router's template
//! (`/v1/invites/{code}`), not the path that came: paths carry invitation codes, contact-bundle
//! codes and account ids, and a log is no place for them. A path no route matched is cut to its
//! first two segments.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::extract::{MatchedPath, Request, State};
use axum::http::{Method, StatusCode};
use axum::middleware::Next;
use axum::response::Response;

const DEFAULT_SUMMARY_SECONDS: u64 = 300;
/// A request slower than this is written even when it is a poll: a slow broker is the first sign
/// that something is starving its database connection. Long polls that were asked to wait are not
/// slow, so they are exempt.
const SLOW_REQUEST: Duration = Duration::from_secs(1);

/// Paths a client or bot requests on a timer, matched by prefix (the device- and account-scoped ones
/// end in an id), with the label the summary counts them under.
const QUIET_PREFIXES: &[(&str, &str)] = &[
    ("/v1/subscriptions/pending", "subscriptions/pending"),
    ("/v1/bot-api/updates", "bot-api/updates"),
    ("/v1/bot-api/mini-apps/events", "bot-api/mini-apps/events"),
    ("/v1/bot-api/calls", "bot-api/calls"),
    ("/v1/inbox/", "inbox"),
    ("/v1/presence/", "presence"),
    ("/health", "health"),
];

/// Long polls: a GET here may hold the request open on purpose.
const LONG_POLL_PREFIXES: &[&str] = &[
    "/v1/bot-api/updates",
    "/v1/bot-api/mini-apps/events",
    "/v1/bot-api/calls",
];

pub struct AccessLog {
    summary_every: Duration,
    quiet: Mutex<Quiet>,
    write: Box<dyn Fn(Level, String) + Send + Sync>,
}

struct Quiet {
    counts: HashMap<&'static str, u64>,
    since: Instant,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Level {
    Info,
    Warning,
}

impl AccessLog {
    pub fn from_env() -> Self {
        Self::new(summary_interval(std::env::var("TAO_ACCESS_SUMMARY_SECONDS").ok()), |level, line| {
            match level {
                Level::Info => println!("{line}"),
                Level::Warning => eprintln!("{line}"),
            }
        })
    }

    pub fn new(summary_every: Duration, write: impl Fn(Level, String) + Send + Sync + 'static) -> Self {
        Self {
            summary_every,
            quiet: Mutex::new(Quiet {
                counts: HashMap::new(),
                since: Instant::now(),
            }),
            write: Box::new(write),
        }
    }

    pub fn summary_every(&self) -> Duration {
        self.summary_every
    }

    pub fn record(&self, method: &Method, path: &str, status: StatusCode, elapsed: Duration) {
        if status == StatusCode::SWITCHING_PROTOCOLS {
            return;
        }
        if elapsed >= SLOW_REQUEST && !(method == Method::GET && is_long_poll(path)) {
            (self.write)(
                Level::Warning,
                format!(
                    "slow request: {method} {path} {} in {:.1}s",
                    status.as_u16(),
                    elapsed.as_secs_f64()
                ),
            );
            return;
        }
        if let Some(label) = quiet_label(method, path, status) {
            let mut quiet = self.quiet.lock().expect("access log lock");
            *quiet.counts.entry(label).or_insert(0) += 1;
            self.flush_if_due(&mut quiet);
            return;
        }
        // A failure is worth a louder level than the write that succeeded.
        let level = if status.is_client_error() || status.is_server_error() {
            Level::Warning
        } else {
            Level::Info
        };
        (self.write)(level, format!("{method} {path} {}", status.as_u16()));
        let mut quiet = self.quiet.lock().expect("access log lock");
        self.flush_if_due(&mut quiet);
    }

    fn flush_if_due(&self, quiet: &mut Quiet) {
        if quiet.counts.is_empty() {
            return;
        }
        let elapsed = quiet.since.elapsed();
        if !self.summary_every.is_zero() && elapsed < self.summary_every {
            return;
        }
        let total: u64 = quiet.counts.values().sum();
        let mut busiest_first: Vec<_> = quiet.counts.iter().collect();
        busiest_first.sort_by(|a, b| b.1.cmp(a.1).then(a.0.cmp(b.0)));
        let detail = busiest_first
            .iter()
            .map(|(label, count)| format!("{label} {count}"))
            .collect::<Vec<_>>()
            .join(", ");
        let line = if self.summary_every.is_zero() {
            format!("polls {total} ({detail})")
        } else {
            format!("polls {total} in {}s ({detail})", elapsed.as_secs_f64().round())
        };
        (self.write)(Level::Info, line);
        quiet.counts.clear();
        quiet.since = Instant::now();
    }
}

/// The axum middleware: times the request and records its outcome under its route.
pub async fn middleware(State(log): State<Arc<AccessLog>>, request: Request, next: Next) -> Response {
    let method = request.method().clone();
    let path = match request.extensions().get::<MatchedPath>() {
        Some(route) => route.as_str().to_string(),
        None => unmatched(request.uri().path()),
    };
    let started = Instant::now();
    let response = next.run(request).await;
    log.record(&method, &path, response.status(), started.elapsed());
    response
}

/// A path no route took: its first two segments, `/…` for the rest.
fn unmatched(path: &str) -> String {
    let segments: Vec<&str> = path.trim_start_matches('/').splitn(3, '/').collect();
    match segments.as_slice() {
        [first, second, _] => format!("/{first}/{second}/…"),
        _ => path.to_string(),
    }
}

fn summary_interval(raw: Option<String>) -> Duration {
    match raw.map(|value| value.trim().parse::<f64>()) {
        None => Duration::from_secs(DEFAULT_SUMMARY_SECONDS),
        Some(Ok(seconds)) if seconds > 0.0 && seconds.is_finite() => Duration::from_secs_f64(seconds),
        Some(Ok(_)) => Duration::ZERO,
        Some(Err(_)) => Duration::from_secs(DEFAULT_SUMMARY_SECONDS),
    }
}

fn quiet_label(method: &Method, path: &str, status: StatusCode) -> Option<&'static str> {
    if method != Method::GET || !(200..400).contains(&status.as_u16()) {
        return None;
    }
    QUIET_PREFIXES
        .iter()
        .find(|(prefix, _)| path.starts_with(prefix))
        .map(|(_, label)| *label)
}

fn is_long_poll(path: &str) -> bool {
    LONG_POLL_PREFIXES.iter().any(|prefix| path.starts_with(prefix))
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    use axum::http::{Method, StatusCode};

    use super::{AccessLog, Level, summary_interval, unmatched};

    type Lines = Arc<Mutex<Vec<(Level, String)>>>;

    fn capture(summary_every: Duration) -> (AccessLog, Lines) {
        let lines = Arc::new(Mutex::new(Vec::new()));
        let sink = lines.clone();
        let log = AccessLog::new(summary_every, move |level, line| {
            sink.lock().unwrap().push((level, line))
        });
        (log, lines)
    }

    const FAST: Duration = Duration::from_millis(5);

    #[test]
    fn writes_and_failures_get_a_line_polls_are_counted() {
        let (log, lines) = capture(Duration::from_secs(3600));
        log.record(&Method::GET, "/v1/inbox/phone-1", StatusCode::OK, FAST);
        log.record(&Method::GET, "/v1/inbox/phone-2", StatusCode::OK, FAST);
        log.record(&Method::GET, "/health", StatusCode::OK, FAST);
        log.record(&Method::POST, "/v1/messages", StatusCode::OK, FAST);
        log.record(&Method::GET, "/v1/inbox/phone-1", StatusCode::UNAUTHORIZED, FAST);
        log.record(&Method::GET, "/v1/roster", StatusCode::OK, FAST);
        log.record(&Method::GET, "/v1/live/phone-1", StatusCode::SWITCHING_PROTOCOLS, FAST);
        assert_eq!(
            *lines.lock().unwrap(),
            vec![
                (Level::Info, "POST /v1/messages 200".to_string()),
                (Level::Warning, "GET /v1/inbox/phone-1 401".to_string()),
                (Level::Info, "GET /v1/roster 200".to_string()),
            ]
        );
    }

    #[test]
    fn the_summary_names_the_busiest_polls_first() {
        let (log, lines) = capture(Duration::ZERO);
        log.record(&Method::GET, "/v1/subscriptions/pending", StatusCode::OK, FAST);
        assert_eq!(
            lines.lock().unwrap().last().unwrap().1,
            "polls 1 (subscriptions/pending 1)"
        );

        let (log, lines) = capture(Duration::from_millis(30));
        log.record(&Method::GET, "/v1/inbox/a", StatusCode::OK, FAST);
        log.record(&Method::GET, "/v1/presence/b", StatusCode::OK, FAST);
        log.record(&Method::GET, "/v1/inbox/c", StatusCode::OK, FAST);
        assert!(lines.lock().unwrap().is_empty());
        std::thread::sleep(Duration::from_millis(40));
        log.record(&Method::GET, "/v1/inbox/d", StatusCode::OK, FAST);
        let lines = lines.lock().unwrap();
        assert_eq!(lines.len(), 1);
        assert!(lines[0].1.starts_with("polls 4 in "), "{}", lines[0].1);
        assert!(lines[0].1.ends_with("(inbox 3, presence 1)"), "{}", lines[0].1);
    }

    #[test]
    fn a_slow_request_is_written_unless_it_is_a_long_poll() {
        let (log, lines) = capture(Duration::from_secs(3600));
        log.record(&Method::GET, "/v1/inbox/a", StatusCode::OK, Duration::from_millis(1500));
        log.record(&Method::GET, "/v1/bot-api/mini-apps/events", StatusCode::OK, Duration::from_secs(30));
        log.record(&Method::GET, "/v1/bot-api/updates", StatusCode::OK, Duration::from_secs(25));
        assert_eq!(
            *lines.lock().unwrap(),
            vec![(Level::Warning, "slow request: GET /v1/inbox/a 200 in 1.5s".to_string())]
        );
    }

    #[tokio::test]
    async fn the_route_is_written_never_the_path() {
        use axum::Router;
        use axum::body::Body;
        use axum::http::Request;
        use axum::routing::get;
        use tower::ServiceExt;

        let lines = Arc::new(Mutex::new(Vec::new()));
        let sink = lines.clone();
        let log = Arc::new(AccessLog::new(Duration::from_secs(3600), move |level, line| {
            sink.lock().unwrap().push((level, line))
        }));
        let router = Router::new()
            .route("/v1/invites/{code}", get(|| async { StatusCode::NOT_FOUND }))
            .route("/v1/inbox/{device_id}", get(|| async { "[]" }))
            .route("/v1/accounts/{account_id}", get(|| async { "{}" }))
            .layer(axum::middleware::from_fn_with_state(log, super::middleware));
        for path in [
            "/v1/invites/SECRET-INVITE-CODE",
            "/v1/accounts/secret-account-id",
            "/v1/inbox/phone-1",
            "/v1/contact-bundles/SECRET-BUNDLE/extra",
            "/v2",
        ] {
            let request = Request::get(path).body(Body::empty()).unwrap();
            router.clone().oneshot(request).await.unwrap();
        }
        let lines = lines.lock().unwrap();
        assert_eq!(
            *lines,
            vec![
                (Level::Warning, "GET /v1/invites/{code} 404".to_string()),
                (Level::Info, "GET /v1/accounts/{account_id} 200".to_string()),
                // The inbox poll is still counted, not written.
                (Level::Warning, "GET /v1/contact-bundles/… 404".to_string()),
                (Level::Warning, "GET /v2 404".to_string()),
            ]
        );
        assert_eq!(unmatched("/v1/invites/CODE"), "/v1/invites/…");
        assert_eq!(unmatched("/health"), "/health");
    }

    #[test]
    fn the_interval_comes_from_the_environment() {
        assert_eq!(summary_interval(None), Duration::from_secs(300));
        assert_eq!(summary_interval(Some("60".into())), Duration::from_secs(60));
        assert_eq!(summary_interval(Some("0".into())), Duration::ZERO);
        assert_eq!(summary_interval(Some("soon".into())), Duration::from_secs(300));
    }
}
