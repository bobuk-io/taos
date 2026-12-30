// Frozen accounts (schema 29) over HTTP: docs/protocol.md "Frozen accounts". Included into
// `http::tests`, so it shares that module's helpers (and those of http_security_tests.rs).

/// The admin runs the server; Alice (a phone and a Mac) and Bob are each other's contacts, and Carol
/// is Bob's; a server-trusted bot Bob subscribed to. Calls are configured.
struct Frozen {
    dir: std::path::PathBuf,
    broker: std::sync::Arc<Broker>,
    router: Router,
    admin: HttpIdentity,
    alice: HttpIdentity,
    alice_mac: HttpIdentity,
    bob: HttpIdentity,
    carol: HttpIdentity,
    bot: crate::protocol::CreateBotResponse,
}

async fn frozen_setup(name: &str) -> Frozen {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
    let dir = security_dir(name);
    let admin = HttpIdentity::new("admin-mac");
    let broker = std::sync::Arc::new(
        Broker::new_persistent(dir.join("broker.sqlite3"))
            .unwrap()
            .with_admin_account_id(Some(&admin.account_id)),
    );
    let bot = broker.create_bot(Some("Echo".to_string())).unwrap();
    let router = calls_router(broker.clone());
    register_named(&router, &admin, "Admin").await;
    let alice = HttpIdentity::new("alice-phone");
    register_named(&router, &alice, "Alice").await;
    let alice_mac = add_named_device(&router, &alice, "alice-mac", "Alice's Mac").await;
    let bob = HttpIdentity::new("bob-phone");
    register_named(&router, &bob, "Bob").await;
    let carol = HttpIdentity::new("carol-phone");
    register_named(&router, &carol, "Carol").await;
    befriend(&router, &alice, &bob).await;
    befriend(&router, &bob, &carol).await;
    let subscribe = json!({ "target_account_id": bot.account_id }).to_string();
    let (status, body) = call(&router, bob.request("POST", "/v1/subscriptions/request", &subscribe)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    Frozen { dir, broker, router, admin, alice, alice_mac, bob, carol, bot }
}

fn frozen_error(account_id: &str) -> Value {
    json!({ "error": "account_frozen", "account_id": account_id })
}

async fn freeze(router: &Router, account_id: &str) -> Value {
    let route = format!("/v1/server-admin/accounts/{account_id}/freeze");
    let (status, body) = call(router, with_token("POST", &route, SERVER_ADMIN_TOKEN, "{}")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body
}

async fn unfreeze(router: &Router, account_id: &str) -> Value {
    let route = format!("/v1/server-admin/accounts/{account_id}/unfreeze");
    let (status, body) = call(router, with_token("POST", &route, SERVER_ADMIN_TOKEN, "{}")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body
}

#[tokio::test]
async fn a_frozen_account_signs_nothing_but_the_read_of_its_freeze() {
    let f = frozen_setup("freeze-signed").await;
    let (status, before) = call(&f.router, f.alice.request("GET", "/v1/accounts/me/freeze", "")).await;
    assert_eq!(
        (status, before),
        (StatusCode::OK, json!({ "account_id": f.alice.account_id, "frozen": false, "frozen_at": null }))
    );
    let frozen = freeze(&f.router, &f.alice.account_id).await;
    assert_eq!(frozen["frozen"], true);
    let frozen_at = frozen["frozen_at"].as_i64().unwrap();
    let refused = frozen_error(&f.alice.account_id);
    for device in [&f.alice, &f.alice_mac] {
        for (method, path, body) in [
            ("GET", format!("/v1/inbox/{}", device.device_id), String::new()),
            ("GET", "/v1/roster".to_string(), String::new()),
            ("GET", "/v1/devices".to_string(), String::new()),
            ("POST", "/v1/live-tickets".to_string(), String::new()),
            ("POST", "/v1/devices".to_string(), json!({ "device_id": "alice-ipad", "label": "iPad" }).to_string()),
            ("POST", "/v1/messages".to_string(), device.message(&f.bob.account_id, "from-frozen", None, None)),
            ("PUT", "/v1/accounts/me/profile".to_string(), json!({ "display_name": "A" }).to_string()),
            ("DELETE", "/v1/accounts/me".to_string(), String::new()),
            ("GET", format!("/v1/accounts/{}", f.bob.account_id), String::new()),
        ] {
            let (status, error) = call(&f.router, device.request(method, &path, &body)).await;
            assert_eq!((status, error), (StatusCode::FORBIDDEN, refused.clone()), "{method} {path}");
        }
        // The one thing it may read, from any of its devices.
        let (status, own) = call(&f.router, device.request("GET", "/v1/accounts/me/freeze", "")).await;
        assert_eq!(
            (status, own),
            (StatusCode::OK, json!({ "account_id": f.alice.account_id, "frozen": true, "frozen_at": frozen_at }))
        );
    }
    // A bad signature is still 401.
    let mut forged = f.alice.request("GET", "/v1/accounts/me/freeze", "");
    forged.headers_mut().insert("x-tao-signature", "AAAA".parse().unwrap());
    assert_eq!(call(&f.router, forged).await.0, StatusCode::UNAUTHORIZED);
    // The account is not deleted: nothing went.
    let db = f.dir.join("broker.sqlite3");
    assert_eq!(count(&db, "SELECT COUNT(*) FROM devices WHERE account_id = ?1", &[&f.alice.account_id]), 2);

    // Others see the mark; freezing again keeps the first time.
    let (_, account) = call(&f.router, f.bob.request("GET", &format!("/v1/accounts/{}", f.alice.account_id), "")).await;
    assert_eq!(account["frozen"], true);
    let (_, roster) = call(&f.router, f.bob.request("GET", "/v1/roster", "")).await;
    let entry = |roster: &Value, id: &str| {
        roster["contacts"].as_array().unwrap().iter().find(|c| c["account_id"] == id).cloned().unwrap()
    };
    assert_eq!(entry(&roster, &f.alice.account_id)["frozen"], true);
    assert!(entry(&roster, &f.carol.account_id).get("frozen").is_none(), "sent only when true");
    assert_eq!(freeze(&f.router, &f.alice.account_id).await["frozen_at"], frozen_at);

    // Unfreezing gives everything back.
    let unfrozen = unfreeze(&f.router, &f.alice.account_id).await;
    assert_eq!(unfrozen, json!({ "account_id": f.alice.account_id, "frozen": false, "frozen_at": null }));
    assert_eq!(call(&f.router, f.alice.request("GET", "/v1/roster", "")).await.0, StatusCode::OK);
    let (_, account) = call(&f.router, f.bob.request("GET", &format!("/v1/accounts/{}", f.alice.account_id), "")).await;
    assert!(account.get("frozen").is_none());
    assert_eq!(unfreeze(&f.router, &f.alice.account_id).await["frozen"], false);
    std::fs::remove_dir_all(f.dir).unwrap();
}

#[tokio::test]
async fn nothing_reaches_a_frozen_account() {
    let f = frozen_setup("freeze-reach").await;
    let db = f.dir.join("broker.sqlite3");
    send(&f.router, &f.bob, f.bob.message(&f.alice.account_id, "before", None, None)).await;
    freeze(&f.router, &f.alice.account_id).await;
    let messages_before = count(&db, "SELECT COUNT(*) FROM encrypted_messages", &[]);
    let files_before = count(&db, "SELECT COUNT(*) FROM encrypted_files", &[]);
    let refused = frozen_error(&f.alice.account_id);

    let file = json!({ "recipient_account_id": f.alice.account_id, "ciphertext": encode_b64(&[1; 40]) });
    let invite = json!({ "call_id": crate::calls::new_call_id(), "media": "audio",
                         "invite": call_invite(&f.bob, &f.alice.account_id) });
    let requests: Vec<(&str, Request<Body>)> = vec![
        ("message", f.bob.request("POST", "/v1/messages", &f.bob.message(&f.alice.account_id, "after", None, None))),
        ("file", f.bob.request("POST", "/v1/files", &file.to_string())),
        ("raw file", raw_upload(&f.bob, &f.alice.account_id, &[2; 40])),
        ("contact request", f.carol.request("POST", "/v1/subscriptions/request",
            &json!({ "target_account_id": f.alice.account_id }).to_string())),
        ("call", f.bob.request("POST", "/v1/calls", &invite.to_string())),
    ];
    for (name, request) in requests {
        let (status, body) = call(&f.router, request).await;
        assert_eq!((status, body), (StatusCode::FORBIDDEN, refused.clone()), "{name}");
    }
    // Not even the operator delivers to it.
    let operator = Request::post("/v1/admin/messages/send")
        .header("content-type", "application/json")
        .header("x-tao-admin-token", SERVER_ADMIN_TOKEN)
        .body(Body::from(f.bob.message(&f.alice.account_id, "operator", None, None)))
        .unwrap();
    assert_eq!(call(&f.router, operator).await, (StatusCode::FORBIDDEN, refused.clone()));
    assert_eq!(count(&db, "SELECT COUNT(*) FROM encrypted_messages", &[]), messages_before);
    assert_eq!(count(&db, "SELECT COUNT(*) FROM encrypted_files", &[]), files_before);
    let (_, pending) = call(&f.router, f.admin.request("GET", "/v1/server-admin", "")).await;
    assert_eq!(pending["stats"]["requested_subscription_count"], 0);

    // A frozen bot gets nothing either; a server-trusted bot's broadcast skips the frozen and says so.
    let alice_sub = json!({ "target_account_id": f.bot.account_id }).to_string();
    unfreeze(&f.router, &f.alice.account_id).await;
    assert_eq!(call(&f.router, f.alice.request("POST", "/v1/subscriptions/request", &alice_sub)).await.0, StatusCode::OK);
    freeze(&f.router, &f.alice.account_id).await;
    let plaintext = encode_b64(br#"{"version":"v1","kind":"tao-silence-message","text":"news"}"#);
    let (status, body) = call(&f.router, bot_request(&f.bot.token, "POST", "/v1/bot-api/messages",
        json!({ "recipient_account_id": f.alice.account_id, "plaintext_b64": plaintext }))).await;
    assert_eq!((status, body), (StatusCode::FORBIDDEN, refused.clone()));
    let (status, body) = call(&f.router, bot_request(&f.bot.token, "POST", "/v1/bot-api/broadcast",
        json!({ "plaintext_b64": plaintext }))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["recipient_count"], 1);
    assert_eq!(body["frozen"], json!([f.alice.account_id]));
    assert_eq!(body["blocked"], json!([]));

    // History stays; nothing refused is replayed after the unfreeze; new messages go through.
    unfreeze(&f.router, &f.alice.account_id).await;
    let inbox = message_ids(&inbox_of(&f.router, &f.alice).await);
    assert_eq!(inbox, ["before"]);
    send(&f.router, &f.bob, f.bob.message(&f.alice.account_id, "again", None, None)).await;
    assert_eq!(message_ids(&inbox_of(&f.router, &f.alice).await), ["before", "again"]);
    std::fs::remove_dir_all(f.dir).unwrap();
}

#[tokio::test]
async fn a_frozen_accounts_push_tokens_are_not_used() {
    let f = frozen_setup("freeze-push").await;
    for device in [&f.alice, &f.alice_mac] {
        let path = format!("/v1/devices/{}/push-token", device.device_id);
        let token = json!({ "platform": "apns", "token": crate::crypto::sha256_hex(format!("token-{}", device.device_id).as_bytes()),
                            "environment": "development", "bundle_id": "org.example.TaoS.iOS" });
        assert_eq!(call(&f.router, device.request("POST", &path, &token.to_string())).await.0, StatusCode::OK);
        let voip = format!("/v1/devices/{}/voip-token", device.device_id);
        let token = json!({ "token": crate::crypto::sha256_hex(format!("voip-{}", device.device_id).as_bytes()), "environment": "development",
                            "bundle_id": "org.example.TaoS.iOS" });
        assert_eq!(call(&f.router, device.request("POST", &voip, &token.to_string())).await.0, StatusCode::OK);
    }
    freeze(&f.router, &f.alice.account_id).await;
    assert!(f.broker.push_tokens(&f.alice.account_id).unwrap().is_empty());
    assert!(f.broker.voip_tokens(&f.alice.account_id).unwrap().is_empty());
    assert!(f.broker.push_token_for_device(&f.alice.account_id, "alice-phone").is_none());
    // The tokens stay: a wipe's signal still goes, and the unfreeze brings them back.
    assert!(f.broker.wipe_push_token_for_device(&f.alice.account_id, "alice-phone").is_some());
    unfreeze(&f.router, &f.alice.account_id).await;
    assert_eq!(f.broker.push_tokens(&f.alice.account_id).unwrap().len(), 2);
    assert_eq!(f.broker.voip_tokens(&f.alice.account_id).unwrap().len(), 2);
    std::fs::remove_dir_all(f.dir).unwrap();
}

#[tokio::test]
async fn who_may_freeze_whom() {
    let f = frozen_setup("freeze-who").await;
    // Not the admin, not a server-trusted bot, not an unknown account.
    for (account_id, status, error) in [
        (f.admin.account_id.as_str(), StatusCode::BAD_REQUEST,
         "this account is the server admin (TAO_ADMIN_ACCOUNT_ID) and cannot be frozen"),
        (f.bot.account_id.as_str(), StatusCode::BAD_REQUEST, "a server-trusted bot cannot be frozen"),
        ("nobody-at-all", StatusCode::NOT_FOUND, "account not found"),
    ] {
        let route = format!("/v1/server-admin/accounts/{account_id}/freeze");
        let answer = call(&f.router, with_token("POST", &route, SERVER_ADMIN_TOKEN, "{}")).await;
        assert_eq!(answer, (status, json!({ "error": error })), "{account_id}");
    }
    // Only the admin: signed by anyone else it is 403.
    let route = format!("/v1/server-admin/accounts/{}/freeze", f.carol.account_id);
    assert_eq!(call(&f.router, f.bob.request("POST", &route, "{}")).await.0, StatusCode::FORBIDDEN);
    let (status, body) = call(&f.router, f.admin.request("POST", &route, "{}")).await;
    assert_eq!((status, body["frozen"].clone()), (StatusCode::OK, json!(true)));
    let db = f.dir.join("broker.sqlite3");
    assert_eq!(count(&db, "SELECT COUNT(*) FROM accounts WHERE frozen_by = ?1", &[&f.admin.account_id]), 1);
    // The app's commands; the snapshot lists who is frozen.
    let instance = server_admin_app(&f.router, &f.admin).await["instance_id"].as_str().unwrap().to_string();
    let (status, body) = admin_event(&f.router, &f.admin, &instance, "freeze-bob",
        json!({ "type": "account.freeze", "account_id": f.bob.account_id })).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(call(&f.router, f.bob.request("GET", "/v1/roster", "")).await.1, frozen_error(&f.bob.account_id));
    let (status, _) = admin_event(&f.router, &f.admin, &instance, "freeze-admin",
        json!({ "type": "account.freeze", "account_id": f.admin.account_id })).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    let snapshot = admin_state(&f.router, &f.admin, &instance).await;
    let frozen_at = |id: &str| listed(&snapshot, id).unwrap()["frozen_at"].clone();
    assert!(frozen_at(&f.bob.account_id).is_i64());
    assert!(frozen_at(&f.carol.account_id).is_i64());
    assert_eq!(frozen_at(&f.alice.account_id), Value::Null);
    assert_eq!(frozen_at(&f.bot.account_id), Value::Null);
    let (status, _) = admin_event(&f.router, &f.admin, &instance, "unfreeze-bob",
        json!({ "type": "account.unfreeze", "account_id": f.bob.account_id })).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(call(&f.router, f.bob.request("GET", "/v1/roster", "")).await.0, StatusCode::OK);
    // A deletion is still a deletion, frozen or not.
    let route = format!("/v1/server-admin/accounts/{}", f.carol.account_id);
    assert_eq!(call(&f.router, with_token("DELETE", &route, SERVER_ADMIN_TOKEN, "")).await.0, StatusCode::OK);
    assert_eq!(call(&f.router, f.carol.request("GET", "/v1/roster", "")).await.0, StatusCode::GONE);
    assert!(server_info_capabilities(&f.router).await.contains(&json!("account-freeze")));
    std::fs::remove_dir_all(f.dir).unwrap();
}

#[tokio::test]
async fn a_live_socket_is_told_and_closed_and_no_ticket_reopens_it() {
    let f = frozen_setup("freeze-live").await;
    let address = serve(&f.router).await;
    let socket = open_live_socket(&f.router, address, &f.alice).await;
    let other = open_live_socket(&f.router, address, &f.alice_mac).await;
    // A ticket made before the freeze.
    let (_, ticket) = call(&f.router, f.alice.request("POST", "/v1/live-tickets", "")).await;
    let ticket = ticket["ticket"].as_str().unwrap().to_string();
    freeze(&f.router, &f.alice.account_id).await;
    for socket in [socket, other] {
        assert_eq!(next_json_frame(socket.try_clone().unwrap()).await, json!({ "type": "account_frozen" }));
        assert_eq!(next_frame_header(socket).await[0], 0x88, "a close frame");
    }
    let response = tokio::task::spawn_blocking(move || {
        use std::io::{Read, Write};
        let mut stream = std::net::TcpStream::connect(address).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        write!(
            stream,
            "GET /v1/live/alice-phone?ticket={ticket} HTTP/1.1\r\nHost: {address}\r\n\
             Upgrade: websocket\r\nConnection: Upgrade\r\n\
             Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        )
        .unwrap();
        let mut head = [0_u8; 12];
        stream.read_exact(&mut head).unwrap();
        String::from_utf8_lossy(&head).to_string()
    })
    .await
    .unwrap();
    assert_eq!(response, "HTTP/1.1 403");
    // Freezing again tells nobody anything new; after the unfreeze a socket opens again.
    freeze(&f.router, &f.alice.account_id).await;
    unfreeze(&f.router, &f.alice.account_id).await;
    open_live_socket(&f.router, address, &f.alice).await;
    std::fs::remove_dir_all(f.dir).unwrap();
}

#[tokio::test]
async fn a_frozen_accounts_bundles_and_we_copies() {
    let f = frozen_setup("freeze-bundles").await;
    let body = json!({ "account_ids": [f.alice.account_id] }).to_string();
    let (status, bundle) = call(&f.router, f.alice.request("POST", "/v1/contact-bundles", &body)).await;
    assert_eq!(status, StatusCode::OK, "{bundle}");
    let code = bundle["code"].as_str().unwrap().to_string();
    let path = format!("/v1/contact-bundles/{code}");
    let read = || Request::get(path.clone()).body(Body::empty()).unwrap();
    freeze(&f.router, &f.alice.account_id).await;
    // Its bundle reads as gone, and its code accepts nobody.
    assert_eq!(call(&f.router, read()).await.0, StatusCode::NOT_FOUND);
    let request = json!({ "target_account_id": f.alice.account_id, "bundle_code": code }).to_string();
    let answer = call(&f.router, f.carol.request("POST", "/v1/subscriptions/request", &request)).await;
    assert_eq!(answer, (StatusCode::FORBIDDEN, frozen_error(&f.alice.account_id)));
    unfreeze(&f.router, &f.alice.account_id).await;
    assert_eq!(call(&f.router, read()).await.0, StatusCode::OK);

    // We: a frozen member gets no copy and is not missing; GET /v1/we marks it.
    join_we(&f.broker, &[&f.alice, &f.bob, &f.carol]);
    freeze(&f.router, &f.carol.account_id).await;
    let (_, we) = call(&f.router, f.bob.request("GET", "/v1/we", "")).await;
    let marked: Vec<bool> = we["members"].as_array().unwrap().iter()
        .map(|member| member["frozen"].as_bool().unwrap_or(false)).collect();
    assert_eq!(marked, [false, false, true], "{we}");
    let copies = vec![we_copy(&f.bob, &f.alice, "we-1"), we_copy(&f.bob, &f.bob, "we-2"),
                      we_copy(&f.bob, &f.carol, "we-3")];
    let (status, sent) = send_we(&f.router, &f.bob, copies).await;
    assert_eq!(status, StatusCode::OK, "{sent}");
    assert_eq!(sent["accepted"].as_array().unwrap().len(), 2);
    assert_eq!(sent["rejected"], json!([{ "message_id": "we-3", "recipient_account_id": f.carol.account_id,
                                           "error": "account_frozen" }]));
    assert_eq!(sent["missing_account_ids"], json!([]));
    let (_, sent) = send_we(&f.router, &f.bob, vec![we_copy(&f.bob, &f.bob, "we-4")]).await;
    assert_eq!(sent["missing_account_ids"], json!([f.alice.account_id]));
    std::fs::remove_dir_all(f.dir).unwrap();
}

#[tokio::test]
async fn resolving_a_report_can_freeze_the_reported_account() {
    let (dir, router, admin, alice, bob, _) = report_setup("freeze-report").await;
    for (id, reported) in [(REPORT_A, &alice), (REPORT_B, &alice)] {
        let body = report_body(id, &reported.account_id, json!([]));
        let (status, created) = call(&router, bob.request("POST", "/v1/reports", &body.to_string())).await;
        assert_eq!(status, StatusCode::OK, "{created}");
    }
    let open = queue(&router, "").await;
    assert_eq!(open["reports"][0]["reported"]["frozen"], false);
    assert_eq!(open["reports"][0]["resolution_action"], Value::Null);
    // By the route with the token: an action the broker does not know is refused, and changes nothing.
    let route = format!("/v1/server-admin/reports/{REPORT_A}/resolve");
    let (status, _) = call(&router, with_token("POST", &route, SERVER_ADMIN_TOKEN, r#"{"action":"banned"}"#)).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(queue(&router, "").await["open_count"], 2);
    let (status, report) = call(&router, with_token("POST", &route, SERVER_ADMIN_TOKEN,
        r#"{"note":"switched off","action":"frozen"}"#)).await;
    assert_eq!(status, StatusCode::OK, "{report}");
    assert_eq!(report["status"], "resolved");
    assert_eq!(report["resolution_action"], "frozen");
    assert_eq!(report["resolution_note"], "switched off");
    assert_eq!(report["reported"]["frozen"], true);
    assert_eq!(call(&router, alice.request("GET", "/v1/roster", "")).await.1, frozen_error(&alice.account_id));
    // The other report about the same account shows the freeze too; resolved by the app's command
    // with the same action, it records it (the account stays frozen).
    let open = queue(&router, "").await;
    assert_eq!(open["reports"][0]["reported"]["frozen"], true);
    let instance = server_admin_app(&router, &admin).await["instance_id"].as_str().unwrap().to_string();
    let (status, body) = admin_event(&router, &admin, &instance, "resolve-b",
        json!({ "type": "report.resolve", "report_id": REPORT_B, "action": "frozen" })).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let all = queue(&router, "?status=all").await;
    let actions: Vec<Value> = all["reports"].as_array().unwrap().iter()
        .map(|report| report["resolution_action"].clone()).collect();
    assert_eq!(actions, [json!("frozen"), json!("frozen")]);
    // A report about an account that cannot be frozen stays open.
    let body = report_body("cccccccc-3333-4333-8333-333333333333", &admin.account_id, json!([]));
    call(&router, bob.request("POST", "/v1/reports", &body.to_string())).await;
    let (status, _) = admin_event(&router, &admin, &instance, "resolve-c",
        json!({ "type": "report.resolve", "report_id": "cccccccc-3333-4333-8333-333333333333",
                "action": "frozen" })).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(queue(&router, "").await["open_count"], 1);
    std::fs::remove_dir_all(dir).unwrap();
}
