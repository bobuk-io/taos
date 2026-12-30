// System messages (schema 37), the v2 request canon, the device's clock, the admin token and the
// signed stats over HTTP: docs/protocol.md "System messages", "Request canon v2", "The device's
// clock", "Admin token", "Server stats". Included into `http::tests`, so it shares that module's
// helpers (and those of http_security_tests.rs and http_rotation_tests.rs).

fn system_dir(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tao-system-{name}-{}",
        crate::clock::unix_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

async fn system_messages_of(router: &Router, device: &HttpIdentity, query: &str) -> Value {
    let query = query.trim_start_matches('?');
    let (status, body) = call(router, v2_request(device, "GET", "/v1/system-messages", query, "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body
}

fn codes(body: &Value) -> Vec<String> {
    body["messages"].as_array().unwrap().iter().map(|m| m["code"].as_str().unwrap().to_string()).collect()
}

/// `identity`'s request signed with the v2 canon over `query` (sent as `?query` when not empty).
fn v2_request(identity: &HttpIdentity, method: &str, path: &str, query: &str, body: &str) -> Request<Body> {
    v2_request_sent_as(identity, method, path, query, query, body)
}

/// Signed over `signed_query`, sent with `sent_query`.
fn v2_request_sent_as(
    identity: &HttpIdentity,
    method: &str,
    path: &str,
    signed_query: &str,
    sent_query: &str,
    body: &str,
) -> Request<Body> {
    let timestamp = crate::clock::unix_seconds();
    let nonce = format!("v2-{}", crate::clock::unix_nanos());
    let signature = identity.sign(&crate::protocol::canonical_request_v2(
        method,
        path,
        signed_query,
        timestamp,
        &nonce,
        body.as_bytes(),
        &identity.account_id,
        &identity.device_id,
    ));
    let uri = if sent_query.is_empty() { path.to_string() } else { format!("{path}?{sent_query}") };
    Request::builder()
        .method(method)
        .uri(uri)
        .header("content-type", "application/json")
        .header("x-tao-account-id", &identity.account_id)
        .header("x-tao-device-id", &identity.device_id)
        .header("x-tao-timestamp", timestamp.to_string())
        .header("x-tao-nonce", nonce)
        .header("x-tao-signature", signature)
        .header("x-tao-signature-version", "v2")
        .body(Body::from(body.to_string()))
        .unwrap()
}

#[tokio::test]
async fn a_new_device_is_news_to_the_accounts_other_devices_and_pushes_them() {
    let (_google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let broker = std::sync::Arc::new(Broker::new());
    let router = super::router_with_services(broker.clone(), None, Some(std::sync::Arc::new(fcm)), None, None, None);
    let phone = HttpIdentity::new("alice-phone");
    register_named(&router, &phone, "Alice").await;
    // The first device is no news.
    assert_eq!(system_messages_of(&router, &phone, "").await, json!({ "messages": [], "has_more": false, "read_up_to_id": 0 }));
    assert!(inbox_body(&router, &phone).await.get("system_revision").is_none());
    assert!(server_info_capabilities(&router).await.contains(&json!("system-messages")));
    fcm_token(&router, &phone).await;

    let mac = add_named_device(&router, &phone, "alice-mac", "Alice's Mac").await;
    let body = system_messages_of(&router, &mac, "").await;
    let message = &body["messages"][0];
    assert_eq!(codes(&body), ["device.added"]);
    assert_eq!(message["severity"], "security");
    assert_eq!(message["params"], json!({ "device_id": "alice-mac", "label": "Alice's Mac" }));
    assert_eq!(message["text"], "A new device was connected to your account: Alice's Mac.");
    assert!(message["created_at_ms"].as_i64().unwrap() > 1_700_000_000_000);
    let id = message["id"].as_i64().unwrap();
    assert_eq!(inbox_body(&router, &phone).await["system_revision"], json!(id));

    // The old device's phone is woken; the new one is what the message is about.
    let pushed = tokio::time::timeout(Duration::from_secs(10), sent.recv()).await.expect("a push").expect("push");
    assert_eq!(
        pushed["message"],
        json!({
            "token": "fcm-registration-token",
            "data": { "kind": "system", "system_id": id.to_string(), "code": "device.added" },
            "android": { "priority": "HIGH" }
        })
    );

    // The same device again is refused and is no news; a bot gets none.
    let again = json!({ "device_id": "alice-mac", "label": "Alice's Mac" }).to_string();
    assert_eq!(call(&router, mac.request("POST", "/v1/devices", &again)).await.0, StatusCode::CONFLICT);
    assert_eq!(codes(&system_messages_of(&router, &phone, "").await), ["device.added"]);
    assert_eq!(system_messages_of(&router, &phone, &format!("?after={id}")).await["messages"], json!([]));
    unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
    let bot = broker.create_bot(Some("Echo".to_string())).unwrap();
    assert_eq!(broker.system_revision(&bot.account_id).unwrap(), 0);
}

#[tokio::test]
async fn read_up_to_grows_is_shared_and_never_passes_the_newest() {
    let router = super::router();
    let phone = HttpIdentity::new("phone");
    register(&router, &phone).await;
    let mac = add_named_device(&router, &phone, "mac", "Mac").await;
    let _ipad = add_named_device(&router, &phone, "ipad", "iPad").await;
    let body = system_messages_of(&router, &phone, "").await;
    let ids: Vec<i64> = body["messages"].as_array().unwrap().iter().map(|m| m["id"].as_i64().unwrap()).collect();
    assert_eq!(ids.len(), 2);
    let read = |device: &HttpIdentity, up_to: i64| device.request("PUT", "/v1/system-messages/read", &json!({ "up_to_id": up_to }).to_string());
    assert_eq!(call(&router, read(&phone, ids[0])).await, (StatusCode::OK, json!({ "read_up_to_id": ids[0] })));
    assert_eq!(system_messages_of(&router, &mac, "").await["read_up_to_id"], json!(ids[0]));
    // Lower changes nothing; past the newest stops at the newest.
    assert_eq!(call(&router, read(&mac, 0)).await.1, json!({ "read_up_to_id": ids[0] }));
    assert_eq!(call(&router, read(&mac, ids[1] + 1000)).await.1, json!({ "read_up_to_id": ids[1] }));
    // Paging.
    let first = system_messages_of(&router, &phone, "?limit=1").await;
    assert_eq!((first["messages"].as_array().unwrap().len(), &first["has_more"]), (1, &json!(true)));
    // Unsigned: refused.
    let unsigned = Request::get("/v1/system-messages").body(Body::empty()).unwrap();
    assert_eq!(call(&router, unsigned).await.0, StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn wipes_removals_rotations_and_invitations_are_told() {
    let (dir, broker, router, admin, phone, mac, bob) = wipe_setup("system-events", None).await;
    // wipe_setup added Alice's Mac: news to Alice.
    assert_eq!(codes(&system_messages_of(&router, &phone, "").await), ["device.added"]);

    let (status, _) = call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    assert_eq!(status, StatusCode::OK);
    let body = system_messages_of(&router, &mac, "").await;
    assert_eq!(codes(&body), ["device.added", "device.wiped"]);
    assert_eq!(body["messages"][1]["params"], json!({ "device_id": "alice-phone", "label": "device", "by": "account" }));
    // Ordering it again is no news.
    let _ = call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    assert_eq!(codes(&system_messages_of(&router, &mac, "").await).len(), 2);

    let bob_mac = add_named_device(&router, &bob, "bob-mac", "Bob's Mac").await;
    let route = format!("/v1/server-admin/accounts/{}/devices/bob-mac", bob.account_id);
    let (status, _) = call(&router, with_token("DELETE", &route, SERVER_ADMIN_TOKEN, "")).await;
    assert_eq!(status, StatusCode::OK);
    let body = system_messages_of(&router, &bob, "").await;
    assert_eq!(codes(&body), ["device.added", "device.removed"]);
    assert_eq!(body["messages"][1]["params"], json!({ "device_id": "bob-mac", "label": "Bob's Mac", "by": "admin" }));
    assert_eq!(body["messages"][1]["text"], "Bob's Mac was removed from your account by the server admin.");
    drop(bob_mac);

    // A rotation, from Bob's phone (the removal made his keys due).
    let next = rekeyed(&bob.account_id, "bob-phone");
    let now = crate::clock::unix_millis();
    let (status, body) = call(&router, bob.request("POST", "/v1/accounts/me/keys/rotate", &rotation_body(&bob.account_id, 1, &bob, &next, now, json!([])))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let body = system_messages_of(&router, &next, "").await;
    assert_eq!(codes(&body), ["device.added", "device.removed", "keys.rotated"]);
    assert_eq!(body["messages"][2]["params"]["device_id"], "bob-phone");

    // An invitation brings Dana: the admin hears of it, Dana does not.
    let invite = create_invite(&router, json!({ "circle": "member" })).await;
    let dana = HttpIdentity::new("dana-phone");
    let (status, body) = call(&router, registration_request(&dana, invite["code"].as_str(), None)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let body = system_messages_of(&router, &admin, "").await;
    assert_eq!(codes(&body), ["account.joined"]);
    assert_eq!(body["messages"][0]["severity"], "info");
    assert_eq!(body["messages"][0]["params"]["account_id"], json!(dana.account_id));
    assert_eq!(broker.system_revision(&dana.account_id).unwrap(), 0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn the_admin_announces_to_every_person_but_bots_and_frozen_accounts() {
    let f = frozen_setup("system-announce").await;
    freeze(&f.router, &f.carol.account_id).await;
    let route = "/v1/server-admin/system-messages";
    for (text, why) in [("", "empty"), ("   ", "blank"), (&"x".repeat(2001)[..], "too long")] {
        let body = json!({ "text": text }).to_string();
        assert_eq!(call(&f.router, with_token("POST", route, SERVER_ADMIN_TOKEN, &body)).await.0, StatusCode::BAD_REQUEST, "{why}");
    }
    let body = json!({ "text": "  The server is off on Saturday.  " }).to_string();
    // Only the admin: Alice is refused, the admin's device and the token work.
    assert_eq!(call(&f.router, f.alice.request("POST", route, &body)).await.0, StatusCode::FORBIDDEN);
    let (status, sent) = call(&f.router, f.admin.request("POST", route, &body)).await;
    // Admin, Alice and Bob; not Carol (frozen), not the bot.
    assert_eq!((status, sent), (StatusCode::OK, json!({ "sent": 3 })));
    let body = system_messages_of(&f.router, &f.alice_mac, "").await;
    let last = body["messages"].as_array().unwrap().last().unwrap().clone();
    assert_eq!((&last["code"], &last["severity"], &last["text"], &last["params"]),
        (&json!("announcement"), &json!("info"), &json!("The server is off on Saturday."), &json!({})));
    assert_eq!(f.broker.system_revision(&f.bot.account_id).unwrap(), 0);
    assert_eq!(f.broker.system_revision(&f.carol.account_id).unwrap(), 0);
    // The Server Admin app's command form.
    let instance = server_admin_app(&f.router, &f.admin).await["instance_id"].as_str().unwrap().to_string();
    let (status, body) = admin_event(&f.router, &f.admin, &instance, "announce-1",
        json!({ "type": "system.announce", "text": "Back on Sunday." })).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let body = system_messages_of(&f.router, &f.bob, "").await;
    assert_eq!(body["messages"].as_array().unwrap().last().unwrap()["text"], "Back on Sunday.");
    let (status, _) = admin_event(&f.router, &f.admin, &instance, "announce-2", json!({ "type": "system.announce" })).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    let _ = std::fs::remove_dir_all(&f.dir);
}

#[tokio::test]
async fn an_account_keeps_two_hundred_and_takes_them_along_when_deleted() {
    let dir = system_dir("cap");
    let path = dir.join("broker.sqlite3");
    let broker = std::sync::Arc::new(Broker::new_persistent(&path).unwrap());
    let router = super::router_with_broker(broker.clone());
    let alice = HttpIdentity::new("alice");
    register(&router, &alice).await;
    for round in 0..205 {
        broker.announce(&format!("note {round}")).unwrap();
    }
    let count = |sql: &str| -> i64 {
        rusqlite::Connection::open(&path).unwrap().query_row(sql, [], |row| row.get(0)).unwrap()
    };
    assert_eq!(count("SELECT COUNT(*) FROM system_messages"), 200);
    let body = system_messages_of(&router, &alice, "?limit=200").await;
    assert_eq!(body["messages"][0]["text"], "note 5");
    let (status, _) = call(&router, alice.request("PUT", "/v1/system-messages/read", r#"{"up_to_id": 1000000}"#)).await;
    assert_eq!(status, StatusCode::OK);
    let (status, _) = call(&router, alice.request("DELETE", "/v1/accounts/me", "")).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(count("SELECT COUNT(*) FROM system_messages"), 0);
    assert_eq!(count("SELECT COUNT(*) FROM system_message_reads"), 0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_database_at_36_gains_the_system_message_tables() {
    let dir = system_dir("schema-37");
    let path = dir.join("broker.sqlite3");
    drop(Broker::new_persistent(&path).unwrap());
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch("DROP TABLE system_message_reads; DROP TABLE system_messages; PRAGMA user_version = 36;").unwrap();
    drop(db);
    let broker = Broker::new_persistent(&path).unwrap();
    assert_eq!(broker.system_messages_watermark().unwrap(), 0);
    let db = rusqlite::Connection::open(&path).unwrap();
    assert_eq!(db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 49);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_socket_that_asks_hears_of_each_new_system_message() {
    let router = super::router();
    let address = serve(&router).await;
    let phone = HttpIdentity::new("phone");
    register(&router, &phone).await;
    let _mac = add_named_device(&router, &phone, "mac", "Mac").await;
    let first = system_messages_of(&router, &phone, "").await["messages"][0]["id"].as_i64().unwrap();
    // On connecting it hears the current revision, then each new one.
    let socket = open_live_socket_with(&router, address, &phone, "system=1&").await;
    let reader = socket.try_clone().unwrap();
    assert_eq!(next_json_frame(reader).await, json!({ "type": "system", "revision": first }));
    let _ipad = add_named_device(&router, &phone, "ipad", "iPad").await;
    let second = first + 1;
    assert_eq!(next_json_frame(socket).await, json!({ "type": "system", "revision": second }));
}

#[test]
fn the_shared_request_v2_vectors_verify_and_their_forgeries_do_not() {
    let vectors: Value = serde_json::from_str(include_str!("../../Bot/tests/envelope_vectors.json")).unwrap();
    let alice = vectors["alice"]["signing_public_key"].as_str().unwrap().to_string();
    let section = &vectors["request_v2"];
    let signed = |case: &Value, query: Option<String>| SignedRequest {
        account_id: section["account_id"].as_str().unwrap().to_string(),
        device_id: section["device_id"].as_str().unwrap().to_string(),
        timestamp: case["timestamp"].as_i64().unwrap(),
        nonce: case["nonce"].as_str().unwrap().to_string(),
        signature: case["signature"].as_str().unwrap().to_string(),
        v2_query: query,
        v3: None,
    };
    for case in section["valid"].as_array().unwrap() {
        let request = signed(case, Some(case["query"].as_str().unwrap().to_string()));
        let canonical = crate::protocol::canonical_signed_request(
            &request,
            case["method"].as_str().unwrap(),
            case["path"].as_str().unwrap(),
            case["body"].as_str().unwrap().as_bytes(),
        );
        assert_eq!(canonical, case["canonical"].as_str().unwrap(), "{}", case["name"]);
        crate::crypto::verify_ed25519(&alice, canonical.as_bytes(), &request.signature)
            .unwrap_or_else(|_| panic!("{} verifies", case["name"]));
    }
    for case in section["invalid"].as_array().unwrap() {
        let query = (case["signature_version"] == "v2").then(|| case["query"].as_str().unwrap().to_string());
        let request = signed(case, query);
        let canonical = crate::protocol::canonical_signed_request(
            &request,
            case["method"].as_str().unwrap(),
            case["path"].as_str().unwrap(),
            case["body"].as_str().unwrap().as_bytes(),
        );
        assert!(
            crate::crypto::verify_ed25519(&alice, canonical.as_bytes(), &request.signature).is_err(),
            "{} must not verify",
            case["name"]
        );
    }
}

#[tokio::test]
async fn v2_signs_the_query_and_v1_still_works() {
    let router = super::router();
    let alice = HttpIdentity::new("alice");
    register(&router, &alice).await;
    assert!(server_info_capabilities(&router).await.contains(&json!("request-v2")));
    let path = format!("/v1/history/{}", alice.device_id);
    let (status, body) = call(&router, v2_request(&alice, "GET", &path, "limit=5&before_sequence=9", "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, _) = call(&router, v2_request(&alice, "GET", "/v1/roster", "", "")).await;
    assert_eq!(status, StatusCode::OK);
    let (status, _) = call(&router, v2_request(&alice, "PUT", "/v1/system-messages/read", "", r#"{"up_to_id":0}"#)).await;
    assert_eq!(status, StatusCode::OK);
    // Changed or dropped on the way: refused.
    let (status, _) = call(&router, v2_request_sent_as(&alice, "GET", &path, "limit=5", "limit=500", "")).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let (status, _) = call(&router, v2_request_sent_as(&alice, "GET", &path, "limit=5", "", "")).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    // A v2 signature with its header taken off is checked as v1, and fails.
    let mut stripped = v2_request(&alice, "GET", "/v1/roster", "", "");
    stripped.headers_mut().remove("x-tao-signature-version");
    assert_eq!(call(&router, stripped).await.0, StatusCode::UNAUTHORIZED);
    // An unknown version is a 400; v1 is still taken, query or not.
    let mut unknown = v2_request(&alice, "GET", "/v1/roster", "", "");
    unknown.headers_mut().insert("x-tao-signature-version", axum::http::HeaderValue::from_static("v4"));
    assert_eq!(call(&router, unknown).await.0, StatusCode::BAD_REQUEST);
    // v1 signs the path alone, so a query rides along unsigned.
    let mut v1 = alice.request("GET", &path, "");
    *v1.uri_mut() = format!("{path}?limit=5").parse().unwrap();
    assert_eq!(call(&router, v1).await.0, StatusCode::OK);
    // A client cannot hand the broker its own idea of the raw query.
    let mut lying = v2_request_sent_as(&alice, "GET", &path, "limit=5", "limit=500", "");
    lying.headers_mut().insert(super::RAW_QUERY_HEADER, axum::http::HeaderValue::from_static("limit=5"));
    assert_eq!(call(&router, lying).await.0, StatusCode::UNAUTHORIZED);
    // The floor (TAO_REQUEST_MIN_VERSION, TAO_REQUEST_V1=off its alias): http_request_canon_tests.rs.
}

/// A live socket opened with a v2-signed handshake whose query asks for system frames.
#[tokio::test]
async fn a_v2_signed_socket_handshake_signs_its_query() {
    let router = super::router();
    let address = serve(&router).await;
    let phone = HttpIdentity::new("phone");
    register(&router, &phone).await;
    let handshake = |signed_query: &'static str, sent_query: &'static str| {
        let request = v2_request_sent_as(&phone, "GET", "/v1/live/phone", signed_query, sent_query, "");
        let headers: Vec<(String, String)> = request
            .headers()
            .iter()
            .filter(|(name, _)| name.as_str().starts_with("x-tao-"))
            .map(|(name, value)| (name.to_string(), value.to_str().unwrap().to_string()))
            .collect();
        tokio::task::spawn_blocking(move || {
            use std::io::{Read, Write};
            let mut stream = std::net::TcpStream::connect(address).unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            let extra: String = headers.iter().map(|(name, value)| format!("{name}: {value}\r\n")).collect();
            write!(
                stream,
                "GET /v1/live/phone?{sent_query} HTTP/1.1\r\nHost: {address}\r\nUpgrade: websocket\r\n\
                 Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
                 Sec-WebSocket-Version: 13\r\n{extra}\r\n"
            )
            .unwrap();
            let mut status = [0_u8; 12];
            stream.read_exact(&mut status).unwrap();
            String::from_utf8_lossy(&status).to_string()
        })
    };
    assert_eq!(handshake("system=1", "system=1").await.unwrap(), "HTTP/1.1 101");
    assert_eq!(handshake("system=1", "calls=1").await.unwrap(), "HTTP/1.1 401");
}

#[tokio::test]
async fn a_clock_off_by_more_than_the_window_is_told_the_servers_time() {
    let router = super::router();
    let alice = HttpIdentity::new("alice");
    register(&router, &alice).await;
    let mut request = alice.request("GET", "/v1/roster", "");
    request.headers_mut().insert("x-tao-timestamp", axum::http::HeaderValue::from(crate::clock::unix_seconds() - 3600));
    let (status, body) = call(&router, request).await;
    assert_eq!((status, &body["error"]), (StatusCode::BAD_REQUEST, &json!("clock_skew")));
    let server_time = body["server_time"].as_i64().unwrap();
    assert!((server_time - crate::clock::unix_seconds()).abs() <= 5);
    assert!(server_info_capabilities(&router).await.contains(&json!("clock-skew")));
}

#[test]
fn an_admin_token_shorter_than_32_characters_is_none() {
    assert_eq!(super::admin_token_from(None), Err(super::AdminTokenProblem::Unset));
    assert_eq!(super::admin_token_from(Some("   ")), Err(super::AdminTokenProblem::Unset));
    assert_eq!(super::admin_token_from(Some(&"a".repeat(31))), Err(super::AdminTokenProblem::TooShort));
    assert_eq!(super::admin_token_from(Some(&format!(" {} ", "a".repeat(32)))), Ok("a".repeat(32)));
    // An example's placeholder left in place is no token (.env.demo.example).
    assert_eq!(
        super::admin_token_from(Some("replace-with-strong-demo-admin-token")),
        Err(super::AdminTokenProblem::Placeholder)
    );
    assert!(SERVER_ADMIN_TOKEN.len() >= 32);
}

#[tokio::test]
async fn eleven_wrong_tokens_in_a_minute_stop_wrong_tokens_but_never_the_right_one() {
    let f = frozen_setup("admin-token-lockout").await;
    let route = "/v1/server-admin/reports";
    let wrong = || with_token("GET", route, "wrong-token-wrong-token-wrong-token", "");
    for attempt in 1..=10 {
        let (status, _) = call(&f.router, wrong()).await;
        assert_eq!(status, StatusCode::UNAUTHORIZED, "attempt {attempt}");
    }
    let eleventh = f.router.clone().oneshot(wrong()).await.unwrap();
    assert_eq!(eleventh.status(), StatusCode::TOO_MANY_REQUESTS);
    let retry_after: u64 = eleventh.headers()["retry-after"].to_str().unwrap().parse().unwrap();
    assert!((1..=60).contains(&retry_after), "{retry_after}");
    let (status, body) = call(&f.router, wrong()).await;
    assert_eq!((status, &body["error"]), (StatusCode::TOO_MANY_REQUESTS, &json!("too many admin token attempts")));
    assert!(body["retry_after"].as_u64().is_some());
    // The admin hears of it once.
    let body = system_messages_of(&f.router, &f.admin, "").await;
    assert_eq!(codes(&body), ["admin_token.failures"]);
    assert_eq!(body["messages"][0]["params"], json!({ "count": 11 }));
    // The admin's own device never waits.
    assert_eq!(call(&f.router, f.admin.request("GET", route, "")).await.0, StatusCode::OK);
    let _ = std::fs::remove_dir_all(&f.dir);
}

#[tokio::test]
async fn the_right_token_passes_after_twenty_wrong_ones_and_starts_the_count_over() {
    // S-38: anybody's wrong tokens cannot lock the operator out.
    let f = frozen_setup("admin-token-right-one").await;
    let route = "/v1/server-admin/reports";
    let wrong = || with_token("GET", route, "wrong-token-wrong-token-wrong-token", "");
    for _ in 0..20 {
        let (status, _) = call(&f.router, wrong()).await;
        assert!(matches!(status, StatusCode::UNAUTHORIZED | StatusCode::TOO_MANY_REQUESTS), "{status}");
    }
    let (status, body) = call(&f.router, with_token("GET", route, SERVER_ADMIN_TOKEN, "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    // The window is over: a wrong token is refused, not held off.
    assert_eq!(call(&f.router, wrong()).await.0, StatusCode::UNAUTHORIZED);
    let _ = std::fs::remove_dir_all(&f.dir);
}

#[tokio::test]
async fn counts_need_a_signature_or_the_token() {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let router = super::router();
    let alice = HttpIdentity::new("alice");
    register(&router, &alice).await;
    let (status, info) = call(&router, Request::get("/v1/server-info").body(Body::empty()).unwrap()).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(info["stats"]["account_count"], json!(0), "{info}");
    assert!(info["capabilities"].as_array().unwrap().contains(&json!("signed-stats")));
    let (status, stats) = call(&router, alice.request("GET", "/v1/server-info/stats", "")).await;
    assert_eq!((status, &stats["account_count"]), (StatusCode::OK, &json!(1)));
    let (status, stats) = call(&router, with_token("GET", "/v1/server-info/stats", SERVER_ADMIN_TOKEN, "")).await;
    assert_eq!((status, &stats["account_count"]), (StatusCode::OK, &json!(1)));
    let unsigned = Request::get("/v1/server-info/stats").body(Body::empty()).unwrap();
    assert_eq!(call(&router, unsigned).await.0, StatusCode::UNAUTHORIZED);
}
