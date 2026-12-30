// docs/protocol.md "Limits" over HTTP (S-39, S-42): credentials before bodies, raw uploads that
// stream to disk, the AI gateway's caps. Included into `http::tests`, so it shares that module's
// helpers (and `http_security_tests.rs`'s).

/// A body that never ends and counts what was taken of it: a handler that reads it reads
/// forever (or to its limit), one that does not leaves the count at 0.
struct EndlessBody {
    taken: std::sync::Arc<std::sync::atomic::AtomicUsize>,
}

const ENDLESS_CHUNK: usize = 16 * 1024;

impl futures_core::Stream for EndlessBody {
    type Item = Result<axum::body::Bytes, std::io::Error>;

    fn poll_next(
        self: std::pin::Pin<&mut Self>,
        _: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Self::Item>> {
        self.taken
            .fetch_add(ENDLESS_CHUNK, std::sync::atomic::Ordering::SeqCst);
        std::task::Poll::Ready(Some(Ok(axum::body::Bytes::from(vec![b'x'; ENDLESS_CHUNK]))))
    }
}

/// `request` with its body swapped for an endless one; the counter of what was read.
fn endless(request: Request<Body>) -> (Request<Body>, std::sync::Arc<std::sync::atomic::AtomicUsize>) {
    let taken = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let (parts, _) = request.into_parts();
    let body = Body::from_stream(EndlessBody { taken: taken.clone() });
    (Request::from_parts(parts, body), taken)
}

/// A signed request whose headers claim `timestamp` and whose body is `chunks`, streamed; the
/// signature covers `signed_body` (v2 canon when `v2`).
fn streamed_raw_upload(
    identity: &HttpIdentity,
    path: &str,
    signed_body: &[u8],
    chunks: Vec<Vec<u8>>,
    v2: bool,
) -> Request<Body> {
    let timestamp = crate::clock::unix_seconds();
    let nonce = encode_b64(&crate::clock::unix_nanos().to_be_bytes());
    let canon = if v2 {
        crate::protocol::canonical_request_v2(
            "POST", path, "", timestamp, &nonce, signed_body, &identity.account_id, &identity.device_id,
        )
    } else {
        canonical_request(
            "POST", path, timestamp, &nonce, signed_body, &identity.account_id, &identity.device_id,
        )
    };
    let stream = futures_core_stream(chunks);
    let mut builder = Request::builder()
        .method("POST")
        .uri(path)
        .header("content-type", "application/octet-stream")
        .header("x-tao-account-id", &identity.account_id)
        .header("x-tao-device-id", &identity.device_id)
        .header("x-tao-timestamp", timestamp.to_string())
        .header("x-tao-nonce", nonce)
        .header("x-tao-signature", identity.sign(&canon));
    if v2 {
        builder = builder.header("x-tao-signature-version", "v2");
    }
    builder.body(Body::from_stream(stream)).unwrap()
}

/// The chunks, one by one, as a body stream.
fn futures_core_stream(
    chunks: Vec<Vec<u8>>,
) -> impl futures_core::Stream<Item = Result<axum::body::Bytes, std::io::Error>> {
    struct Chunks(std::collections::VecDeque<Vec<u8>>);
    impl futures_core::Stream for Chunks {
        type Item = Result<axum::body::Bytes, std::io::Error>;
        fn poll_next(
            mut self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Option<Self::Item>> {
            std::task::Poll::Ready(self.0.pop_front().map(|chunk| Ok(axum::body::Bytes::from(chunk))))
        }
    }
    Chunks(chunks.into())
}

/// Every file under `root` (blobs, temporary and staged files alike).
fn files_under(root: &std::path::Path) -> Vec<std::path::PathBuf> {
    let mut found = Vec::new();
    let Ok(entries) = std::fs::read_dir(root) else {
        return found;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            found.extend(files_under(&path));
        } else {
            found.push(path);
        }
    }
    found
}

#[tokio::test]
async fn credentials_are_checked_before_the_body_is_read() {
    unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let dir = security_dir("before-body");
    let (_, router) = security_pair(&dir, None).await;
    let alice = HttpIdentity::new("alice-mac");
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &alice).await;
    register(&router, &bob).await;
    let stranger = HttpIdentity::new("stranger-phone");
    let ghost = alice.on_device("ghost-device");

