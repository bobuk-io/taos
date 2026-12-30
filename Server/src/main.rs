use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::sync::Arc;
use std::time::Duration;

use tao_silence_server::http::router_with_broker;
use tao_silence_server::serve::{ServeLimits, serve as serve_router};
use tao_silence_server::store::Broker;

const DEFAULT_BIND: &str = "127.0.0.1:1033";

fn bind_address() -> SocketAddr {
    let bind = std::env::var("TAO_BIND").unwrap_or_else(|_| DEFAULT_BIND.to_string());
    bind.parse()
        .unwrap_or_else(|error| panic!("invalid TAO_BIND value {bind:?}: {error}"))
}

fn main() {
    // `tao-silence-server healthcheck`: the container's HEALTHCHECK, with nothing else in the image.
    if std::env::args().nth(1).as_deref() == Some("healthcheck") {
        std::process::exit(if healthy(bind_address()) { 0 } else { 1 });
    }
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("the tokio runtime starts")
        .block_on(serve());
}

async fn serve() {
    let addr = bind_address();
    let db_path = std::env::var("TAO_DB").unwrap_or_else(|_| "tao-silence.sqlite3".to_string());
    let broker = Broker::new_persistent(&db_path)
        .unwrap_or_else(|error| panic!("failed to open TAO_DB {db_path:?}: {error:?}"));
    // Nothing is uploading yet: any `*.tmp` in the file store is a crashed upload's.
    broker.sweep_temporary_files();

    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .unwrap_or_else(|error| panic!("failed to bind {addr}: {error}"));

    println!("TaoS server listening on http://{addr}");
    println!("TaoS sqlite store at {db_path}");
    // docs/protocol.md "Limits": a deadline for every request head and idle connection.
    serve_router(
        listener,
        router_with_broker(Arc::new(broker)),
        ServeLimits::from_env(),
        shutdown_signal(),
    )
    .await;
    println!("TaoS server stopped");
}

/// SIGTERM (`docker stop`) or Ctrl-C: stop accepting, let requests in flight finish. As PID 1 in a
/// container the process would otherwise ignore SIGTERM and be killed ten seconds later.
async fn shutdown_signal() {
    let interrupt = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let terminate = async {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut signal) => {
                signal.recv().await;
            }
            Err(_) => std::future::pending::<()>().await,
        }
    };
    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();
    tokio::select! {
        () = interrupt => {}
        () = terminate => {}
    }
    println!("TaoS server shutting down");
}

/// `GET /health` on the local port answers 200.
fn healthy(bind: SocketAddr) -> bool {
    let local = SocketAddr::from(([127, 0, 0, 1], bind.port()));
    let timeout = Duration::from_secs(2);
    let Ok(mut stream) = TcpStream::connect_timeout(&local, timeout) else {
        return false;
    };
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));
    if stream
        .write_all(b"GET /health HTTP/1.0\r\nHost: localhost\r\n\r\n")
        .is_err()
    {
        return false;
    }
    let mut head = [0u8; 16];
    let mut read = 0;
    while read < head.len() {
        match stream.read(&mut head[read..]) {
            Ok(0) | Err(_) => break,
            Ok(count) => read += count,
        }
    }
    let status_line = String::from_utf8_lossy(&head[..read]);
    status_line.starts_with("HTTP/1.") && status_line.get(9..12) == Some("200")
}
