//! The listener loop (docs/protocol.md "Limits"): HTTP/1.1 connections with a deadline for the
//! request head. `axum::serve` gives hyper no timer, so a client could open a connection and send
//! nothing, or a byte a minute, and hold it for ever; here hyper's header read timeout runs from
//! the moment a connection opens and again whenever a kept-alive connection waits for its next
//! request, so it is both the head's deadline and the idle timeout.

use std::future::Future;
use std::time::Duration;

use axum::Router;
use axum::body::Body;
use hyper::body::Incoming;
use hyper_util::rt::{TokioIo, TokioTimer};
use hyper_util::service::TowerToHyperService;
use tokio::net::TcpListener;
use tokio::sync::watch;
use tower::ServiceExt;

/// TAO_HEADER_TIMEOUT_SECONDS: the default deadline for a request's head, and for an idle
/// kept-alive connection's next request.
pub const DEFAULT_HEADER_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ServeLimits {
    /// A connection that has not sent a whole request head this long after it opened, or after
    /// its previous answer, is closed.
    pub header_timeout: Duration,
}

impl ServeLimits {
    pub fn from_env() -> Self {
        Self::from_value(std::env::var("TAO_HEADER_TIMEOUT_SECONDS").ok().as_deref())
    }

    /// A whole positive number of seconds; anything else is the default.
    pub fn from_value(value: Option<&str>) -> Self {
        let header_timeout = value
            .and_then(|value| value.trim().parse::<u64>().ok())
            .filter(|seconds| *seconds > 0)
            .map(Duration::from_secs)
            .unwrap_or(DEFAULT_HEADER_TIMEOUT);
        Self { header_timeout }
    }
}

/// Serves `router` on `listener` until `shutdown` completes, then stops accepting and waits for
/// the requests in flight (as `axum::serve(...).with_graceful_shutdown` did).
pub async fn serve(
    listener: TcpListener,
    router: Router,
    limits: ServeLimits,
    shutdown: impl Future<Output = ()> + Send + 'static,
) {
    let mut builder = hyper::server::conn::http1::Builder::new();
    builder
        .timer(TokioTimer::new())
        .header_read_timeout(limits.header_timeout);
    // Every connection holds a receiver; the loop waits until all of them are dropped.
    let (stop_tx, stop_rx) = watch::channel(false);
    let (open_tx, open_rx) = watch::channel(());
    tokio::pin!(shutdown);
    loop {
        let (stream, peer) = tokio::select! {
            accepted = listener.accept() => match accepted {
                Ok(accepted) => accepted,
                Err(error) => {
                    if !is_connection_error(&error) {
                        // Out of file descriptors and the like: give the system a moment.
                        eprintln!("accepting a connection failed: {error}");
                        tokio::time::sleep(Duration::from_secs(1)).await;
                    }
                    continue;
                }
            },
            () = &mut shutdown => break,
        };
        let service = TowerToHyperService::new(
            router
                .clone()
                // The peer's address, for the routes that limit callers by it (docs/protocol.md
                // "Account transfer v2"), as `into_make_service_with_connect_info` would give it.
                .map_request(move |request: hyper::Request<Incoming>| {
                    let mut request = request.map(Body::new);
                    request.extensions_mut().insert(axum::extract::ConnectInfo(peer));
                    request
                }),
        );
        let connection = builder
            .serve_connection(TokioIo::new(stream), service)
            .with_upgrades();
        let mut stop = stop_rx.clone();
        let open = open_rx.clone();
        tokio::spawn(async move {
            tokio::pin!(connection);
            tokio::select! {
                // Errors are the peer's: a reset, a head too slow or malformed.
                _ = connection.as_mut() => {}
                changed = stop.changed() => {
                    if changed.is_ok() {
                        connection.as_mut().graceful_shutdown();
                    }
                    // Either way the connection finishes on its own now.
                    let _ = connection.as_mut().await;
                }
            }
            drop(open);
        });
    }
    drop(listener);
    let _ = stop_tx.send(true);
    drop(open_rx);
    open_tx.closed().await;
}