    let stale = {
        let request = alice.request("POST", "/v1/messages", "");
        let (mut parts, body) = request.into_parts();
        let old = crate::clock::unix_seconds() - 3600;
        parts.headers.insert("x-tao-timestamp", old.to_string().parse().unwrap());
        Request::from_parts(parts, body)
    };
    let partial = Request::post("/v1/messages")
        .header("x-tao-account-id", &alice.account_id)
        .body(Body::empty())
        .unwrap();
    let wrong_bot = Request::post(format!("/v1/bot-api/files/raw/{}", alice.account_id))
        .header("authorization", "Bearer not-a-token")
        .body(Body::empty())
        .unwrap();
    let wrong_admin = with_token("POST", "/v1/server-admin/invites", "wrong-token-0123456789abcdefghijkl", "");
    let cases: Vec<(&str, Request<Body>, StatusCode)> = vec![
        ("unknown account", stranger.request("POST", "/v1/messages", ""), StatusCode::NOT_FOUND),
        ("unknown device", ghost.request("POST", "/v1/messages", ""), StatusCode::NOT_FOUND),
        ("stale clock", stale, StatusCode::BAD_REQUEST),
        ("partial headers", partial, StatusCode::UNAUTHORIZED),
        (
            "raw file of a stranger",
            stranger.request("POST", &format!("/v1/files/raw/{}", bob.account_id), ""),
            StatusCode::NOT_FOUND,
        ),
        ("JSON file of a stranger", stranger.request("POST", "/v1/files", ""), StatusCode::NOT_FOUND),
        ("wrong bot token", wrong_bot, StatusCode::UNAUTHORIZED),
        ("wrong admin token", wrong_admin, StatusCode::UNAUTHORIZED),
    ];
    for (name, request, expected) in cases {
        let (request, taken) = endless(request);
        let answer = tokio::time::timeout(Duration::from_secs(10), call(&router, request))
            .await
            .unwrap_or_else(|_| panic!("{name}: the broker kept reading"));
        assert_eq!(answer.0, expected, "{name}: {}", answer.1);
        assert_eq!(
            taken.load(std::sync::atomic::Ordering::SeqCst),
            0,
            "{name}: the body was read"
        );
    }

