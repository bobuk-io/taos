// docs/protocol.md "Account transfer v2" (schema 46): the rendezvous that carries an account to a new
// device sealed to that device's one-time key. The broker only keeps and hands over what the two
// devices send: it never sees the secret, so it checks shapes, who may read and write, the order of
// the steps, the ten minutes and the attempts on the unsigned routes. Included into `http::tests`,
// so it shares that module's helpers.

/// A join body: `public_key` and `proof` 32 bytes each (the broker cannot check the proof), the
/// token's hash.
fn transfer_join_body(public_key: &[u8; 32], label: &str, token: &str) -> Value {
    json!({
        "public_key": encode_b64(public_key),
        "label": label,
        "fetch_token_hash": crate::crypto::sha256_hex(token.as_bytes()),
        "proof": encode_b64(&[7_u8; 32]),
    })
}

/// An unsigned request from `address` (the proxy's `X-Forwarded-For`).
fn unsigned_from(address: &str, method: &str, uri: &str, body: Option<&Value>) -> Request<Body> {
    let builder = Request::builder()
        .method(method)
        .uri(uri)
        .header("x-forwarded-for", format!("203.0.113.250, {address}"));
    match body {
        Some(body) => builder
            .header("content-type", "application/json")
            .body(Body::from(body.to_string()))
            .unwrap(),
        None => builder.body(Body::empty()).unwrap(),
    }
}

/// Every unsigned call comes from its own address unless a test says otherwise, so a test's
/// refusals do not add up to the per-address limit.
fn fresh_address() -> String {
    let mut bytes = [0_u8; 4];
    SystemRandom::new().fill(&mut bytes).unwrap();
    format!("10.{}.{}.{}", bytes[0], bytes[1], bytes[2])
}

async fn join_transfer(router: &Router, transfer_id: &str, body: &Value) -> (StatusCode, Value) {
    let uri = format!("/v1/transfers/{transfer_id}/join");
    call(router, unsigned_from(&fresh_address(), "POST", &uri, Some(body))).await
}

async fn fetch_transfer(router: &Router, transfer_id: &str, token: &str) -> (StatusCode, Value) {
    let uri = format!("/v1/transfers/{transfer_id}/payload?token={token}");
    call(router, unsigned_from(&fresh_address(), "GET", &uri, None)).await
}