fn is_connection_error(error: &std::io::Error) -> bool {
    matches!(
        error.kind(),
        std::io::ErrorKind::ConnectionRefused
            | std::io::ErrorKind::ConnectionAborted
            | std::io::ErrorKind::ConnectionReset
    )
}

#[cfg(test)]
mod tests {
    use std::time::{Duration, Instant};

    use axum::Router;
    use axum::routing::get;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};

    use super::{ServeLimits, serve};

    async fn started(header_timeout: Duration) -> (std::net::SocketAddr, tokio::sync::oneshot::Sender<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let router = Router::new().route("/health", get(|| async { "ok" }));
        let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
        tokio::spawn(serve(listener, router, ServeLimits { header_timeout }, async {
            let _ = stopped.await;
        }));
        (address, stop)
    }

    /// Reads until the peer closes the connection; the time it took.
    async fn closed_after(stream: &mut TcpStream, give_up: Duration) -> Option<Duration> {
        let started = Instant::now();
        let mut buffer = [0u8; 1024];
        loop {
            match tokio::time::timeout(give_up, stream.read(&mut buffer)).await {
                Err(_) => return None,
                Ok(Ok(0)) | Ok(Err(_)) => return Some(started.elapsed()),
                Ok(Ok(_)) => continue,
            }
        }
    }

    #[test]
    fn the_header_timeout_comes_from_the_environment() {
        assert_eq!(ServeLimits::from_value(None).header_timeout, Duration::from_secs(30));
        assert_eq!(ServeLimits::from_value(Some("12")).header_timeout, Duration::from_secs(12));
        for bad in ["0", "-3", "soon", ""] {
            assert_eq!(ServeLimits::from_value(Some(bad)).header_timeout, Duration::from_secs(30));
        }
    }

    #[tokio::test]
    async fn a_silent_or_slow_head_is_cut_off() {
        let (address, _stop) = started(Duration::from_millis(300)).await;
        // Connected, nothing sent.
        let mut silent = TcpStream::connect(address).await.unwrap();
        assert!(closed_after(&mut silent, Duration::from_secs(5)).await.is_some());
        // Half a head, then nothing.
        let mut slow = TcpStream::connect(address).await.unwrap();
        slow.write_all(b"GET /health HTTP/1.1\r\nHost: x\r\n").await.unwrap();
        assert!(closed_after(&mut slow, Duration::from_secs(5)).await.is_some());
    }

    #[tokio::test]
    async fn a_kept_alive_connection_is_closed_when_idle() {
        let (address, _stop) = started(Duration::from_millis(300)).await;
        let mut stream = TcpStream::connect(address).await.unwrap();
        stream
            .write_all(b"GET /health HTTP/1.1\r\nHost: x\r\n\r\n")
            .await
            .unwrap();
        let mut answer = vec![0u8; 512];
        let read = stream.read(&mut answer).await.unwrap();
        assert!(String::from_utf8_lossy(&answer[..read]).starts_with("HTTP/1.1 200"));
        // The answer came; the next request never does.
        assert!(closed_after(&mut stream, Duration::from_secs(5)).await.is_some());
    }

    #[tokio::test]
    async fn shutdown_stops_accepting_and_returns() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let router = Router::new().route("/health", get(|| async { "ok" }));
        let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
        let server = tokio::spawn(serve(
            listener,
            router,
            ServeLimits::from_value(None),
            async {
                let _ = stopped.await;
            },
        ));
        let mut stream = TcpStream::connect(address).await.unwrap();
        stream
            .write_all(b"GET /health HTTP/1.1\r\nHost: x\r\n\r\n")
            .await
            .unwrap();
        let mut answer = vec![0u8; 512];
        assert!(stream.read(&mut answer).await.unwrap() > 0);
        stop.send(()).unwrap();
        tokio::time::timeout(Duration::from_secs(5), server)
            .await
            .expect("the server stops")
            .unwrap();
        assert!(TcpStream::connect(address).await.is_err(), "no longer listening");
    }
}