    // No credential at all: the handler refuses it whatever the body says, so only a little of
    // the body is ever read.
    let (request, taken) = endless(
        Request::post("/v1/messages")
            .header("content-type", "application/json")
            .body(Body::empty())
            .unwrap(),
    );
    let (status, body) = call(&router, request).await;
    assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE, "{body}");
    assert!(taken.load(std::sync::atomic::Ordering::SeqCst) <= 64 * 1024 + 2 * ENDLESS_CHUNK);
    // ... and a small one still gets the handler's own answer.
    let small = Request::post("/v1/messages")
        .header("content-type", "application/json")
        .body(Body::from("{}"))
        .unwrap();
    assert_eq!(call(&router, small).await.0, StatusCode::UNAUTHORIZED);

    // Registration takes a body from anyone, and a new device's own registration is signed by a
    // device that is not active yet.
    let carol = HttpIdentity::new("carol-mac");
    register(&router, &carol).await;
    let second = alice.on_device("alice-phone");
    let device = json!({ "device_id": "alice-phone", "label": "phone" }).to_string();
    let (status, body) = call(&router, second.request("POST", "/v1/devices", &device)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_raw_upload_streams_to_disk_and_a_refused_one_leaves_nothing() {
    let dir = security_dir("raw-stream");
    let broker = Broker::new_persistent(dir.join("broker.sqlite3"))
        .unwrap()
        .with_file_max_bytes(4096);
    let broker = std::sync::Arc::new(broker);
    let router = super::router_with_broker(broker.clone());
    let alice = HttpIdentity::new("alice-mac");
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &alice).await;
    register(&router, &bob).await;
    accept_each_other(&router, &alice, &bob).await;
    let files = dir.join("files");
    let path = format!("/v1/files/raw/{}", bob.account_id);
    let bytes: Vec<u8> = (0..3000u32).map(|n| (n % 251) as u8).collect();
    let chunks = || bytes.chunks(700).map(<[u8]>::to_vec).collect::<Vec<_>>();

    // Signed over other bytes: refused once the body is in, and nothing stays on disk.
    let mut other = bytes.clone();
    other[10] ^= 1;
    let (status, body) = call(&router, streamed_raw_upload(&alice, &path, &other, chunks(), false)).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED, "{body}");
    assert_eq!(files_under(&files), Vec::<std::path::PathBuf>::new());
    let db = dir.join("broker.sqlite3");
    assert_eq!(count(&db, "SELECT COUNT(*) FROM encrypted_files", &[]), 0);

    // Over the maximum: refused as it streams, nothing stays.
    let big: Vec<Vec<u8>> = (0..10).map(|_| vec![1u8; 1000]).collect();
    let (status, body) = call(&router, streamed_raw_upload(&alice, &path, &[], big, false)).await;
    assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE, "{body}");
    assert_eq!(files_under(&files), Vec::<std::path::PathBuf>::new());
    // ... or at once, when it says how long it is.
    let (request, taken) = endless(raw_upload(&alice, &bob.account_id, &[]));
    let (mut parts, body) = request.into_parts();
    parts.headers.insert("content-length", "5000".parse().unwrap());
    let (status, _) = call(&router, Request::from_parts(parts, body)).await;
    assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE);
    assert_eq!(taken.load(std::sync::atomic::Ordering::SeqCst), 0);

    // Both canons, in pieces: stored whole, with the hash of the whole.
    for v2 in [false, true] {
        let (status, stored) =
            call(&router, streamed_raw_upload(&alice, &path, &bytes, chunks(), v2)).await;
        assert_eq!(status, StatusCode::OK, "{stored}");
        assert_eq!(stored["sha256"], crate::crypto::sha256_hex(&bytes));
        assert_eq!(stored["size_bytes"], 3000);
        let file_id = stored["file_id"].as_str().unwrap();
        let blob = files.join(&alice.account_id).join("chat").join(format!("{file_id}.enc"));
        assert_eq!(std::fs::read(&blob).unwrap(), bytes);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&blob).unwrap().permissions().mode() & 0o777, 0o600);
        }
    }
    // Nothing staged is left behind.
    assert_eq!(
        files_under(&files.join(".incoming")),
        Vec::<std::path::PathBuf>::new()
    );
    // A replayed upload is still a replay.
    let request = raw_upload(&alice, &bob.account_id, &bytes);
    let (parts, _) = request.into_parts();
    let replay = || {
        Request::from_parts(parts.clone(), Body::from(bytes.clone()))
    };
    assert_eq!(call(&router, replay()).await.0, StatusCode::OK);
    assert_eq!(call(&router, replay()).await.0, StatusCode::CONFLICT);
    assert_eq!(
        files_under(&files.join(".incoming")),
        Vec::<std::path::PathBuf>::new()
    );
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_crash_leaves_no_staged_upload_behind() {
    let dir = security_dir("staging-start");
    let staging = dir.join("files").join(".incoming");
    std::fs::create_dir_all(&staging).unwrap();
    std::fs::write(staging.join("0123.tmp"), b"half an upload").unwrap();
    let _broker = Broker::new_persistent(dir.join("broker.sqlite3")).unwrap();
    assert!(!staging.join("0123.tmp").exists());
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn big_bodies_take_turns() {
    use axum::routing::post;
    let limits = std::sync::Arc::new(super::guard::RouteLimits::new(
        Duration::from_secs(60),
        1,
        Duration::from_millis(200),
    ));
    let (entered_tx, mut entered) = tokio::sync::mpsc::channel::<()>(4);
    let (release_tx, release) = tokio::sync::watch::channel(false);
    let router = Router::new()
        .route(
            "/v1/messages",
            post(move || {
                let entered_tx = entered_tx.clone();
                let mut release = release.clone();
                async move {
                    entered_tx.send(()).await.unwrap();
                    let _ = release.wait_for(|released| *released).await;
                    "done"
                }
            }),
        )
        .route("/v1/roster", post(|| async { "roster" }))
        .layer(axum::middleware::from_fn_with_state(limits, super::guard::limit_route));
    let first = tokio::spawn({
        let router = router.clone();
        async move {
            router
                .oneshot(Request::post("/v1/messages").body(Body::from("a")).unwrap())
                .await
                .unwrap()
                .status()
        }
    });
    entered.recv().await.unwrap();
    // The one turn is taken: the next big body waits, then is told to come back.
    let busy = router
        .clone()
        .oneshot(Request::post("/v1/messages").body(Body::from("b")).unwrap())
        .await
        .unwrap();
    assert_eq!(busy.status(), StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(busy.headers()["retry-after"], "5");
    // Other routes do not wait.
    let other = router
        .clone()
        .oneshot(Request::post("/v1/roster").body(Body::from("c")).unwrap())
        .await
        .unwrap();
    assert_eq!(other.status(), StatusCode::OK);
    release_tx.send(true).unwrap();
    assert_eq!(first.await.unwrap(), StatusCode::OK);
    // The turn is given back.
    let next = router
        .oneshot(Request::post("/v1/messages").body(Body::from("d")).unwrap())
        .await
        .unwrap();
    assert_eq!(next.status(), StatusCode::OK);
}

#[tokio::test]
async fn a_request_past_its_deadline_is_answered() {
    use axum::routing::get;
    let limits = std::sync::Arc::new(super::guard::RouteLimits::new(
        Duration::from_millis(100),
        4,
        Duration::from_secs(1),
    ));
    let router = Router::new()
        .route(
            "/v1/roster",
            get(|| async {
                tokio::time::sleep(Duration::from_secs(5)).await;
                "late"
            }),
        )
        .layer(axum::middleware::from_fn_with_state(limits, super::guard::limit_route));
    let response = router
        .oneshot(Request::get("/v1/roster").body(Body::empty()).unwrap())
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::REQUEST_TIMEOUT);
}

#[tokio::test]
async fn an_ai_request_over_the_cap_is_refused_before_the_provider() {
    let (provider, gateway) =
        crate::ai::fake::start(crate::ai::AiProvider::OpenAi, "gpt-4o-mini", 0).await;
    let router = ai_router(Some(gateway));
    let alice = HttpIdentity::new("alice-phone");
    register(&router, &alice).await;
    let half = "я".repeat(crate::ai::AI_INPUT_MAX_BYTES / 4);
    let fits = json!({ "prompt": half, "text": half }).to_string();
    assert_eq!(
        call(&router, alice.request("POST", "/v1/ai/complete", &fits)).await.0,
        StatusCode::OK
    );
    let over = json!({ "prompt": half, "text": format!("{half}!") }).to_string();
    let (status, error) = call(&router, alice.request("POST", "/v1/ai/complete", &over)).await;
    assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE);
    assert_eq!(error, json!({ "error": "AI input too large" }));
    assert_eq!(provider.requests().len(), 1, "the provider never saw the refused one");
    assert_eq!(
        provider.requests()[0].3["max_completion_tokens"],
        json!(crate::ai::DEFAULT_MAX_TOKENS)
    );
}