async fn open_transfer(router: &Router, device: &HttpIdentity) -> String {
    let (status, body) = call(router, device.request("POST", "/v1/transfers", "{}")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body["transfer_id"].as_str().unwrap().to_string()
}

async fn transfer_status(router: &Router, device: &HttpIdentity, transfer_id: &str) -> (StatusCode, Value) {
    call(router, device.request("GET", &format!("/v1/transfers/{transfer_id}"), "")).await
}

async fn seal_transfer(router: &Router, device: &HttpIdentity, transfer_id: &str, sealed: &str) -> (StatusCode, Value) {
    let body = json!({ "sealed": sealed }).to_string();
    call(router, device.request("PUT", &format!("/v1/transfers/{transfer_id}/payload"), &body)).await
}

async fn cancel_transfer(router: &Router, device: &HttpIdentity, transfer_id: &str) -> (StatusCode, Value) {
    call(router, device.request("DELETE", &format!("/v1/transfers/{transfer_id}"), "")).await
}

fn transfer_error(code: &str) -> Value {
    json!({ "error": code })
}

async fn transfer_router() -> (std::sync::Arc<Broker>, Router, HttpIdentity) {
    let broker = std::sync::Arc::new(Broker::new());
    let router = super::router_with_broker(broker.clone());
    let alice = HttpIdentity::new("alice-phone");
    register(&router, &alice).await;
    (broker, router, alice)
}

#[tokio::test]
async fn the_broker_names_transfer_v2() {
    let router = super::router_with_broker(std::sync::Arc::new(Broker::new()));
    assert!(server_info_capabilities(&router).await.contains(&json!("transfer-v2")));
}

#[tokio::test]
async fn a_transfer_goes_from_offer_to_join_to_one_fetch() {
    let (_, router, alice) = transfer_router().await;
    let before = crate::clock::unix_millis();
    let (status, offer) = call(&router, alice.request("POST", "/v1/transfers", "{}")).await;
    assert_eq!(status, StatusCode::OK, "{offer}");
    let transfer_id = offer["transfer_id"].as_str().unwrap().to_string();
    assert!((1..=64).contains(&transfer_id.len()));
    assert!(transfer_id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_'));
    let expires_at = offer["expires_at"].as_i64().unwrap();
    assert!((before + 600_000..=before + 610_000).contains(&expires_at), "{offer}");

    let (status, waiting) = transfer_status(&router, &alice, &transfer_id).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(waiting, json!({"transfer_id": transfer_id, "expires_at": expires_at, "state": "waiting"}));

    // N joins; the same join again is fine (a retry), another one is not.
    let token = "fetch-token-of-the-new-device";
    let join = transfer_join_body(&[1; 32], "MacBook Алисы", token);
    let (status, joined) = join_transfer(&router, &transfer_id, &join).await;
    assert_eq!(status, StatusCode::OK, "{joined}");
    assert_eq!(joined, json!({"transfer_id": transfer_id, "expires_at": expires_at}));
    assert_eq!(join_transfer(&router, &transfer_id, &join).await.0, StatusCode::OK);
    let thief = transfer_join_body(&[2; 32], "MacBook", "thief-token");
    assert_eq!(
        join_transfer(&router, &transfer_id, &thief).await,
        (StatusCode::CONFLICT, transfer_error("transfer_taken"))
    );

    // A sees who joined, with the proof to check.
    let (status, seen) = transfer_status(&router, &alice, &transfer_id).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(seen["state"], "joined");
    assert_eq!(seen["joiner"]["public_key"], join["public_key"]);
    assert_eq!(seen["joiner"]["label"], "MacBook Алисы");
    assert_eq!(seen["joiner"]["proof"], join["proof"]);
    assert!(seen["joiner"]["joined_at"].as_i64().unwrap() >= before);
    assert!(seen["joiner"].get("fetch_token_hash").is_none(), "{seen}");

    // N waits until A seals; a wrong token is refused.
    assert_eq!(fetch_transfer(&router, &transfer_id, token).await, (StatusCode::OK, json!({"state": "joined"})));
    assert_eq!(
        fetch_transfer(&router, &transfer_id, "wrong").await,
        (StatusCode::FORBIDDEN, transfer_error("transfer_token_invalid"))
    );

    let sealed = encode_b64(b"twelve-bytes-and-a-ciphertext-with-its-tag");
    assert_eq!(seal_transfer(&router, &alice, &transfer_id, &sealed).await, (StatusCode::OK, json!({"state": "sealed"})));
    // The same payload again is fine; another is not.
    assert_eq!(seal_transfer(&router, &alice, &transfer_id, &sealed).await.0, StatusCode::OK);
    assert_eq!(
        seal_transfer(&router, &alice, &transfer_id, &encode_b64(b"another-sealed-payload-entirely")).await,
        (StatusCode::CONFLICT, transfer_error("transfer_sealed"))
    );
    assert_eq!(transfer_status(&router, &alice, &transfer_id).await.1["state"], "sealed");

    // Once, and then never again.
    assert_eq!(
        fetch_transfer(&router, &transfer_id, token).await,
        (StatusCode::OK, json!({"state": "sealed", "sealed": sealed}))
    );
    assert_eq!(
        fetch_transfer(&router, &transfer_id, token).await,
        (StatusCode::GONE, transfer_error("transfer_delivered"))
    );
    assert_eq!(
        join_transfer(&router, &transfer_id, &join).await,
        (StatusCode::GONE, transfer_error("transfer_delivered"))
    );
    // A learns it arrived; nothing secret is kept.
    let (status, delivered) = transfer_status(&router, &alice, &transfer_id).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(delivered["state"], "delivered");
    assert_eq!(delivered["joiner"]["label"], "MacBook Алисы");
    assert!(delivered["joiner"].get("public_key").is_none(), "{delivered}");
    assert!(delivered["joiner"].get("proof").is_none(), "{delivered}");
    assert_eq!(cancel_transfer(&router, &alice, &transfer_id).await.0, StatusCode::GONE);
}

#[tokio::test]
async fn only_the_device_that_offered_reads_seals_or_cancels() {
    let (_, router, alice) = transfer_router().await;
    let mac = add_named_device(&router, &alice, "alice-mac", "Mac").await;
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &bob).await;
    let transfer_id = open_transfer(&router, &alice).await;
    let join = transfer_join_body(&[1; 32], "iPad", "token");
    assert_eq!(join_transfer(&router, &transfer_id, &join).await.0, StatusCode::OK);
    for other in [&mac, &bob] {
        let not_found = (StatusCode::NOT_FOUND, transfer_error("transfer_not_found"));
        assert_eq!(transfer_status(&router, other, &transfer_id).await, not_found);
        assert_eq!(seal_transfer(&router, other, &transfer_id, &encode_b64(&[9; 40])).await, not_found);
        assert_eq!(cancel_transfer(&router, other, &transfer_id).await, not_found);
    }
    assert_eq!(transfer_status(&router, &alice, &transfer_id).await.1["state"], "joined");
    // Unsigned, the signed routes are refused.
    let unsigned = Request::get(format!("/v1/transfers/{transfer_id}")).body(Body::empty()).unwrap();
    assert_ne!(call(&router, unsigned).await.0, StatusCode::OK);
}

#[tokio::test]
async fn a_cancelled_transfer_takes_no_join_and_gives_nothing() {
    let (_, router, alice) = transfer_router().await;
    let transfer_id = open_transfer(&router, &alice).await;
    let join = transfer_join_body(&[1; 32], "iPad", "token");
    assert_eq!(join_transfer(&router, &transfer_id, &join).await.0, StatusCode::OK);
    assert_eq!(seal_transfer(&router, &alice, &transfer_id, &encode_b64(&[9; 40])).await.0, StatusCode::OK);
    assert_eq!(cancel_transfer(&router, &alice, &transfer_id).await, (StatusCode::OK, json!({"state": "cancelled"})));
    assert_eq!(cancel_transfer(&router, &alice, &transfer_id).await, (StatusCode::OK, json!({"state": "cancelled"})));
    let cancelled = (StatusCode::GONE, transfer_error("transfer_cancelled"));
    assert_eq!(fetch_transfer(&router, &transfer_id, "token").await, cancelled);
    assert_eq!(join_transfer(&router, &transfer_id, &join).await, cancelled);
    assert_eq!(seal_transfer(&router, &alice, &transfer_id, &encode_b64(&[9; 40])).await, cancelled);
    let (status, seen) = transfer_status(&router, &alice, &transfer_id).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(seen["state"], "cancelled");
    assert!(seen.get("joiner").is_none() || seen["joiner"].get("public_key").is_none(), "{seen}");
}

#[tokio::test]
async fn a_new_offer_cancels_the_devices_earlier_one() {
    let (_, router, alice) = transfer_router().await;
    let first = open_transfer(&router, &alice).await;
    let second = open_transfer(&router, &alice).await;
    assert_ne!(first, second);
    assert_eq!(transfer_status(&router, &alice, &first).await.1["state"], "cancelled");
    assert_eq!(transfer_status(&router, &alice, &second).await.1["state"], "waiting");
    let join = transfer_join_body(&[1; 32], "iPad", "token");
    assert_eq!(join_transfer(&router, &first, &join).await.1, transfer_error("transfer_cancelled"));
    assert_eq!(join_transfer(&router, &second, &join).await.0, StatusCode::OK);
}

#[tokio::test]
async fn a_transfer_ends_after_ten_minutes_and_goes_an_hour_later() {
    let (broker, router, alice) = transfer_router().await;
    let transfer_id = open_transfer(&router, &alice).await;
    let join = transfer_join_body(&[1; 32], "iPad", "token");
    assert_eq!(join_transfer(&router, &transfer_id, &join).await.0, StatusCode::OK);
    assert_eq!(seal_transfer(&router, &alice, &transfer_id, &encode_b64(&[9; 40])).await.0, StatusCode::OK);

    broker.age_transfer_for_test(&transfer_id, 601_000);
    let expired = (StatusCode::GONE, transfer_error("transfer_expired"));
    assert_eq!(transfer_status(&router, &alice, &transfer_id).await, expired);
    assert_eq!(fetch_transfer(&router, &transfer_id, "token").await, expired);
    assert_eq!(join_transfer(&router, &transfer_id, &join).await, expired);
    assert_eq!(seal_transfer(&router, &alice, &transfer_id, &encode_b64(&[9; 40])).await, expired);
    assert_eq!(cancel_transfer(&router, &alice, &transfer_id).await, expired);

    // An hour past its end it is swept by the next offer: unknown from then on.
    broker.age_transfer_for_test(&transfer_id, 3_600_000);
    open_transfer(&router, &alice).await;
    assert_eq!(
        fetch_transfer(&router, &transfer_id, "token").await,
        (StatusCode::NOT_FOUND, transfer_error("transfer_not_found"))
    );
    assert_eq!(broker.transfer_rows_for_test(), 1);
}

#[tokio::test]
async fn joins_and_payloads_are_checked_for_shape_and_order() {
    let (_, router, alice) = transfer_router().await;
    let transfer_id = open_transfer(&router, &alice).await;
    let good = transfer_join_body(&[1; 32], "iPad", "token");
    let with = |field: &str, value: Value| {
        let mut body = good.clone();
        body[field] = value;
        body
    };
    let hash = good["fetch_token_hash"].as_str().unwrap().to_string();
    for bad in [
        with("public_key", json!(encode_b64(&[1; 31]))),
        with("public_key", json!("not base64 at all!")),
        with("label", json!("")),
        with("label", json!("x".repeat(65))),
        with("label", json!("two\nlines")),
        with("fetch_token_hash", json!(hash[..63])),
        with("fetch_token_hash", json!(hash.to_uppercase())),
        with("proof", json!(encode_b64(&[7; 16]))),
        with("proof", Value::Null),
    ] {
        let (status, body) = join_transfer(&router, &transfer_id, &bad).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{bad} → {body}");
    }
    // 64 characters of a label are fine, Cyrillic counted as characters.
    let long = with("label", json!("ж".repeat(64)));
    // Nothing is sealed before a join.
    assert_eq!(
        seal_transfer(&router, &alice, &transfer_id, &encode_b64(&[9; 40])).await,
        (StatusCode::CONFLICT, transfer_error("transfer_not_joined"))
    );
    assert_eq!(join_transfer(&router, &transfer_id, &long).await.0, StatusCode::OK);
    // A sealed payload is base64url, longer than a nonce and a tag, and at most 256 KiB.
    for bad in ["not base64!".to_string(), encode_b64(&[9; 28]), encode_b64(&vec![9; 256 * 1024 + 1])] {
        let (status, body) = seal_transfer(&router, &alice, &transfer_id, &bad).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
    }
    assert_eq!(seal_transfer(&router, &alice, &transfer_id, &encode_b64(&vec![9; 256 * 1024])).await.0, StatusCode::OK);
    // Unknown ids.
    let not_found = (StatusCode::NOT_FOUND, transfer_error("transfer_not_found"));
    assert_eq!(join_transfer(&router, "NoSuchTransfer", &good).await, not_found);
    assert_eq!(fetch_transfer(&router, "NoSuchTransfer", "token").await, not_found);
    assert_eq!(transfer_status(&router, &alice, "NoSuchTransfer").await, not_found);
}

#[tokio::test]
async fn five_wrong_tokens_cancel_the_transfer() {
    let (_, router, alice) = transfer_router().await;
    let transfer_id = open_transfer(&router, &alice).await;
    // Before anybody joined there is no token to match.
    assert_eq!(
        fetch_transfer(&router, &transfer_id, "token").await,
        (StatusCode::FORBIDDEN, transfer_error("transfer_token_invalid"))
    );
    assert_eq!(join_transfer(&router, &transfer_id, &transfer_join_body(&[1; 32], "iPad", "token")).await.0, StatusCode::OK);
    assert_eq!(seal_transfer(&router, &alice, &transfer_id, &encode_b64(&[9; 40])).await.0, StatusCode::OK);
    // The one before the join counted too: three more guesses, and a missing token is the fifth.
    for attempt in 0..3 {
        assert_eq!(fetch_transfer(&router, &transfer_id, &format!("guess-{attempt}")).await.0, StatusCode::FORBIDDEN);
    }
    let uri = format!("/v1/transfers/{transfer_id}/payload");
    assert_eq!(
        call(&router, unsigned_from(&fresh_address(), "GET", &uri, None)).await,
        (StatusCode::FORBIDDEN, transfer_error("transfer_token_invalid"))
    );
    assert_eq!(
        fetch_transfer(&router, &transfer_id, "token").await,
        (StatusCode::GONE, transfer_error("transfer_cancelled"))
    );
    assert_eq!(transfer_status(&router, &alice, &transfer_id).await.1["state"], "cancelled");
}

#[tokio::test]
async fn refusals_on_the_open_routes_are_limited_per_address() {
    let (_, router, alice) = transfer_router().await;
    let transfer_id = open_transfer(&router, &alice).await;
    let address = "198.51.100.7";
    let guess = |n: usize| unsigned_from(address, "GET", &format!("/v1/transfers/guess-{n}/payload?token=t"), None);
    for n in 0..20 {
        assert_eq!(call(&router, guess(n)).await.0, StatusCode::NOT_FOUND);
    }
    let (status, body) = call(&router, guess(20)).await;
    assert_eq!(status, StatusCode::TOO_MANY_REQUESTS, "{body}");
    assert_eq!(body["error"], "too_many_attempts");
    assert!(body["retry_after"].as_u64().unwrap() >= 1);
    // The real join from that address waits too; another address goes on.
    let join = transfer_join_body(&[1; 32], "iPad", "token");
    let uri = format!("/v1/transfers/{transfer_id}/join");
    assert_eq!(call(&router, unsigned_from(address, "POST", &uri, Some(&join))).await.0, StatusCode::TOO_MANY_REQUESTS);
    assert_eq!(call(&router, unsigned_from("198.51.100.8", "POST", &uri, Some(&join))).await.0, StatusCode::OK);
    // Waiting with the right token is not a refusal: N may poll for the whole ten minutes.
    let poll = || unsigned_from("198.51.100.8", "GET", &format!("/v1/transfers/{transfer_id}/payload?token=token"), None);
    for _ in 0..30 {
        assert_eq!(call(&router, poll()).await, (StatusCode::OK, json!({"state": "joined"})));
    }
}

#[tokio::test]
async fn a_removed_device_takes_its_transfers_along() {
    let broker = std::sync::Arc::new(Broker::new());
    let router = super::router_with_broker(broker.clone());
    let alice = HttpIdentity::new("alice-phone");
    register(&router, &alice).await;
    let mac = add_named_device(&router, &alice, "alice-mac", "Mac").await;
    let transfer_id = open_transfer(&router, &mac).await;
    assert_eq!(broker.transfer_rows_for_test(), 1);
    assert!(broker.remove_device(&alice.account_id, "alice-mac", None).unwrap().0);
    assert_eq!(broker.transfer_rows_for_test(), 0);
    assert_eq!(
        fetch_transfer(&router, &transfer_id, "token").await,
        (StatusCode::NOT_FOUND, transfer_error("transfer_not_found"))
    );
}

#[tokio::test]
async fn a_database_at_44_gains_the_transfer_table() {
    let dir = std::env::temp_dir().join(format!(
        "tao-transfers-schema-46-{}",
        crate::clock::unix_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("broker.sqlite3");
    drop(Broker::new_persistent(&path).unwrap());
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch("DROP TABLE account_transfers; PRAGMA user_version = 44;").unwrap();
    drop(db);
    let broker = std::sync::Arc::new(Broker::new_persistent(&path).unwrap());
    let db = rusqlite::Connection::open(&path).unwrap();
    assert_eq!(db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 49);
    drop(db);
    let router = super::router_with_broker(broker.clone());
    let alice = HttpIdentity::new("alice-phone");
    register(&router, &alice).await;
    open_transfer(&router, &alice).await;
    assert_eq!(broker.transfer_rows_for_test(), 1);
    std::fs::remove_dir_all(dir).unwrap();
}
