// The security block (schema 27) over HTTP: docs/protocol.md "Orphan files", "Blocking", "Reports",
// "Remote wipe", "What a push carries", "The broker's public address". Included into `http::tests`,
// so it shares that module's helpers.

/// `envelope` (JSON) with the unsigned `file_ids` hint added.
fn with_file_ids(envelope: String, file_ids: &[&str]) -> String {
    let mut value: Value = serde_json::from_str(&envelope).unwrap();
    value["file_ids"] = json!(file_ids);
    value.to_string()
}

fn security_dir(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tao-security-{name}-{}",
        crate::clock::unix_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// Two accounts with a device each and an accepted subscription, on a broker kept in `dir`.
async fn security_pair(
    dir: &std::path::Path,
    admin: Option<&HttpIdentity>,
) -> (std::sync::Arc<Broker>, Router) {
    let broker = Broker::new_persistent(dir.join("broker.sqlite3"))
        .unwrap()
        .with_admin_account_id(admin.map(|admin| admin.account_id.as_str()));
    let broker = std::sync::Arc::new(broker);
    let router = super::router_with_broker(broker.clone());
    (broker, router)
}

#[tokio::test]
async fn file_ids_are_recorded_and_unknown_ids_skipped() {
    let dir = security_dir("file-ids");
    let (_, router) = security_pair(&dir, None).await;
    let alice = HttpIdentity::new("alice-mac");
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &alice).await;
    register(&router, &bob).await;
    accept_each_other(&router, &alice, &bob).await;
    let file_id = upload(&router, &alice, &bob, &[7; 64]).await;
    let unknown = "0123456789abcdef0123456789abcdef";
    let db = dir.join("broker.sqlite3");
    assert_eq!(
        count(&db, "SELECT refs_tracked FROM encrypted_files WHERE file_id = ?1", &[&file_id]),
        1,
        "a file uploaded now has its references tracked"
    );

    let envelope = with_file_ids(alice.message(&bob.account_id, "with-file", None, None), &[&file_id, unknown]);
    send(&router, &alice, envelope).await;
    assert_eq!(
        count(&db, "SELECT COUNT(*) FROM encrypted_file_refs WHERE message_id = 'with-file'", &[]),
        1
    );
    assert_eq!(
        count(&db, "SELECT COUNT(*) FROM encrypted_file_refs WHERE file_id = ?1", &[&file_id]),
        1
    );
    // The retry with the same hint is the same message.
    let retry = with_file_ids(alice.message(&bob.account_id, "with-file", None, None), &[&file_id]);
    send(&router, &alice, retry).await;

    // Malformed hints are refused.
    for bad in [
        json!([]),
        json!(["not-hex"]),
        json!(["0123456789ABCDEF0123456789ABCDEF"]),
        json!((0..33).map(|n| format!("{n:032x}")).collect::<Vec<_>>()),
    ] {
        let mut value: Value =
            serde_json::from_str(&alice.message(&bob.account_id, "bad-file-ids", None, None)).unwrap();
        value["file_ids"] = bad.clone();
        let (status, body) =
            call(&router, alice.request("POST", "/v1/messages", &value.to_string())).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{bad} {body}");
    }

    // Never echoed: not in the inbox, not in history.
    let (_, inbox) = call(&router, bob.request("GET", "/v1/inbox/bob-phone", "")).await;
    assert!(inbox.to_string().contains("with-file"));
    assert!(!inbox.to_string().contains("file_ids"));
    let (_, history) = call(&router, bob.request("GET", "/v1/history/bob-phone", "")).await;
    assert!(!history.to_string().contains("file_ids"));

    // Deleting the message takes the reference with it.
    rusqlite::Connection::open(&db)
        .unwrap()
        .execute("DELETE FROM encrypted_messages WHERE message_id = 'with-file'", [])
        .unwrap();
    assert_eq!(count(&db, "SELECT COUNT(*) FROM encrypted_file_refs", &[]), 0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn orphan_scan_reports_each_category() {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let dir = security_dir("orphans");
    let admin = HttpIdentity::new("admin-mac");
    let (broker, router) = security_pair(&dir, Some(&admin)).await;
    let alice = HttpIdentity::new("alice-mac");
    let bob = HttpIdentity::new("bob-phone");
    register_named(&router, &admin, "Admin").await;
    register(&router, &alice).await;
    register(&router, &bob).await;
    accept_each_other(&router, &alice, &bob).await;
    let db = dir.join("broker.sqlite3");

    // Before the first scan there is no report.
    let (status, report) = call(
        &router,
        with_token("GET", "/v1/server-admin/files/report", SERVER_ADMIN_TOKEN, ""),
    )
    .await;
    assert_eq!((status, report), (StatusCode::OK, Value::Null));

    let referenced = upload(&router, &alice, &bob, &[1; 40]).await;
    let orphan = upload(&router, &alice, &bob, &[2; 50]).await;
    let young = upload(&router, &alice, &bob, &[3; 60]).await;
    let old = upload(&router, &alice, &bob, &[4; 70]).await;
    let gone = upload(&router, &alice, &bob, &[5; 80]).await;
    send(
        &router,
        &alice,
        with_file_ids(alice.message(&bob.account_id, "points", None, None), &[&referenced]),
    )
    .await;
    let day_ago = crate::clock::unix_millis() - 25 * 60 * 60 * 1000;
    let write = rusqlite::Connection::open(&db).unwrap();
    // Uploaded more than a day ago: the referenced one, the orphan and the missing one.
    for file_id in [&referenced, &orphan, &gone] {
        write
            .execute(
                "UPDATE encrypted_files SET created_at = ?1 WHERE file_id = ?2",
                rusqlite::params![day_ago, file_id],
            )
            .unwrap();
    }
    // Uploaded before schema 27: counted, not judged.
    write
        .execute(
            "UPDATE encrypted_files SET refs_tracked = 0, created_at = ?1 WHERE file_id = ?2",
            rusqlite::params![day_ago, old],
        )
        .unwrap();
    drop(write);
    // A blob gone from disk, a stray blob, and an upload still being written.
    let blob_of = |file_id: &str| {
        dir.join("files")
            .join(&alice.account_id)
            .join("chat")
            .join(format!("{file_id}.enc"))
    };
    std::fs::remove_file(blob_of(&gone)).unwrap();
    let stray_id = "fedcba9876543210fedcba9876543210";
    std::fs::write(blob_of(stray_id), [9; 33]).unwrap();
    std::fs::write(
        dir.join("files").join(&alice.account_id).join("chat").join(format!("{stray_id}.abc.tmp")),
        [9; 33],
    )
    .unwrap();

    let (status, report) = call(
        &router,
        with_token("POST", "/v1/server-admin/files/scan", SERVER_ADMIN_TOKEN, "{}"),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{report}");
    assert_eq!(report["unreferenced"]["count"], 2, "{report}");
    assert_eq!(report["unreferenced"]["bytes"], 50 + 80);
    let unreferenced: Vec<&str> = report["unreferenced"]["files"]
        .as_array()
        .unwrap()
        .iter()
        .map(|file| file["file_id"].as_str().unwrap())
        .collect();
    assert!(unreferenced.contains(&orphan.as_str()) && unreferenced.contains(&gone.as_str()));
    assert!(!unreferenced.contains(&young.as_str()), "a file younger than a day is not judged");
    let first = &report["unreferenced"]["files"][0];
    assert_eq!(first["owner_account_id"], alice.account_id);
    assert_eq!(first["recipient_account_id"], bob.account_id);
    assert_eq!(first["chat_id"], Value::Null);
    assert_eq!(report["untracked"], json!({"count": 1, "bytes": 70}));
    assert_eq!(report["missing_blobs"]["count"], 1);
    assert_eq!(report["missing_blobs"]["files"][0]["file_id"], gone);
    assert_eq!(report["stray_blobs"]["count"], 1);
    assert_eq!(report["stray_blobs"]["bytes"], 33);
    assert_eq!(
        report["stray_blobs"]["paths"],
        json!([format!("{}/chat/{stray_id}.enc", alice.account_id)])
    );
    assert!(report["scanned_at"].as_i64().unwrap() > day_ago);
    // Nothing was deleted.
    assert_eq!(count(&db, "SELECT COUNT(*) FROM encrypted_files", &[]), 5);
    assert!(blob_of(stray_id).is_file());

    // The latest report is in the snapshot and on its own route.
    let (_, snapshot) = call(&router, with_token("GET", "/v1/server-admin", SERVER_ADMIN_TOKEN, "")).await;
    assert_eq!(snapshot["files_report"], report);
    let (_, latest) = call(
        &router,
        with_token("GET", "/v1/server-admin/files/report", SERVER_ADMIN_TOKEN, ""),
    )
    .await;
    assert_eq!(latest, report);

    // The admin's app runs it as a command, and the next snapshot has the new result.
    let instance = server_admin_app(&router, &admin).await["instance_id"]
        .as_str()
        .unwrap()
        .to_string();
    std::fs::remove_file(blob_of(stray_id)).unwrap();
    let (status, body) =
        admin_event(&router, &admin, &instance, "scan-1", json!({"type": "files.scan"})).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let state = admin_state(&router, &admin, &instance).await;
    assert_eq!(state["files_report"]["stray_blobs"]["count"], 0);

    // One scan at a time.
    broker.hold_files_scan(true);
    let (status, body) = call(
        &router,
        with_token("POST", "/v1/server-admin/files/scan", SERVER_ADMIN_TOKEN, "{}"),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    let (status, _) =
        admin_event(&router, &admin, &instance, "scan-2", json!({"type": "files.scan"})).await;
    assert_eq!(status, StatusCode::CONFLICT);
    broker.hold_files_scan(false);
    // Only the operator and the admin scan.
    let (status, _) = call(&router, alice.request("POST", "/v1/server-admin/files/scan", "{}")).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn file_quota_is_off_by_default() {
    let dir = security_dir("quota");
    let (broker, router) = security_pair(&dir, None).await;
    assert_eq!(broker.file_owner_quota_bytes(), 0);
    let alice = HttpIdentity::new("alice-mac");
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &alice).await;
    register(&router, &bob).await;
    accept_each_other(&router, &alice, &bob).await;
    for byte in 0..3u8 {
        upload(&router, &alice, &bob, &[byte; 1024]).await;
    }
    let (_, snapshot_config) = (0, super::server_admin_config(&broker, None));
    let quota = snapshot_config
        .iter()
        .find(|row| row.name == "TAO_FILE_OWNER_QUOTA_BYTES")
        .unwrap();
    assert_eq!(quota.value.as_deref(), Some("0"));
    let history = snapshot_config
        .iter()
        .find(|row| row.name == "TAO_HISTORY_LIMIT")
        .unwrap();
    assert_eq!(history.value.as_deref(), Some("0"));
    std::fs::remove_dir_all(dir).unwrap();
}

// ---- Blocking (docs/protocol.md "Blocking") ----

fn bot_request(token: &str, method: &str, path: &str, body: Value) -> Request<Body> {
    Request::builder()
        .method(method)
        .uri(path)
        .header("authorization", format!("Bearer {token}"))
        .header("content-type", "application/json")
        .body(Body::from(body.to_string()))
        .unwrap()
}

fn raw_upload(identity: &HttpIdentity, recipient: &str, bytes: &[u8]) -> Request<Body> {
    let path = format!("/v1/files/raw/{recipient}");
    let timestamp = crate::clock::unix_seconds();
    let nonce = encode_b64(&crate::clock::unix_nanos().to_be_bytes());
    let signature = identity.sign(&crate::protocol::canonical_request(
        "POST",
        &path,
        timestamp,
        &nonce,
        bytes,
        &identity.account_id,
        &identity.device_id,
    ));
    Request::builder()
        .method("POST")
        .uri(path)
        .header("content-type", "application/octet-stream")
        .header("x-tao-account-id", &identity.account_id)
        .header("x-tao-device-id", &identity.device_id)
        .header("x-tao-timestamp", timestamp.to_string())
        .header("x-tao-nonce", nonce)
        .header("x-tao-signature", signature)
        .body(Body::from(bytes.to_vec()))
        .unwrap()
}

async fn block(router: &Router, blocker: &HttpIdentity, blocked: &str) -> Value {
    let (status, body) = call(router, blocker.request("PUT", &format!("/v1/blocks/{blocked}"), "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body
}

#[tokio::test]
async fn blocked_sender_is_refused_everywhere() {
    unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
    let dir = security_dir("blocked");
    let broker = std::sync::Arc::new(Broker::new_persistent(dir.join("broker.sqlite3")).unwrap());
    let bot = broker.create_bot(Some("Echo".to_string())).unwrap();
    let router = calls_router(broker.clone());
    let db = dir.join("broker.sqlite3");
    let alice = HttpIdentity::new("alice-phone");
    let bob = HttpIdentity::new("bob-phone");
    register_named(&router, &alice, "Alice").await;
    register_named(&router, &bob, "Bob").await;
    accept_each_other(&router, &alice, &bob).await;
    let subscribe = json!({ "target_account_id": bot.account_id }).to_string();
    assert_eq!(
        call(&router, alice.request("POST", "/v1/subscriptions/request", &subscribe)).await.0,
        StatusCode::OK
    );
    let grant = format!("/v1/delegations/{}", bob.account_id);
    let (status, body) =
        call(&router, alice.request("PUT", &grant, r#"{"scope":"self-sync"}"#)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, app) = call(
        &router,
        bot_request(&bot.token, "POST", "/v1/bot-api/mini-apps", json!({
            "recipient_account_id": alice.account_id, "title": "Tasks",
            "html": "<!doctype html><html><body>Tasks</body></html>"
        })),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{app}");
    let instance = app["instance_id"].as_str().unwrap().to_string();
    // Before the block, a message gets through.
    send(&router, &bob, bob.message(&alice.account_id, "before", None, None)).await;

    let blocked = block(&router, &alice, &bob.account_id).await;
    assert_eq!(blocked["account_id"], bob.account_id);
    block(&router, &alice, &bot.account_id).await;
    let messages_before = count(&db, "SELECT COUNT(*) FROM encrypted_messages", &[]);
    let files_before = count(&db, "SELECT COUNT(*) FROM encrypted_files", &[]);

    let file = json!({ "recipient_account_id": alice.account_id, "ciphertext": encode_b64(&[1; 40]) });
    let invite = json!({ "call_id": crate::calls::new_call_id(), "media": "audio",
                         "invite": call_invite(&bob, &alice.account_id) });
    let banner = bob.message(&alice.account_id, "banner-1", None, None);
    let delegated = bob.delegated_envelope(&alice.account_id, &alice.account_id, "delegated-1");
    let person_requests: Vec<(&str, Request<Body>)> = vec![
        ("message", bob.request("POST", "/v1/messages", &bob.message(&alice.account_id, "after", None, None))),
        ("file", bob.request("POST", "/v1/files", &file.to_string())),
        ("raw file", raw_upload(&bob, &alice.account_id, &[2; 40])),
        ("contact request", bob.request("POST", "/v1/subscriptions/request",
            &json!({ "target_account_id": alice.account_id }).to_string())),
        ("call", bob.request("POST", "/v1/calls", &invite.to_string())),
        ("banner", bob.request("PUT", &format!("/v1/bot/chats/{}/banner", alice.account_id), &banner)),
        ("contact bundle", bob.request("POST", "/v1/contact-bundles",
            &json!({ "account_ids": [alice.account_id] }).to_string())),
        ("delegated", bob.request("POST", "/v1/delegated-messages", &delegated)),
    ];
    for (name, request) in person_requests {
        let (status, body) = call(&router, request).await;
        assert_eq!((status, body), (StatusCode::FORBIDDEN, json!({ "error": "blocked" })), "{name}");
    }
    let plaintext = encode_b64(br#"{"version":"v1","kind":"tao-silence-message","text":"hi"}"#);
    let bot_requests: Vec<(&str, Request<Body>)> = vec![
        ("bot message", bot_request(&bot.token, "POST", "/v1/bot-api/messages",
            json!({ "recipient_account_id": alice.account_id, "plaintext_b64": plaintext }))),
        ("bot file", bot_request(&bot.token, "POST", "/v1/bot-api/files", file.clone())),
        ("bot call", bot_request(&bot.token, "POST", "/v1/bot-api/calls",
            json!({ "recipient_account_id": alice.account_id }))),
        ("bot mini app", bot_request(&bot.token, "POST", "/v1/bot-api/mini-apps", json!({
            "recipient_account_id": alice.account_id, "title": "Again",
            "html": "<!doctype html><html><body>Again</body></html>" }))),
        ("bot mini app state", bot_request(&bot.token, "PUT",
            &format!("/v1/bot-api/mini-apps/{instance}/state"),
            json!({ "expected_version": 0, "state": { "done": true } }))),
    ];
    for (name, request) in bot_requests {
        let (status, body) = call(&router, request).await;
        assert_eq!((status, body), (StatusCode::FORBIDDEN, json!({ "error": "blocked" })), "{name}");
    }
    let raw = Request::post(format!("/v1/bot-api/files/raw/{}", alice.account_id))
        .header("authorization", format!("Bearer {}", bot.token))
        .header("content-type", "application/octet-stream")
        .body(Body::from(vec![3u8; 40]))
        .unwrap();
    assert_eq!(call(&router, raw).await.0, StatusCode::FORBIDDEN);

    // Nothing was stored, nothing rang.
    assert_eq!(count(&db, "SELECT COUNT(*) FROM encrypted_messages", &[]), messages_before);
    assert_eq!(count(&db, "SELECT COUNT(*) FROM encrypted_files", &[]), files_before);
    assert_eq!(count(&db, "SELECT COUNT(*) FROM contact_bundles", &[]), 0);
    let (_, calls) = call(&router, alice.request("GET", "/v1/calls", "")).await;
    assert_eq!(calls["calls"], json!([]));

    // What already happened stays; the blocker still writes; the blocked one's own copies go on.
    let (_, inbox) = call(&router, alice.request("GET", "/v1/inbox/alice-phone", "")).await;
    assert!(inbox.to_string().contains("\"before\""));
    send(&router, &alice, alice.message(&bob.account_id, "from-alice", None, None)).await;
    send(&router, &bob, bob.message(&bob.account_id, "bob-self", None, None)).await;

    // The list, newest first; blocking again keeps the first time; oneself and strangers are refused.
    let first = block(&router, &alice, &bob.account_id).await;
    assert_eq!(first["blocked_at"], blocked["blocked_at"]);
    let (_, list) = call(&router, alice.request("GET", "/v1/blocks", "")).await;
    let listed: Vec<&str> = list["blocks"].as_array().unwrap().iter()
        .map(|row| row["account_id"].as_str().unwrap()).collect();
    assert_eq!(listed.len(), 2);
    assert!(listed.contains(&bob.account_id.as_str()) && listed.contains(&bot.account_id.as_str()));
    let (status, body) = call(&router, alice.request("PUT", &format!("/v1/blocks/{}", alice.account_id), "")).await;
    assert_eq!((status, body), (StatusCode::BAD_REQUEST, json!({ "error": "an account cannot block itself" })));
    let (status, _) = call(&router, alice.request("PUT", "/v1/blocks/nobody-at-all", "")).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    // Bob's list is his own.
    let (_, bobs) = call(&router, bob.request("GET", "/v1/blocks", "")).await;
    assert_eq!(bobs, json!({ "blocks": [] }));
    assert!(server_info_capabilities(&router).await.contains(&json!("blocks")));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn unblock_restores_delivery_without_a_new_request() {
    let dir = security_dir("unblock");
    let (_, router) = security_pair(&dir, None).await;
    let alice = HttpIdentity::new("alice-phone");
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &alice).await;
    register(&router, &bob).await;
    accept_each_other(&router, &alice, &bob).await;
    block(&router, &alice, &bob.account_id).await;
    let refused = bob.message(&alice.account_id, "m1", None, None);
    assert_eq!(call(&router, bob.request("POST", "/v1/messages", &refused)).await.0, StatusCode::FORBIDDEN);
    let path = format!("/v1/blocks/{}", bob.account_id);
    let (status, body) = call(&router, alice.request("DELETE", &path, "")).await;
    assert_eq!((status, body), (StatusCode::OK, json!({ "account_id": bob.account_id, "unblocked": true })));
    let (_, again) = call(&router, alice.request("DELETE", &path, "")).await;
    assert_eq!(again["unblocked"], false);
    // The subscription stayed accepted: the same message goes through now.
    send(&router, &bob, refused).await;
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn blocking_removes_the_pending_request() {
    let dir = security_dir("pending");
    let (_, router) = security_pair(&dir, None).await;
    let alice = HttpIdentity::new("alice-phone");
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &alice).await;
    register(&router, &bob).await;
    let request = json!({ "target_account_id": alice.account_id }).to_string();
    assert_eq!(call(&router, bob.request("POST", "/v1/subscriptions/request", &request)).await.0, StatusCode::OK);
    let (_, pending) = call(&router, alice.request("GET", "/v1/subscriptions/pending", "")).await;
    assert!(pending.to_string().contains(&bob.account_id));
    block(&router, &alice, &bob.account_id).await;
    let (_, pending) = call(&router, alice.request("GET", "/v1/subscriptions/pending", "")).await;
    assert!(!pending.to_string().contains(&bob.account_id), "{pending}");
    let (status, body) = call(&router, bob.request("POST", "/v1/subscriptions/request", &request)).await;
    assert_eq!((status, body), (StatusCode::FORBIDDEN, json!({ "error": "blocked" })));
    // After unblocking, a new request is pending again.
    call(&router, alice.request("DELETE", &format!("/v1/blocks/{}", bob.account_id), "")).await;
    assert_eq!(call(&router, bob.request("POST", "/v1/subscriptions/request", &request)).await.0, StatusCode::OK);
    let (_, pending) = call(&router, alice.request("GET", "/v1/subscriptions/pending", "")).await;
    assert!(pending.to_string().contains(&bob.account_id));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn broadcast_skips_blocked_recipients() {
    unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
    let broker = std::sync::Arc::new(Broker::new());
    let bot = broker.create_bot(Some("News".to_string())).unwrap();
    let router = super::router_with_broker(broker);
    let alice = HttpIdentity::new("alice-phone");
    let bob = HttpIdentity::new("bob-phone");
    for person in [&alice, &bob] {
        register(&router, person).await;
        let subscribe = json!({ "target_account_id": bot.account_id }).to_string();
        assert_eq!(call(&router, person.request("POST", "/v1/subscriptions/request", &subscribe)).await.0, StatusCode::OK);
    }
    block(&router, &alice, &bot.account_id).await;
    let plaintext = encode_b64(br#"{"version":"v1","kind":"tao-silence-message","text":"news"}"#);
    let (status, body) = call(
        &router,
        bot_request(&bot.token, "POST", "/v1/bot-api/broadcast", json!({ "plaintext_b64": plaintext })),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["recipient_count"], 1);
    assert_eq!(body["blocked"], json!([alice.account_id]));
    let (_, inbox) = call(&router, alice.request("GET", "/v1/inbox/alice-phone", "")).await;
    assert_eq!(inbox["messages"], json!([]));
    let (_, inbox) = call(&router, bob.request("GET", "/v1/inbox/bob-phone", "")).await;
    assert_eq!(inbox["messages"].as_array().unwrap().len(), 1);
}

// ---- Calls: one ringing call per pair (docs/protocol.md "Calls") ----

#[tokio::test]
async fn one_ringing_call_per_pair() {
    let router = calls_router(std::sync::Arc::new(Broker::new()));
    let (alice, bob, bob_mac) = call_pair(&router).await;
    let first = crate::calls::new_call_id();
    let (status, started) = place_call(&router, &alice, &bob.account_id, Some(&first)).await;
    assert_eq!(status, StatusCode::OK, "{started}");
    // Again from the caller, and from the callee the other way: refused, with the ringing call.
    for (caller, callee) in [(&alice, &bob.account_id), (&bob, &alice.account_id)] {
        let (status, body) = place_call(&router, caller, callee, None).await;
        assert_eq!(status, StatusCode::CONFLICT, "{body}");
        assert_eq!(body["error"], "call_already_ringing");
        assert_eq!(body["call"]["call_id"], first);
        assert_eq!(body["call"]["state"], "ringing");
    }
    // The callee sees the invite of the call that rings; the caller does not.
    let (_, body) = place_call(&router, &bob, &alice.account_id, None).await;
    assert!(body["call"].get("invite").is_some());
    let (_, body) = place_call(&router, &alice, &bob.account_id, None).await;
    assert!(body["call"].get("invite").is_none());
    // Once answered it no longer counts.
    let (status, _) = call(
        &router,
        bob_mac.request("POST", &format!("/v1/calls/{first}/answer"), "{}"),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let (status, body) = place_call(&router, &alice, &bob.account_id, None).await;
    assert_eq!(status, StatusCode::OK, "{body}");
}

// ---- Mini App events do not pile up ----

#[test]
fn mini_app_events_expire() {
    let dir = security_dir("events");
    let db = dir.join("broker.sqlite3");
    let broker = Broker::new_persistent(&db).unwrap();
    let now = crate::clock::unix_millis();
    let day = 24 * 60 * 60 * 1000;
    let write = rusqlite::Connection::open(&db).unwrap();
    write.execute_batch(
        "INSERT INTO accounts (account_id, signing_public_key, encryption_public_key, created_at)
         VALUES ('bot', 's', 'e', 0), ('person', 's', 'e', 0);
         INSERT INTO mini_apps (app_id, bot_account_id, title, html, created_at) VALUES ('app', 'bot', 'T', '<p>', 0);
         INSERT INTO mini_app_instances (instance_id, app_id, recipient_account_id, created_at) VALUES ('i', 'app', 'person', 0);",
    ).unwrap();
    for (event_id, created_at, acked_at) in [
        ("acked-old", now - 10 * day, Some(now - 8 * day)),
        ("acked-recent", now - 10 * day, Some(now - 6 * day)),
        ("pending-old", now - 31 * day, None),
        ("pending-recent", now - 29 * day, None),
    ] {
        write.execute(
            "INSERT INTO mini_app_events (event_id, instance_id, bot_account_id, sender_account_id,
                 event_json, created_at, acked_at) VALUES (?1, 'i', 'bot', 'person', '{}', ?2, ?3)",
            rusqlite::params![event_id, created_at, acked_at],
        ).unwrap();
    }
    drop(write);
    assert_eq!(broker.sweep_mini_app_events(now).unwrap(), 2);
    let left: Vec<String> = rusqlite::Connection::open(&db).unwrap()
        .prepare("SELECT event_id FROM mini_app_events ORDER BY event_id").unwrap()
        .query_map([], |row| row.get(0)).unwrap()
        .collect::<Result<_, _>>().unwrap();
    assert_eq!(left, ["acked-recent", "pending-recent"]);
    assert_eq!(broker.sweep_mini_app_events(now).unwrap(), 0);
    std::fs::remove_dir_all(dir).unwrap();
}

// ---- Reports (docs/protocol.md "Reports") ----

const VECTORS: &str = include_str!("../../Bot/tests/envelope_vectors.json");

/// The shared vectors' alice or bob, signing with the vector's key (seed `bytes((s+i)%256)`).
fn vector_identity(seed_start: u8, device_id: &str) -> HttpIdentity {
    let seed: Vec<u8> = (0..32u8).map(|i| seed_start.wrapping_add(i)).collect();
    let pair = Ed25519KeyPair::from_seed_unchecked(&seed).unwrap();
    let account_id = account_id_from_signing_key(&encode_b64(pair.public_key().as_ref())).unwrap();
    HttpIdentity { pkcs8: Vec::new(), pair, account_id, device_id: device_id.to_string() }
}

async fn register_with_encryption_key(router: &Router, identity: &HttpIdentity, encryption_key: &str) {
    let mut registration = AccountRegistration {
        display_name: None,
        signing_public_key: identity.public_key(),
        encryption_public_key: encryption_key.to_string(),
        key_bundle_signature: String::new(),
        key_bundle: None,
        invite_code: None,
    };
    registration.key_bundle_signature = identity.sign(&canonical_key_bundle(&registration));
    let request = Request::post("/v1/accounts")
        .header("content-type", "application/json")
        .body(Body::from(serde_json::to_string(&registration).unwrap()))
        .unwrap();
    let (status, body) = call(router, request).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    add_device(router, identity).await;
}

/// A broker with an admin, and the vectors' alice and bob, who sent bob the vector's envelope.
async fn report_setup(name: &str) -> (std::path::PathBuf, Router, HttpIdentity, HttpIdentity, HttpIdentity, Value) {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let vectors: Value = serde_json::from_str(VECTORS).unwrap();
    let dir = security_dir(name);
    let admin = HttpIdentity::new("admin-mac");
    let (_, router) = security_pair(&dir, Some(&admin)).await;
    register_named(&router, &admin, "Admin").await;
    let alice = vector_identity(1, "alice-mac");
    let bob = vector_identity(3, "bob-phone");
    assert_eq!(alice.account_id, vectors["alice"]["account_id"]);
    register_with_encryption_key(&router, &alice, vectors["alice"]["encryption_public_key"].as_str().unwrap()).await;
    register_with_encryption_key(&router, &bob, vectors["bob"]["encryption_public_key"].as_str().unwrap()).await;
    for (identity, name) in [(&alice, "Alice"), (&bob, "Bob")] {
        let profile = json!({ "display_name": name }).to_string();
        call(&router, identity.request("PUT", "/v1/accounts/me/profile", &profile)).await;
    }
    accept_each_other(&router, &alice, &bob).await;
    // The `message_key` vector is a v1 envelope: since the flag day the broker refuses one, so it
    // is put in as an envelope stored before it (docs/protocol.md "Envelope v1, read only").
    store_legacy_envelope(&dir, &vectors["message_key"]["envelope"]);
    (dir, router, admin, alice, bob, vectors)
}

/// A v1 envelope as the broker stored it before schema 30: `envelope_version` NULL.
fn store_legacy_envelope(dir: &std::path::Path, envelope: &Value) {
    let db = rusqlite::Connection::open(dir.join("broker.sqlite3")).unwrap();
    db.execute(
        "INSERT INTO encrypted_messages (message_id, sender_account_id, sender_device_id,
             recipient_account_id, sent_at, server_sequence, nonce, ciphertext, envelope_signature,
             accepted_at)
         VALUES (?1, ?2, ?3, ?4, ?5, (SELECT COALESCE(MAX(server_sequence), 0) + 1 FROM encrypted_messages),
                 ?6, ?7, ?8, ?9)",
        rusqlite::params![
            envelope["message_id"].as_str().unwrap(),
            envelope["sender_account_id"].as_str().unwrap(),
            envelope["sender_device_id"].as_str().unwrap(),
            envelope["recipient_account_id"].as_str().unwrap(),
            envelope["sent_at"].as_i64().unwrap(),
            envelope["nonce"].as_str().unwrap(),
            envelope["ciphertext"].as_str().unwrap(),
            envelope["envelope_signature"].as_str().unwrap(),
            crate::clock::unix_millis(),
        ],
    )
    .unwrap();
}

/// docs/protocol.md "Envelope v2": a v1 envelope is refused on every route that takes one, before
/// its signature is looked at; the same envelope stored before the flag day is handed out as it
/// was, without `version`; a v2 one is taken, kept with its version and reported with its own key.
#[tokio::test]
async fn only_v2_is_accepted_and_stored_v1_is_handed_out_as_it_was() {
    let (dir, router, _, alice, bob, vectors) = report_setup("envelope-v2").await;
    let legacy = &vectors["message_key"]["envelope"];
    let mut resent = legacy.clone();
    resent["message_id"] = json!("99999999-9999-4999-8999-999999999999");
    let (status, error) = call(&router, alice.request("POST", "/v1/messages", &resent.to_string())).await;
    assert_eq!((status, error), (StatusCode::BAD_REQUEST, json!({ "error": "envelope_v2_required" })));
    let mut unknown = vectors["envelope_v2"]["cases"][1]["envelope"].clone();
    unknown["version"] = json!("v3");
    let (status, error) = call(&router, alice.request("POST", "/v1/messages", &unknown.to_string())).await;
    assert_eq!((status, error), (StatusCode::BAD_REQUEST, json!({ "error": "envelope_v2_required" })));
    let saved = json!({ "version": null }).to_string();
    let (status, _) = call(&router, alice.request("POST", "/v1/saved-messages", &saved)).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);

    let v2 = &vectors["envelope_v2"]["cases"][0];
    send(&router, &alice, v2["envelope"].to_string()).await;
    let (status, history) = call(&router, bob.request("GET", "/v1/history/bob-phone", "")).await;
    assert_eq!(status, StatusCode::OK, "{history}");
    let messages = history["messages"].as_array().unwrap();
    let by_id = |id: &Value| messages.iter().find(|m| m["message_id"] == *id).unwrap().clone();
    let stored_v2 = by_id(&v2["envelope"]["message_id"]);
    assert_eq!(stored_v2["version"], "v2");
    assert_eq!(stored_v2["ciphertext"], v2["envelope"]["ciphertext"]);
    let stored_v1 = by_id(&legacy["message_id"]);
    assert!(stored_v1.get("version").is_none(), "{stored_v1}");
    assert_eq!(stored_v1["envelope_signature"], legacy["envelope_signature"]);

    let body = report_body(REPORT_B, &alice.account_id, json!([{
        "message_id": v2["envelope"]["message_id"], "message_key": v2["message_key"], "text": "claimed"
    }]));
    let (status, created) = call(&router, bob.request("POST", "/v1/reports", &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{created}");
    assert_eq!(created["messages"][0]["verified"], true);
    let report = &queue(&router, "").await["reports"][0];
    assert_eq!(report["messages"][0]["text"], "Envelope v2: the header is the AAD.");
    std::fs::remove_dir_all(dir).unwrap();
}

fn report_body(report_id: &str, reported: &str, messages: Value) -> Value {
    json!({ "report_id": report_id, "reported_account_id": reported, "reason": "spam",
            "comment": "keeps sending card numbers", "messages": messages })
}

const REPORT_A: &str = "aaaaaaaa-1111-4111-8111-111111111111";
const REPORT_B: &str = "bbbbbbbb-2222-4222-8222-222222222222";

async fn queue(router: &Router, query: &str) -> Value {
    let (status, body) = call(
        router,
        with_token("GET", &format!("/v1/server-admin/reports{query}"), SERVER_ADMIN_TOKEN, ""),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body
}

#[tokio::test]
async fn report_with_message_key_keeps_the_decrypted_text() {
    let (dir, router, _, alice, bob, vectors) = report_setup("report-key").await;
    let vector = &vectors["message_key"];
    let message_id = vector["envelope"]["message_id"].as_str().unwrap();
    let body = report_body(REPORT_A, &alice.account_id, json!([{
        "message_id": message_id, "message_key": vector["message_key"],
        "text": "what the reporter claims", "attachments": [{"kind": "file", "filename": "x.exe"}]
    }]));
    let (status, created) = call(&router, bob.request("POST", "/v1/reports", &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{created}");
    assert_eq!(created["report_id"], REPORT_A);
    assert_eq!(created["messages"], json!([{ "message_id": message_id, "verified": true }]));
    let listed = queue(&router, "").await;
    assert_eq!(listed["open_count"], 1);
    let report = &listed["reports"][0];
    assert_eq!(report["reason"], "spam");
    assert_eq!(report["comment"], "keeps sending card numbers");
    assert_eq!(report["status"], "open");
    assert_eq!(report["reporter"], json!({ "account_id": bob.account_id, "display_name": "Bob", "deleted": false }));
    assert_eq!(report["reported"], json!({ "account_id": alice.account_id, "display_name": "Alice",
        "kind": "person", "circle": "member", "deleted": false, "frozen": false }));
    assert_eq!(report["mini_app"], Value::Null);
    let message = &report["messages"][0];
    assert_eq!(message["verified"], true);
    assert_eq!(message["text"], vector["text"], "the decrypted text, not the reporter's");
    assert_eq!(message["attachments"], vector["attachments"]);
    assert_eq!(message["sent_at"], vector["envelope"]["sent_at"]);
    assert!(!report.to_string().contains("bm90IHJlYWxseSBhIGpwZWc"), "no attachment bytes");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn report_with_a_wrong_key_is_400() {
    let (dir, router, _, alice, bob, vectors) = report_setup("report-wrong-key").await;
    let vector = &vectors["message_key"];
    let message_id = vector["envelope"]["message_id"].as_str().unwrap();
    let mut key = crate::crypto::decode_b64(vector["message_key"].as_str().unwrap()).unwrap();
    key[0] ^= 1;
    for wrong in [json!(encode_b64(&key)), json!("too-short"), json!(encode_b64(&[0u8; 31]))] {
        let body = report_body(REPORT_A, &alice.account_id, json!([{ "message_id": message_id, "message_key": wrong }]));
        let (status, error) = call(&router, bob.request("POST", "/v1/reports", &body.to_string())).await;
        assert_eq!((status, error), (StatusCode::BAD_REQUEST, json!({ "error": "report_key_invalid" })));
    }
    assert_eq!(queue(&router, "?status=all").await["reports"], json!([]));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn report_message_must_be_from_reported_to_reporter() {
    let (dir, router, _, alice, bob, vectors) = report_setup("report-mismatch").await;
    let message_id = vectors["message_key"]["envelope"]["message_id"].as_str().unwrap();
    let key = vectors["message_key"]["message_key"].clone();
    let carol = HttpIdentity::new("carol-phone");
    register(&router, &carol).await;
    send(&router, &bob, bob.message(&alice.account_id, "bob-to-alice", None, None)).await;
    // Somebody else's message is answered like one the broker never had (S-44's sibling: no
    // oracle of which ids exist), kept unverified and its key not tried.
    let unverified = |id: &str| json!([{ "message_id": id, "verified": false }]);
    let reports = [
        // The message is from alice, not from carol.
        (&bob, "00000000-0000-4000-8000-00000000000a", &carol, message_id),
        // Bob's own message to alice is not addressed to bob.
        (&bob, "00000000-0000-4000-8000-00000000000b", &alice, "bob-to-alice"),
        // Carol cannot report the message alice sent bob, even with its key.
        (&carol, "00000000-0000-4000-8000-00000000000c", &alice, message_id),
        // And an id nobody ever sent.
        (&carol, "00000000-0000-4000-8000-00000000000d", &alice, "never-sent"),
    ];
    for (reporter, report_id, reported, id) in reports {
        let body = report_body(report_id, &reported.account_id, json!([{ "message_id": id, "message_key": key }]));
        let (status, created) = call(&router, reporter.request("POST", "/v1/reports", &body.to_string())).await;
        assert_eq!(status, StatusCode::OK, "{created}");
        assert_eq!(created["messages"], unverified(id), "{id}");
    }
    // The rest of the request is checked too.
    for (body, expected) in [
        (report_body("NOT-A-UUID", &alice.account_id, json!([])), StatusCode::BAD_REQUEST),
        (report_body(REPORT_A, &bob.account_id, json!([])), StatusCode::BAD_REQUEST),
        (report_body(REPORT_A, "nobody-at-all", json!([])), StatusCode::NOT_FOUND),
        (json!({ "report_id": REPORT_A, "reported_account_id": alice.account_id, "reason": "boring" }), StatusCode::BAD_REQUEST),
        (json!({ "report_id": REPORT_A, "reported_account_id": alice.account_id, "reason": "other",
                 "comment": "x".repeat(2001) }), StatusCode::BAD_REQUEST),
        (report_body(REPORT_A, &alice.account_id,
            json!((0..21).map(|n| json!({ "message_id": format!("gone-{n}") })).collect::<Vec<_>>())), StatusCode::BAD_REQUEST),
        (json!({ "report_id": REPORT_A, "reported_account_id": alice.account_id, "reason": "other",
                 "mini_app_instance_id": "not-an-instance" }), StatusCode::BAD_REQUEST),
    ] {
        let (status, error) = call(&router, bob.request("POST", "/v1/reports", &body.to_string())).await;
        assert_eq!(status, expected, "{body} {error}");
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn report_of_a_gone_message_is_unverified() {
    let (dir, router, _, alice, bob, vectors) = report_setup("report-gone").await;
    let message_id = vectors["message_key"]["envelope"]["message_id"].as_str().unwrap();
    let body = report_body(REPORT_A, &alice.account_id, json!([
        { "message_id": "long-gone", "message_key": encode_b64(&[1u8; 32]), "text": "it said something bad",
          "attachments": [{ "kind": "image", "filename": "a.jpg", "mime_type": "image/jpeg" }] },
        { "message_id": message_id, "text": "held, but sent without a key" },
    ]));
    let (status, created) = call(&router, bob.request("POST", "/v1/reports", &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{created}");
    assert_eq!(created["messages"], json!([
        { "message_id": "long-gone", "verified": false },
        { "message_id": message_id, "verified": false },
    ]));
    let messages = &queue(&router, "").await["reports"][0]["messages"];
    assert_eq!(messages[0], json!({ "message_id": "long-gone", "sent_at": null, "verified": false,
        "text": "it said something bad",
        "attachments": [{ "kind": "image", "filename": "a.jpg", "mime_type": "image/jpeg" }] }));
    assert_eq!(messages[1]["text"], "held, but sent without a key");
    assert_eq!(messages[1]["sent_at"], vectors["message_key"]["envelope"]["sent_at"]);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn report_id_is_idempotent() {
    let (dir, router, _, alice, bob, _) = report_setup("report-idempotent").await;
    let body = report_body(REPORT_A, &alice.account_id, json!([])).to_string();
    let (status, first) = call(&router, bob.request("POST", "/v1/reports", &body)).await;
    assert_eq!(status, StatusCode::OK, "{first}");
    let (status, again) = call(&router, bob.request("POST", "/v1/reports", &body)).await;
    assert_eq!((status, again), (StatusCode::OK, first));
    let changed = json!({ "report_id": REPORT_A, "reported_account_id": alice.account_id, "reason": "abuse" }).to_string();
    let (status, _) = call(&router, bob.request("POST", "/v1/reports", &changed)).await;
    assert_eq!(status, StatusCode::CONFLICT);
    // Another reporter cannot take the id either.
    let (status, _) = call(&router, alice.request("POST", "/v1/reports",
        &report_body(REPORT_A, &bob.account_id, json!([])).to_string())).await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert_eq!(queue(&router, "").await["open_count"], 1);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn reports_are_rate_limited() {
    let (dir, router, _, alice, bob, _) = report_setup("report-limit").await;
    let id = |n: u32| format!("cccccccc-0000-4000-8000-{n:012}");
    for n in 0..20 {
        let body = report_body(&id(n), &alice.account_id, json!([])).to_string();
        let (status, created) = call(&router, bob.request("POST", "/v1/reports", &body)).await;
        assert_eq!(status, StatusCode::OK, "{created}");
    }
    let body = report_body(&id(20), &alice.account_id, json!([])).to_string();
    let (status, error) = call(&router, bob.request("POST", "/v1/reports", &body)).await;
    assert_eq!((status, error), (StatusCode::TOO_MANY_REQUESTS, json!({ "error": "too many reports" })));
    // A retry of one already made is still answered.
    let body = report_body(&id(3), &alice.account_id, json!([])).to_string();
    assert_eq!(call(&router, bob.request("POST", "/v1/reports", &body)).await.0, StatusCode::OK);
    // Another reporter is not held back.
    let body = report_body(&id(21), &bob.account_id, json!([])).to_string();
    assert_eq!(call(&router, alice.request("POST", "/v1/reports", &body)).await.0, StatusCode::OK);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn report_queue_reads_with_token_and_admin_signature() {
    let (dir, router, admin, alice, bob, _) = report_setup("report-queue").await;
    for (id, reporter, reported) in [(REPORT_A, &bob, &alice), (REPORT_B, &alice, &bob)] {
        let body = report_body(id, &reported.account_id, json!([])).to_string();
        assert_eq!(call(&router, reporter.request("POST", "/v1/reports", &body)).await.0, StatusCode::OK);
    }
    // The admin's signature reads it, newest first; anyone else is refused.
    let (status, signed) = call(&router, admin.request("GET", "/v1/server-admin/reports", "")).await;
    assert_eq!(status, StatusCode::OK, "{signed}");
    assert_eq!(signed["open_count"], 2);
    let ids: Vec<&str> = signed["reports"].as_array().unwrap().iter().map(|r| r["report_id"].as_str().unwrap()).collect();
    assert_eq!(ids, [REPORT_B, REPORT_A]);
    assert_eq!(call(&router, bob.request("GET", "/v1/server-admin/reports", "")).await.0, StatusCode::FORBIDDEN);
    assert_eq!(call(&router, with_token("GET", "/v1/server-admin/reports", "wrong", "")).await.0, StatusCode::UNAUTHORIZED);

    // Resolving by the route, with a note; again changes nothing; an unknown id is 404.
    let resolve = format!("/v1/server-admin/reports/{REPORT_A}/resolve");
    let (status, resolved) = call(&router, with_token("POST", &resolve, SERVER_ADMIN_TOKEN, r#"{"note":"talked to Alice"}"#)).await;
    assert_eq!(status, StatusCode::OK, "{resolved}");
    assert_eq!(resolved["status"], "resolved");
    assert_eq!(resolved["resolution_note"], "talked to Alice");
    let (_, again) = call(&router, with_token("POST", &resolve, SERVER_ADMIN_TOKEN, r#"{"note":"other"}"#)).await;
    assert_eq!(again, resolved);
    let missing = "/v1/server-admin/reports/dddddddd-0000-4000-8000-000000000000/resolve";
    assert_eq!(call(&router, with_token("POST", missing, SERVER_ADMIN_TOKEN, "{}")).await.0, StatusCode::NOT_FOUND);

    // The filters and the page.
    assert_eq!(queue(&router, "").await["reports"].as_array().unwrap().len(), 1);
    assert_eq!(queue(&router, "?status=resolved").await["reports"][0]["report_id"], REPORT_A);
    assert_eq!(queue(&router, "?status=all&limit=1").await["reports"].as_array().unwrap().len(), 1);
    let newest = queue(&router, "?status=all").await["reports"][0]["created_at"].as_i64().unwrap();
    let older = queue(&router, &format!("?status=all&before={newest}")).await;
    assert!(older["reports"].as_array().unwrap().iter().all(|r| r["created_at"].as_i64().unwrap() < newest));
    for bad in ["?status=closed", "?limit=0", "?limit=501", "?before=yesterday"] {
        let (status, _) = call(&router, with_token("GET", &format!("/v1/server-admin/reports{bad}"), SERVER_ADMIN_TOKEN, "")).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{bad}");
    }

    // The snapshot counts the open ones; the app's command resolves too.
    let instance = server_admin_app(&router, &admin).await["instance_id"].as_str().unwrap().to_string();
    let state = admin_state(&router, &admin, &instance).await;
    assert_eq!(state["reports_open"], 1);
    assert_eq!(state["reports"][0]["report_id"], REPORT_B);
    let (status, body) = admin_event(&router, &admin, &instance, "resolve-b",
        json!({ "type": "report.resolve", "report_id": REPORT_B })).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let state = admin_state(&router, &admin, &instance).await;
    assert_eq!(state["reports_open"], 0);
    assert_eq!(state["reports"], json!([]));
    let (status, _) = admin_event(&router, &admin, &instance, "resolve-x",
        json!({ "type": "report.resolve", "report_id": "dddddddd-0000-4000-8000-000000000000" })).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    assert!(server_info_capabilities(&router).await.contains(&json!("reports")));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn reports_outlive_account_deletion() {
    let (dir, router, _, alice, bob, _) = report_setup("report-deleted").await;
    let body = report_body(REPORT_A, &alice.account_id, json!([{ "message_id": "gone", "text": "x" }])).to_string();
    assert_eq!(call(&router, bob.request("POST", "/v1/reports", &body)).await.0, StatusCode::OK);
    for account in [&alice, &bob] {
        let path = format!("/v1/server-admin/accounts/{}", account.account_id);
        let (status, body) = call(&router, with_token("DELETE", &path, SERVER_ADMIN_TOKEN, "")).await;
        assert_eq!(status, StatusCode::OK, "{body}");
    }
    let report = &queue(&router, "").await["reports"][0];
    assert_eq!(report["report_id"], REPORT_A);
    assert_eq!(report["reporter"], json!({ "account_id": bob.account_id, "display_name": null, "deleted": true }));
    assert_eq!(report["reported"], json!({ "account_id": alice.account_id, "display_name": null,
        "kind": null, "circle": null, "deleted": true, "frozen": false }));
    assert_eq!(report["messages"][0]["text"], "x");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_mini_app_report_names_the_app() {
    unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
    let broker = std::sync::Arc::new(Broker::new());
    let bot = broker.create_bot(Some("Tasks Bot".to_string())).unwrap();
    let router = super::router_with_broker(broker);
    let alice = HttpIdentity::new("alice-phone");
    register(&router, &alice).await;
    let subscribe = json!({ "target_account_id": bot.account_id }).to_string();
    call(&router, alice.request("POST", "/v1/subscriptions/request", &subscribe)).await;
    let (_, app) = call(&router, bot_request(&bot.token, "POST", "/v1/bot-api/mini-apps", json!({
        "recipient_account_id": alice.account_id, "title": "Tasks",
        "html": "<!doctype html><html><body>Tasks</body></html>" }))).await;
    let instance = app["instance_id"].as_str().unwrap();
    let body = json!({ "report_id": REPORT_A, "reported_account_id": bot.account_id, "reason": "abuse",
                       "mini_app_instance_id": instance });
    let (status, created) = call(&router, alice.request("POST", "/v1/reports", &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{created}");
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let report = &queue(&router, "").await["reports"][0];
    assert_eq!(report["mini_app"]["instance_id"], instance);
    assert_eq!(report["mini_app"]["title"], "Tasks");
    assert!(report["mini_app"]["app_id"].is_string());
    assert_eq!(report["reported"]["kind"], "bot");
}

// ---- Remote wipe (docs/protocol.md "Remote wipe") ----

/// Alice with a phone and a Mac, Bob a contact; the admin (with a device of its own) runs the server.
async fn wipe_setup(
    name: &str,
    fcm: Option<std::sync::Arc<crate::fcm::FcmClient>>,
) -> (std::path::PathBuf, std::sync::Arc<Broker>, Router, HttpIdentity, HttpIdentity, HttpIdentity, HttpIdentity) {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let dir = security_dir(name);
    let admin = HttpIdentity::new("admin-mac");
    let broker = std::sync::Arc::new(
        Broker::new_persistent(dir.join("broker.sqlite3"))
            .unwrap()
            .with_admin_account_id(Some(&admin.account_id)),
    );
    let router = super::router_with_services(broker.clone(), None, fcm, None, None, None);
    register_named(&router, &admin, "Admin").await;
    let phone = HttpIdentity::new("alice-phone");
    register_named(&router, &phone, "Alice").await;
    let mac = add_named_device(&router, &phone, "alice-mac", "Alice's Mac").await;
    let bob = HttpIdentity::new("bob-phone");
    register_named(&router, &bob, "Bob").await;
    accept_each_other(&router, &phone, &bob).await;
    (dir, broker, router, admin, phone, mac, bob)
}

fn wiped_error(by: &str) -> Value {
    json!({ "error": "device_wiped", "by": by })
}

#[tokio::test]
async fn device_wipe_by_sibling_and_by_admin() {
    let (dir, _, router, admin, phone, mac, bob) = wipe_setup("wipe-orders", None).await;
    // The account, from its other device.
    let (status, order) = call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    assert_eq!(status, StatusCode::OK, "{order}");
    assert_eq!(order["account_id"], phone.account_id);
    assert_eq!(order["device_id"], "alice-phone");
    assert_eq!(order["wipe"]["state"], "ordered");
    assert_eq!(order["wipe"]["by"], "account");
    // Ordering again answers the first order. Until the account reissues its keys (docs/protocol.md
    // "Key rotation") no device joins it.
    let (status, again) = call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    assert_eq!((status, again), (StatusCode::OK, order.clone()));
    let ipad = json!({ "device_id": "alice-ipad", "label": "iPad" }).to_string();
    let (status, refused) = call(&router, phone.on_device("alice-ipad").request("POST", "/v1/devices", &ipad)).await;
    assert_eq!((status, refused), (StatusCode::CONFLICT, json!({ "error": "key_rotation_due" })));

    // The admin, by the operator's token: one device of Bob's.
    let bob_mac = add_named_device(&router, &bob, "bob-mac", "Bob's Mac").await;
    let route = format!("/v1/server-admin/accounts/{}/devices/bob-mac/wipe", bob.account_id);
    let (status, order) = call(&router, with_token("POST", &route, SERVER_ADMIN_TOKEN, "{}")).await;
    assert_eq!(status, StatusCode::OK, "{order}");
    assert_eq!(order["wipe"]["by"], "admin");
    assert_eq!(call(&router, bob_mac.request("GET", "/v1/inbox/bob-mac", "")).await.1, wiped_error("admin"));
    // ... and every device of an account, by the app's command, skipping the admin's own.
    let admin_phone = add_named_device(&router, &admin, "admin-phone", "Phone").await;
    let instance = server_admin_app(&router, &admin).await["instance_id"].as_str().unwrap().to_string();
    let (status, body) = admin_event(&router, &admin, &instance, "wipe-all-own",
        json!({ "type": "device.wipe", "account_id": admin.account_id, "all_devices": true })).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(call(&router, admin_phone.request("GET", "/v1/inbox/admin-phone", "")).await.0, StatusCode::FORBIDDEN);
    assert_eq!(call(&router, admin.request("GET", "/v1/server-admin", "")).await.0, StatusCode::OK);
    let carol = HttpIdentity::new("carol-phone");
    register_named(&router, &carol, "Carol").await;
    let carol_mac = add_named_device(&router, &carol, "carol-mac", "Mac").await;
    let route = format!("/v1/server-admin/accounts/{}/wipe", carol.account_id);
    let (status, orders) = call(&router, admin.request("POST", &route, "{}")).await;
    assert_eq!(status, StatusCode::OK, "{orders}");
    let wiped: Vec<&str> = orders["devices"].as_array().unwrap().iter().map(|o| o["device_id"].as_str().unwrap()).collect();
    assert_eq!(wiped, ["carol-mac", "carol-phone"]);
    for device in [&carol, &carol_mac] {
        let path = format!("/v1/inbox/{}", device.device_id);
        assert_eq!(call(&router, device.request("GET", &path, "")).await.1, wiped_error("admin"));
    }
    // A command for one device; unknown accounts and devices; a server-trusted bot.
    let (status, _) = admin_event(&router, &admin, &instance, "wipe-unknown",
        json!({ "type": "device.wipe", "account_id": bob.account_id, "device_id": "no-such-device" })).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    let route = format!("/v1/server-admin/accounts/{}/devices/nothing/wipe", bob.account_id);
    assert_eq!(call(&router, with_token("POST", &route, SERVER_ADMIN_TOKEN, "{}")).await.0, StatusCode::NOT_FOUND);
    assert_eq!(call(&router, with_token("POST", "/v1/server-admin/accounts/nobody/wipe", SERVER_ADMIN_TOKEN, "{}")).await.0, StatusCode::NOT_FOUND);
    // Someone else's device is not the account's to wipe, and only the admin uses the admin's routes.
    assert_eq!(call(&router, bob.request("POST", "/v1/devices/alice-mac/wipe", "{}")).await.0, StatusCode::NOT_FOUND);
    let route = format!("/v1/server-admin/accounts/{}/devices/alice-mac/wipe", phone.account_id);
    assert_eq!(call(&router, bob.request("POST", &route, "{}")).await.0, StatusCode::FORBIDDEN);
    assert!(server_info_capabilities(&router).await.contains(&json!("device-wipe")));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_server_trusted_bots_device_is_not_wiped() {
    unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
    let (dir, broker, router, _, _, _, _) = wipe_setup("wipe-bot", None).await;
    let bot = broker.create_bot(Some("Echo".to_string())).unwrap();
    let route = format!("/v1/server-admin/accounts/{}/devices/{}/wipe", bot.account_id, bot.device_id);
    let (status, body) = call(&router, with_token("POST", &route, SERVER_ADMIN_TOKEN, "{}")).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
    let route = format!("/v1/server-admin/accounts/{}/wipe", bot.account_id);
    assert_eq!(call(&router, with_token("POST", &route, SERVER_ADMIN_TOKEN, "{}")).await.0, StatusCode::BAD_REQUEST);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn device_cannot_wipe_itself() {
    let (dir, _, router, admin, phone, _, _) = wipe_setup("wipe-itself", None).await;
    let (status, body) = call(&router, phone.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    assert_eq!((status, body), (StatusCode::BAD_REQUEST, json!({ "error": "a device cannot wipe itself" })));
    let route = format!("/v1/server-admin/accounts/{}/devices/admin-mac/wipe", admin.account_id);
    let (status, body) = call(&router, admin.request("POST", &route, "{}")).await;
    assert_eq!((status, body), (StatusCode::BAD_REQUEST, json!({ "error": "a device cannot wipe itself" })));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn wiped_device_gets_403_except_the_ack() {
    let (dir, _, router, _, phone, mac, _) = wipe_setup("wipe-403", None).await;
    call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    let refused = wiped_error("account");
    for (method, path, body) in [
        ("GET", "/v1/inbox/alice-phone", ""),
        ("GET", "/v1/roster", ""),
        ("GET", "/v1/devices", ""),
        ("POST", "/v1/live-tickets", ""),
        ("POST", "/v1/devices", r#"{"device_id":"alice-phone","label":"again"}"#),
        ("DELETE", "/v1/accounts/me", ""),
        ("POST", "/v1/devices/alice-mac/wiped", "{}"),
    ] {
        let (status, error) = call(&router, phone.request(method, path, body)).await;
        assert_eq!((status, error), (StatusCode::FORBIDDEN, refused.clone()), "{method} {path}");
    }
    // A bad signature is still a bad signature.
    let mut forged = phone.request("GET", "/v1/roster", "");
    forged.headers_mut().insert("x-tao-signature", "AAAA".parse().unwrap());
    assert_eq!(call(&router, forged).await.0, StatusCode::UNAUTHORIZED);
    // The acknowledgement, twice.
    for _ in 0..2 {
        let (status, body) = call(&router, phone.request("POST", "/v1/devices/alice-phone/wiped", "{}")).await;
        assert_eq!((status, body), (StatusCode::OK, json!({ "device_id": "alice-phone", "wiped": true })));
    }
    assert_eq!(call(&router, phone.request("GET", "/v1/roster", "")).await.1, refused);
    // A device that was never wiped has nothing to acknowledge.
    let (status, _) = call(&router, mac.request("POST", "/v1/devices/alice-mac/wiped", "{}")).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn wiped_device_id_cannot_register_again() {
    let (dir, _, router, _, phone, mac, _) = wipe_setup("wipe-register", None).await;
    call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    call(&router, phone.request("POST", "/v1/devices/alice-phone/wiped", "{}")).await;
    let body = json!({ "device_id": "alice-phone", "label": "Phone" }).to_string();
    let (status, error) = call(&router, phone.request("POST", "/v1/devices", &body)).await;
    assert_eq!((status, error), (StatusCode::FORBIDDEN, wiped_error("account")));
    // A new install is a new device id — once the account reissued its keys (docs/protocol.md "Key
    // rotation"), and with the new ones: the old keys stay refused.
    let new_install = json!({ "device_id": "alice-phone-2", "label": "Phone" }).to_string();
    let (status, _) = call(&router, phone.on_device("alice-phone-2").request("POST", "/v1/devices", &new_install)).await;
    assert_eq!(status, StatusCode::CONFLICT);
    let next = rekeyed(&mac.account_id, "alice-mac");
    let now = crate::clock::unix_millis();
    let (status, body) = call(&router, mac.request("POST", "/v1/accounts/me/keys/rotate", &rotation_body(&mac.account_id, 1, &mac, &next, now, json!([])))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, _) = call(&router, phone.on_device("alice-phone-2").request("POST", "/v1/devices", &new_install)).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    add_named_device(&router, &next, "alice-phone-2", "Phone").await;
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn wipe_takes_the_device_out_of_fanout_and_calls() {
    let (dir, broker, router, _, phone, mac, bob) = wipe_setup("wipe-fanout", None).await;
    let db = dir.join("broker.sqlite3");
    for device in [&phone, &mac] {
        let path = format!("/v1/devices/{}/push-token", device.device_id);
        let token = json!({ "platform": "apns", "token": crate::crypto::sha256_hex(format!("token-{}", device.device_id).as_bytes()),
                            "environment": "development", "bundle_id": "org.example.TaoS.iOS" });
        assert_eq!(call(&router, device.request("POST", &path, &token.to_string())).await.0, StatusCode::OK);
        let voip = format!("/v1/devices/{}/voip-token", device.device_id);
        let token = json!({ "token": crate::crypto::sha256_hex(format!("voip-{}", device.device_id).as_bytes()), "environment": "development",
                            "bundle_id": "org.example.TaoS.iOS" });
        let (status, body) = call(&router, device.request("POST", &voip, &token.to_string())).await;
        assert_eq!(status, StatusCode::OK, "{body}");
    }
    send(&router, &bob, bob.message(&phone.account_id, "before", None, None)).await;
    let pending = "SELECT COUNT(*) FROM device_deliveries WHERE device_id = ?1 AND state = 'pending'";
    assert_eq!(count(&db, pending, &["alice-phone"]), 1);
    call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    // Its pending deliveries went, and it gets no new ones.
    assert_eq!(count(&db, pending, &["alice-phone"]), 0);
    let sent = send(&router, &bob, bob.message(&phone.account_id, "after", None, None)).await;
    assert_eq!(sent["delivered_device_ids"], json!(["alice-mac"]));
    // No message push, no VoIP, no call alert: its tokens are out of every list but the signal's.
    let devices = |tokens: Vec<String>| tokens;
    assert_eq!(
        devices(broker.push_tokens(&phone.account_id).unwrap().into_iter().map(|t| t.device_id).collect()),
        ["alice-mac"]
    );
    assert_eq!(
        devices(broker.voip_tokens(&phone.account_id).unwrap().into_iter().map(|t| t.device_id).collect()),
        ["alice-mac"]
    );
    assert!(broker.push_token_for_device(&phone.account_id, "alice-phone").is_some());
    assert_eq!(count(&db, "SELECT COUNT(*) FROM device_voip_tokens WHERE device_id = 'alice-phone'", &[]), 0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn wipe_signals_push_and_live_frame_and_resends_daily() {
    let (google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let (dir, broker, router, _, phone, mac, _) =
        wipe_setup("wipe-signal", Some(std::sync::Arc::new(fcm))).await;
    let token = json!({ "platform": "fcm", "token": "fcm-alice-phone" }).to_string();
    assert_eq!(call(&router, phone.request("POST", "/v1/devices/alice-phone/push-token", &token)).await.0, StatusCode::OK);
    let address = serve(&router).await;
    let socket = open_live_socket(&router, address, &phone).await;
    let (status, _) = call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    assert_eq!(status, StatusCode::OK);
    // The frame, then the socket closes.
    let frame = next_json_frame(socket.try_clone().unwrap()).await;
    assert_eq!(frame, json!({ "type": "wipe", "by": "account" }));
    assert_eq!(next_frame_header(socket).await[0], 0x88, "a close frame");
    // The push: a high-priority FCM data message kept as long as FCM keeps anything. (The phone
    // may first hear the system message of the Mac joining: docs/protocol.md "System messages".)
    let mut push = tokio::time::timeout(Duration::from_secs(5), sent.recv()).await.unwrap().unwrap();
    while push["message"]["data"]["kind"] == "system" {
        push = tokio::time::timeout(Duration::from_secs(5), sent.recv()).await.unwrap().unwrap();
    }
    assert_eq!(push["message"]["token"], "fcm-alice-phone");
    assert_eq!(push["message"]["data"], json!({ "kind": "wipe", "device_id": "alice-phone", "by": "account" }));
    assert_eq!(push["message"]["android"], json!({ "priority": "HIGH", "ttl": "2419200s", "collapse_key": "taos-wipe" }));
    assert!(push["message"].get("notification").is_none());
    let wipe_sends = |sends: &[(String, Value)]| sends.iter().filter(|(_, send)| send["message"]["data"]["kind"] == "wipe").count();
    assert_eq!(wipe_sends(&google.sends.lock().unwrap()), 1);
    // Ordering again sends nothing new.
    call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    assert!(tokio::time::timeout(Duration::from_millis(300), sent.recv()).await.is_err());

    // Daily, for 30 days; then the push token goes.
    let ordered_at = count(&dir.join("broker.sqlite3"), "SELECT ordered_at FROM device_wipes", &[]);
    let hour = 3_600_000;
    let (due, dropped) = broker.due_wipe_signals(ordered_at + 23 * hour).unwrap();
    assert!(due.is_empty() && dropped == 0);
    let (due, _) = broker.due_wipe_signals(ordered_at + 24 * hour).unwrap();
    assert_eq!(due, [crate::store::WipeSignal {
        account_id: phone.account_id.clone(), device_id: "alice-phone".to_string(), by: "account".to_string(), signed: None }]);
    let (due, _) = broker.due_wipe_signals(ordered_at + 30 * hour).unwrap();
    assert!(due.is_empty(), "once a day");
    let (due, _) = broker.due_wipe_signals(ordered_at + 48 * hour).unwrap();
    assert_eq!(due.len(), 1);
    let (due, dropped) = broker.due_wipe_signals(ordered_at + 30 * 24 * hour + hour).unwrap();
    assert!(due.is_empty());
    assert_eq!(dropped, 1);
    assert!(broker.push_token_for_device(&phone.account_id, "alice-phone").is_none());
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn wipe_ack_removes_the_device_and_keeps_the_row() {
    let (dir, _, router, admin, phone, mac, _) = wipe_setup("wipe-ack", None).await;
    let db = dir.join("broker.sqlite3");
    let token = json!({ "platform": "fcm", "token": "fcm-alice-phone" }).to_string();
    call(&router, phone.request("POST", "/v1/devices/alice-phone/push-token", &token)).await;
    call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    call(&router, phone.request("POST", "/v1/devices/alice-phone/wiped", "{}")).await;
    assert_eq!(count(&db, "SELECT COUNT(*) FROM devices WHERE device_id = 'alice-phone'", &[]), 0);
    assert_eq!(count(&db, "SELECT COUNT(*) FROM device_push_tokens WHERE device_id = 'alice-phone'", &[]), 0);
    assert_eq!(count(&db, "SELECT COUNT(*) FROM request_nonces WHERE device_id = 'alice-phone'", &[]), 0);
    assert_eq!(count(&db, "SELECT COUNT(*) FROM device_wipes WHERE acknowledged_at IS NOT NULL", &[]), 1);
    // The account lives on, and lists the wipe.
    let (_, devices) = call(&router, mac.request("GET", "/v1/devices", "")).await;
    let ids: Vec<&str> = devices["devices"].as_array().unwrap().iter().map(|d| d["device_id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["alice-mac"]);
    assert_eq!(devices["wiped"][0]["device_id"], "alice-phone");
    assert_eq!(devices["wiped"][0]["label"], "device");
    assert_eq!(devices["wiped"][0]["by"], "account");
    assert!(devices["wiped"][0]["acknowledged_at"].as_i64().unwrap() >= devices["wiped"][0]["ordered_at"].as_i64().unwrap());
    let instance = server_admin_app(&router, &admin).await["instance_id"].as_str().unwrap().to_string();
    let state = admin_state(&router, &admin, &instance).await;
    let alice = listed(&state, &phone.account_id).unwrap();
    assert_eq!(device_ids(&alice), ["alice-mac"]);
    assert_eq!(alice["wiped_devices"][0]["device_id"], "alice-phone");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn get_devices_lists_wipe_state() {
    let (dir, _, router, admin, phone, mac, _) = wipe_setup("wipe-list", None).await;
    let (status, devices) = call(&router, mac.request("GET", "/v1/devices", "")).await;
    assert_eq!(status, StatusCode::OK, "{devices}");
    assert_eq!(devices["wiped"], json!([]));
    let mine: Vec<(&str, bool)> = devices["devices"].as_array().unwrap().iter()
        .map(|d| (d["device_id"].as_str().unwrap(), d["this_device"].as_bool().unwrap())).collect();
    assert!(mine.contains(&("alice-mac", true)) && mine.contains(&("alice-phone", false)));
    call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    let (_, devices) = call(&router, mac.request("GET", "/v1/devices", "")).await;
    let phone_row = devices["devices"].as_array().unwrap().iter().find(|d| d["device_id"] == "alice-phone").unwrap().clone();
    assert_eq!(phone_row["wipe"]["state"], "ordered");
    assert_eq!(phone_row["wipe"]["by"], "account");
    assert_eq!(phone_row["label"], "device");
    for key in ["created_at", "last_seen_at", "dormant", "online", "push", "this_device"] {
        assert!(phone_row.get(key).is_some(), "{key}");
    }
    let mac_row = devices["devices"].as_array().unwrap().iter().find(|d| d["device_id"] == "alice-mac").unwrap().clone();
    assert_eq!(mac_row["wipe"], Value::Null);
    // The admin's snapshot shows the same order on the device it still lists.
    let instance = server_admin_app(&router, &admin).await["instance_id"].as_str().unwrap().to_string();
    let state = admin_state(&router, &admin, &instance).await;
    let alice = listed(&state, &phone.account_id).unwrap();
    let listed_phone = alice["devices"].as_array().unwrap().iter().find(|d| d["device_id"] == "alice-phone").unwrap().clone();
    assert_eq!(listed_phone["wipe"], phone_row["wipe"]);
    assert_eq!(alice["wiped_devices"], json!([]));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn the_wipe_push_is_localized_and_names_its_device() {
    assert_eq!(
        crate::apns::wipe_payload("old-pixel", "admin", None),
        json!({
            "aps": { "alert": { "title-loc-key": "push.title", "loc-key": "push.wipe" }, "mutable-content": 1 },
            "kind": "wipe", "device_id": "old-pixel", "by": "admin"
        })
    );
}

// ---- P4.1: no text in pushes (docs/protocol.md "Messages", "What a push carries") ----

#[tokio::test]
async fn push_preview_is_neither_stored_nor_pushed_nor_shown() {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let (google, fcm, mut pushed) = crate::fcm::fake::start(3599).await;
    let dir = security_dir("preview");
    let broker = std::sync::Arc::new(Broker::new_persistent(dir.join("broker.sqlite3")).unwrap());
    let router = super::router_with_services(broker, None, Some(std::sync::Arc::new(fcm)), None, None, None);
    let alice = HttpIdentity::new("alice-phone");
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &alice).await;
    register(&router, &bob).await;
    accept_each_other(&router, &alice, &bob).await;
    let token = json!({ "platform": "fcm", "token": "fcm-bob" }).to_string();
    call(&router, bob.request("POST", "/v1/devices/bob-phone/push-token", &token)).await;
    let address = serve(&router).await;
    let socket = open_live_socket(&router, address, &bob).await;

    const SECRET: &str = "the card is 4111 1111 1111 1111";
    send(&router, &alice, alice.message(&bob.account_id, "m1", None, Some(SECRET))).await;
    // The retry of an older sender with another preview is the same message.
    send(&router, &alice, alice.message(&bob.account_id, "m1", None, Some("something else"))).await;
    // A long one is not refused either: it is dropped.
    send(&router, &alice, alice.message(&bob.account_id, "m2", None, Some(&"x".repeat(5000)))).await;

    let db = dir.join("broker.sqlite3");
    assert_eq!(count(&db, "SELECT COUNT(*) FROM encrypted_messages WHERE push_preview IS NOT NULL", &[]), 0);
    let frame = next_json_frame(socket.try_clone().unwrap()).await;
    assert_eq!(frame["message_id"], "m1");
    assert!(frame.get("push_preview").is_none(), "{frame}");
    let push = tokio::time::timeout(Duration::from_secs(5), pushed.recv()).await.unwrap().unwrap();
    assert!(!push.to_string().contains("4111"), "{push}");
    assert!(push["message"]["data"].get("preview").is_none());
    let (_, inbox) = call(&router, bob.request("GET", "/v1/inbox/bob-phone", "")).await;
    let (_, history) = call(&router, bob.request("GET", "/v1/history/bob-phone", "")).await;
    let (_, admin) = call(&router, with_token("GET", "/v1/admin/messages", SERVER_ADMIN_TOKEN, "")).await;
    for (name, body) in [("inbox", inbox), ("history", history), ("admin", admin)] {
        assert!(!body.to_string().contains("push_preview"), "{name}: {body}");
        assert!(!body.to_string().contains("4111"), "{name}");
        assert!(body.to_string().contains("m1"), "{name}");
    }
    assert!(google.sends.lock().unwrap().iter().all(|(_, body)| !body.to_string().contains("4111")));
    std::fs::remove_dir_all(dir).unwrap();
}

// ---- Any domain (docs/protocol.md "The broker's public address") ----

#[test]
fn public_base_url_must_be_an_https_origin() {
    use crate::store::normalize_public_url as normalize;
    for (value, expected) in [
        ("https://chat.example.org", Some("https://chat.example.org")),
        ("  https://chat.example.org/  ", Some("https://chat.example.org")),
        ("HTTPS://Chat.Example.ORG:443", Some("https://chat.example.org")),
        ("https://chat.example.org:8443/", Some("https://chat.example.org:8443")),
        ("https://[2001:DB8::1]", Some("https://[2001:db8::1]")),
        ("http://localhost:1033", Some("http://localhost:1033")),
        ("http://127.0.0.1:80", Some("http://127.0.0.1")),
        ("http://[::1]:1033", Some("http://[::1]:1033")),
        ("http://chat.example.org", None),
        ("https://chat.example.org/taos", None),
        ("https://chat.example.org?x=1", None),
        ("https://chat.example.org#top", None),
        ("https://user@chat.example.org", None),
        ("https://chat.example.org:0", None),
        ("https://chat.example.org:99999", None),
        ("https://chat.example.org:", None),
        ("https://", None),
        ("ftp://chat.example.org", None),
        ("chat.example.org", None),
        ("https://chat example.org", None),
        ("https://-chat.example.org", None),
    ] {
        assert_eq!(normalize(value).as_deref(), expected, "{value}");
    }
}

#[tokio::test]
async fn public_url_is_in_server_info_only_when_set() {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let without = super::router_with_broker(std::sync::Arc::new(Broker::new()));
    let (_, info) = call(&without, Request::get("/v1/server-info").body(Body::empty()).unwrap()).await;
    assert!(info.get("public_url").is_none(), "{info}");
    let (_, snapshot) = call(&without, with_token("GET", "/v1/server-admin", SERVER_ADMIN_TOKEN, "")).await;
    assert_eq!(snapshot["server"]["public_url"], Value::Null);
    let row = snapshot["config"].as_array().unwrap().iter()
        .find(|row| row["name"] == "TAO_PUBLIC_BASE_URL").unwrap().clone();
    assert_eq!(row["value"], Value::Null);
    assert!(!snapshot.to_string().contains("APNS_PUBLIC_BASE_URL"));

    let with = super::router_with_broker(std::sync::Arc::new(
        Broker::new().with_public_base_url("HTTPS://Chat.Example.org/"),
    ));
    let (_, info) = call(&with, Request::get("/v1/server-info").body(Body::empty()).unwrap()).await;
    assert_eq!(info["public_url"], "https://chat.example.org");
    let (_, snapshot) = call(&with, with_token("GET", "/v1/server-admin", SERVER_ADMIN_TOKEN, "")).await;
    assert_eq!(snapshot["server"]["public_url"], "https://chat.example.org");
    // A value that is not an https origin counts as none.
    let invalid = super::router_with_broker(std::sync::Arc::new(
        Broker::new().with_public_base_url("https://chat.example.org/taos"),
    ));
    let (_, info) = call(&invalid, Request::get("/v1/server-info").body(Body::empty()).unwrap()).await;
    assert!(info.get("public_url").is_none());
}

#[tokio::test]
async fn invite_links_are_null_without_public_url() {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let router = super::router_with_broker(std::sync::Arc::new(Broker::new()));
    let body = json!({ "circle": "member" }).to_string();
    let (status, invite) = call(&router, with_token("POST", "/v1/server-admin/invites", SERVER_ADMIN_TOKEN, &body)).await;
    assert_eq!(status, StatusCode::OK, "{invite}");
    assert_eq!(invite["link"], Value::Null);
    assert_eq!(invite["https_link"], Value::Null);
    let code = invite["code"].as_str().unwrap();
    let (_, lookup) = call(&router, Request::get(format!("/v1/invites/{code}")).body(Body::empty()).unwrap()).await;
    assert_eq!(lookup["valid"], true);
    assert!(lookup.get("server").is_none() && lookup.get("server_name").is_none(), "{lookup}");

    let router = super::router_with_broker(std::sync::Arc::new(
        Broker::new().with_public_base_url("https://chat.example.org:8443"),
    ));
    let (_, invite) = call(&router, with_token("POST", "/v1/server-admin/invites", SERVER_ADMIN_TOKEN, &body)).await;
    let code = invite["code"].as_str().unwrap();
    assert_eq!(invite["https_link"], format!("https://chat.example.org:8443/invite/{code}"));
    assert_eq!(invite["link"], format!("taos://invite?server=https%3A%2F%2Fchat.example.org%3A8443&code={code}"));
    let (_, lookup) = call(&router, Request::get(format!("/v1/invites/{code}")).body(Body::empty()).unwrap()).await;
    assert_eq!(lookup["server"], "https://chat.example.org:8443");
    assert_eq!(lookup["server_name"], "chat.example.org:8443");
}

#[test]
fn push_avatar_url_needs_public_url() {
    assert_eq!(
        super::push_avatar_url(Some("https://chat.example.org"), true, "alice").as_deref(),
        Some("https://chat.example.org/v1/accounts/alice/avatar")
    );
    assert_eq!(super::push_avatar_url(None, true, "alice"), None);
    assert_eq!(super::push_avatar_url(Some("https://chat.example.org"), false, "alice"), None);
}

#[test]
fn no_default_address_anywhere_in_the_broker() {
    for (name, text) in [
        ("http.rs", include_str!("http.rs")),
        ("apns.rs", include_str!("apns.rs")),
        ("invites.rs", include_str!("store/sqlite/invites.rs")),
        ("invite.html", include_str!("../web/invite.html")),
        ("server-admin.html", include_str!("../web/server-admin.html")),
        ("app.html", include_str!("../web/app.html")),
    ] {
        // Addresses in examples and tests are of the reserved names (chat.example.org, taos.example).
        let ours = text.split(concat!("https://", "taos.")).skip(1).find(|rest| !rest.starts_with("example"));
        assert!(ours.is_none(), "{name}: https://taos.{}", &ours.unwrap_or_default()[..12]);
        assert!(!text.contains(concat!("APNS_PUBLIC", "_BASE_URL")), "{name}");
    }
}

// ---- Deleting messages: whose messages a deletion reaches (S-12, S-44) ----

/// One We message's copies for every member, each with its deletion keys.
fn we_copies(
    sender: &HttpIdentity,
    members: &[&HttpIdentity],
    prefix: &str,
    client: Option<&str>,
    target: Option<&str>,
    thread_root: Option<&str>,
) -> Vec<Value> {
    members
        .iter()
        .map(|recipient| {
            let id = format!("{prefix}-{}", recipient.device_id);
            let mut envelope = keyed(we_copy(sender, recipient, &id).to_string(), client, target);
            if let Some(root) = thread_root {
                envelope = in_thread(envelope, root);
            }
            serde_json::from_str::<Value>(&envelope).unwrap()
        })
        .collect()
}

#[tokio::test]
async fn a_we_reply_cannot_borrow_another_members_message_id() {
    // S-12: Mallory replies in her own thread under the client_message_id of Alice's message,
    // then deletes her root. Alice's message stays.
    let dir = security_dir("we-borrowed-id");
    let path = dir.join("broker.sqlite3");
    let (broker, router) = security_pair(&dir, None).await;
    let alice = HttpIdentity::new("alice");
    let bob = HttpIdentity::new("bob");
    let mallory = HttpIdentity::new("mallory");
    for identity in [&alice, &bob, &mallory] {
        register(&router, identity).await;
    }
    join_we(&broker, &[&alice, &bob, &mallory]);
    let members = [&alice, &bob, &mallory];
    let (status, body) =
        send_we(&router, &alice, we_copies(&alice, &members, "x", Some("x-1"), None, None)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let root = |prefix| we_copies(&mallory, &members, prefix, Some("m-root"), None, None);
    let (status, body) = send_we(&router, &mallory, root("root")).await;
    assert_eq!(status, StatusCode::OK, "{body}");

    // The borrowed id is refused, copy by copy.
    let (status, body) = send_we(
        &router,
        &mallory,
        we_copies(&mallory, &members, "reply", Some("x-1"), None, Some("m-root")),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["accepted"], json!([]), "{body}");
    let rejected = body["rejected"].as_array().unwrap();
    assert_eq!(rejected.len(), 3, "{body}");
    assert!(
        rejected
            .iter()
            .all(|copy| copy["error"] == json!("message id already exists with a different envelope")),
        "{body}"
    );
    // Her own id is hers to reuse: a retry is the same message.
    let (status, body) = send_we(&router, &mallory, root("root")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["accepted"].as_array().unwrap().len(), 3, "{body}");

    // A reply stored before the refusal existed still takes only itself: its copies by
    // transport id, and what reacts to it, never the message whose id it carries.
    let (status, body) = send_we(
        &router,
        &mallory,
        we_copies(&mallory, &members, "reply", Some("m-reply"), None, Some("m-root")),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    rusqlite::Connection::open(&path)
        .unwrap()
        .execute(
            "UPDATE encrypted_messages SET client_message_id = 'x-1'
             WHERE client_message_id = 'm-reply'",
            [],
        )
        .unwrap();
    let request = json!({ "chat_id": "we", "client_message_ids": ["m-root"] });
    let (status, body) = delete_messages(&router, &mallory, request).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        body,
        deleted(
            &[
                "root-alice",
                "root-bob",
                "root-mallory",
                "reply-alice",
                "reply-bob",
                "reply-mallory"
            ],
            &[],
            &[]
        )
    );
    assert_eq!(
        count(
            &path,
            "SELECT COUNT(*) FROM encrypted_messages WHERE message_id LIKE 'x-%'",
            &[]
        ),
        3,
        "Alice's message survives"
    );
}

#[tokio::test]
async fn a_root_author_still_deletes_every_reply_in_their_we_thread() {
    let dir = security_dir("we-thread-author");
    let path = dir.join("broker.sqlite3");
    let (broker, router) = security_pair(&dir, None).await;
    let alice = HttpIdentity::new("alice");
    let bob = HttpIdentity::new("bob");
    let carol = HttpIdentity::new("carol");
    for identity in [&alice, &bob, &carol] {
        register(&router, identity).await;
    }
    join_we(&broker, &[&alice, &bob, &carol]);
    let members = [&alice, &bob, &carol];
    for (sender, batch) in [
        (&alice, we_copies(&alice, &members, "root", Some("a-root"), None, None)),
        (&bob, we_copies(&bob, &members, "reply", Some("b-reply"), None, Some("a-root"))),
        (&carol, we_copies(&carol, &members, "react", None, Some("b-reply"), None)),
        (&carol, we_copies(&carol, &members, "other", Some("c-other"), None, None)),
    ] {
        let (status, body) = send_we(&router, sender, batch).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["accepted"].as_array().unwrap().len(), 3, "{body}");
    }
    let request = json!({ "chat_id": "we", "client_message_ids": ["a-root"] });
    let (status, body) = delete_messages(&router, &alice, request).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        body,
        deleted(
            &[
                "root-alice",
                "root-bob",
                "root-carol",
                "reply-alice",
                "reply-bob",
                "reply-carol",
                "react-alice",
                "react-bob",
                "react-carol"
            ],
            &[],
            &[]
        )
    );
    assert_eq!(
        count(&path, "SELECT COUNT(*) FROM encrypted_messages", &[]),
        3,
        "only Carol's other message is left"
    );
}

#[tokio::test]
async fn an_outsider_cannot_delete_someone_elses_self_sync_copies() {
    // S-44: Mallory, Alice's contact, learned the id of Alice's message to Bob and names Alice or
    // Bob as her peer. Alice's self-sync copies of her chat with Bob stay.
    let dir = security_dir("self-sync-outsider");
    let path = dir.join("broker.sqlite3");
    let (_, router) = security_pair(&dir, None).await;
    let alice = HttpIdentity::new("alice");
    let bob = HttpIdentity::new("bob");
    let mallory = HttpIdentity::new("mallory");
    for identity in [&alice, &bob, &mallory] {
        register(&router, identity).await;
    }
    befriend(&router, &alice, &bob).await;
    befriend(&router, &alice, &mallory).await;
    let message = |sender: &HttpIdentity, to: &HttpIdentity, id: &str, client: &str| {
        keyed(sender.message(&to.account_id, id, None, None), Some(client), None)
    };
    let reaction = |to: &HttpIdentity, id: &str| {
        let envelope = alice.message(&to.account_id, id, Some(PushBehavior::Suppress), None);
        keyed(envelope, None, Some("c-ab"))
    };
    // Alice's message to Bob, her reply under it and her reaction to it, each with its
    // self-sync copy.
    send(&router, &alice, message(&alice, &bob, "to-bob", "c-ab")).await;
    send(&router, &alice, message(&alice, &alice, "to-bob-sync", "c-ab")).await;
    let reply = message(&alice, &bob, "reply", "c-reply");
    send(&router, &alice, in_thread(reply, "c-ab")).await;
    let reply = message(&alice, &alice, "reply-sync", "c-reply");
    send(&router, &alice, in_thread(reply, "c-ab")).await;
    send(&router, &alice, reaction(&bob, "react")).await;
    send(&router, &alice, reaction(&alice, "react-sync")).await;

    for peer in [&alice, &bob] {
        let request = json!({
            "peer_account_id": peer.account_id,
            "client_message_ids": ["c-ab", "c-reply"]
        });
        let (status, body) = delete_messages(&router, &mallory, request).await;
        assert_eq!((status, body), (StatusCode::OK, deleted(&[], &[], &[])));
    }
    assert_eq!(count(&path, "SELECT COUNT(*) FROM encrypted_messages", &[]), 6);

    // Bob, who is in the chat, still deletes it for both, Alice's self-sync copies included.
    let request = json!({ "peer_account_id": alice.account_id, "client_message_ids": ["c-ab"] });
    let (status, body) = delete_messages(&router, &bob, request).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        body,
        deleted(
            &["to-bob", "to-bob-sync", "reply", "reply-sync", "react", "react-sync"],
            &[],
            &[]
        )
    );
}

// ---- Calls: short room tokens and rooms that close (S-46) ----

/// A LiveKit server that only records `RoomService/DeleteRoom`: the bearer token and the body.
async fn fake_livekit() -> (String, tokio::sync::mpsc::UnboundedReceiver<(String, Value)>) {
    let (sent, received) = tokio::sync::mpsc::unbounded_channel();
    let app = Router::new().route(
        "/twirp/livekit.RoomService/DeleteRoom",
        axum::routing::post(move |headers: axum::http::HeaderMap, axum::Json(body): axum::Json<Value>| {
            let sent = sent.clone();
            async move {
                let token = headers["authorization"].to_str().unwrap().trim_start_matches("Bearer ").to_string();
                sent.send((token, body)).unwrap();
                axum::Json(json!({}))
            }
        }),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (format!("ws://{address}"), received)
}

fn livekit_router(broker: std::sync::Arc<Broker>, url: &str) -> Router {
    let livekit = crate::calls::LiveKitConfig::from_values(
        Some(url.to_string()),
        Some(LIVEKIT_KEY.to_string()),
        Some(LIVEKIT_SECRET.to_string()),
    )
    .unwrap()
    .map(std::sync::Arc::new);
    super::router_with_services(broker, None, None, None, livekit, None)
}

/// The next room the broker deleted, its token checked: the broker's, for that room only.
async fn deleted_room(received: &mut tokio::sync::mpsc::UnboundedReceiver<(String, Value)>) -> String {
    let (token, body) = tokio::time::timeout(Duration::from_secs(10), received.recv())
        .await
        .expect("a DeleteRoom within 10 s")
        .unwrap();
    let claims = jsonwebtoken::decode::<Value>(
        &token,
        &jsonwebtoken::DecodingKey::from_secret(LIVEKIT_SECRET.as_bytes()).unwrap(),
        &jsonwebtoken::Validation::new(jsonwebtoken::Algorithm::HS256),
    )
    .unwrap()
    .claims;
    assert_eq!(claims["iss"], LIVEKIT_KEY);
    let room = body["room"].as_str().unwrap().to_string();
    assert_eq!(
        claims["video"],
        json!({ "room": room, "roomCreate": true, "roomAdmin": true })
    );
    assert!(claims["exp"].as_i64().unwrap() - claims["nbf"].as_i64().unwrap() <= 60);
    room
}

#[tokio::test]
async fn a_room_token_lives_a_minute_and_an_ended_call_closes_its_room() {
    let (url, mut received) = fake_livekit().await;
    let router = livekit_router(std::sync::Arc::new(Broker::new()), &url);
    let (alice, bob, _) = call_pair(&router).await;
    let call_id = crate::calls::new_call_id();
    let (status, started) = place_call(&router, &alice, &bob.account_id, Some(&call_id)).await;
    assert_eq!(status, StatusCode::OK, "{started}");
    let expires_in = started["livekit"]["expires_at"].as_i64().unwrap() - crate::clock::unix_seconds();
    assert!((55..=60).contains(&expires_in), "{expires_in}");
    let (status, _) = call_action(&router, &bob, &call_id, "answer", json!({})).await;
    assert_eq!(status, StatusCode::OK);
    assert!(
        tokio::time::timeout(Duration::from_millis(200), received.recv()).await.is_err(),
        "a call that talks keeps its room"
    );
    let (status, _) = call_action(&router, &alice, &call_id, "end", json!({"reason": "hangup"})).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(deleted_room(&mut received).await, format!("call-{call_id}"));
    // Ending it again closes nothing more.
    let (status, _) = call_action(&router, &bob, &call_id, "end", json!({"reason": "hangup"})).await;
    assert_eq!(status, StatusCode::OK);
    assert!(tokio::time::timeout(Duration::from_millis(200), received.recv()).await.is_err());
}

#[tokio::test]
async fn erasing_removing_or_freezing_a_party_ends_its_calls_and_closes_their_rooms() {
    // SAFETY: every test that sets it sets the same value.
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let (url, mut received) = fake_livekit().await;
    let router = livekit_router(std::sync::Arc::new(Broker::new()), &url);
    let (alice, bob, bob_mac) = call_pair(&router).await;
    let state = |router: Router, party: HttpIdentity, call_id: String| async move {
        let (_, calls) = call(&router, party.request("GET", "/v1/calls", "")).await;
        calls["calls"]
            .as_array()
            .unwrap()
            .iter()
            .find(|call| call["call_id"] == json!(call_id))
            .map(|call| (call["state"].clone(), call["end_reason"].clone()))
    };

    // Bob's Mac erases the phone that answered.
    let call_id = crate::calls::new_call_id();
    place_call(&router, &alice, &bob.account_id, Some(&call_id)).await;
    call_action(&router, &bob, &call_id, "answer", json!({})).await;
    let (status, _) = call(&router, bob_mac.request("POST", "/v1/devices/bob-phone/wipe", "{}")).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(deleted_room(&mut received).await, format!("call-{call_id}"));
    assert_eq!(
        state(router.clone(), alice.on_device("alice-phone"), call_id).await,
        Some((json!("ended"), json!("failed")))
    );

    // The admin removes the caller's device.
    let call_id = crate::calls::new_call_id();
    let (status, body) = place_call(&router, &alice, &bob.account_id, Some(&call_id)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let path = format!("/v1/server-admin/accounts/{}/devices/alice-phone", alice.account_id);
    let (status, _) = call(&router, with_token("DELETE", &path, SERVER_ADMIN_TOKEN, "")).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(deleted_room(&mut received).await, format!("call-{call_id}"));

    // The admin freezes Bob while Carol rings him: every call of his ends.
    let carol = HttpIdentity::new("carol-phone");
    register_named(&router, &carol, "Carol").await;
    accept_each_other(&router, &carol, &bob_mac).await;
    let call_id = crate::calls::new_call_id();
    let (status, body) = place_call(&router, &carol, &bob.account_id, Some(&call_id)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let path = format!("/v1/server-admin/accounts/{}/freeze", bob.account_id);
    let (status, body) = call(&router, with_token("POST", &path, SERVER_ADMIN_TOKEN, "{}")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(deleted_room(&mut received).await, format!("call-{call_id}"));
    assert_eq!(
        state(router.clone(), carol.on_device("carol-phone"), call_id).await,
        Some((json!("ended"), json!("failed")))
    );
}

#[test]
fn the_livekit_server_api_is_the_room_urls_http_origin() {
    let config = |url: &str| {
        crate::calls::LiveKitConfig::from_values(
            Some(url.to_string()),
            Some("key".to_string()),
            Some("secret".to_string()),
        )
        .unwrap()
        .unwrap()
    };
    assert_eq!(config("wss://calls.example.com/").api_base(), "https://calls.example.com");
    assert_eq!(config("ws://127.0.0.1:7880").api_base(), "http://127.0.0.1:7880");
    assert_eq!(config("https://calls.example.com").api_base(), "https://calls.example.com");
}

// ---- Who sees an account's devices and presence (S-45) ----

#[tokio::test]
async fn devices_and_presence_are_seen_only_by_the_account_its_contacts_and_co_members() {
    let g = groups_setup("device-visibility").await;
    // Alice and Bob share a group; Carol and Dave accepted each other; the admin and Dave are in
    // We. Nobody else is related to anybody.
    let group_id = new_group_id("seen");
    create_group(&g, &group_id, &[&g.alice, &g.bob], Some(&g.wika)).await;
    accept_each_other(&g.router, &g.carol, &g.dave).await;
    join_we(&g.broker, &[&g.admin, &g.dave]);
    let address = serve(&g.router).await;
    let _bob_live = open_live_socket(&g.router, address, &g.bob).await;
    let _dave_live = open_live_socket(&g.router, address, &g.dave).await;

    let devices = |viewer: &HttpIdentity, account: &HttpIdentity| {
        let request = viewer.request("GET", &format!("/v1/accounts/{}", account.account_id), "");
        let router = g.router.clone();
        async move {
            let (status, body) = call(&router, request).await;
            assert_eq!(status, StatusCode::OK, "{body}");
            assert!(body["signing_public_key"].is_string(), "the public part stays: {body}");
            body["active_device_ids"].clone()
        }
    };
    let presence = |viewer: &HttpIdentity, account: &HttpIdentity| {
        let request = viewer.request("GET", &format!("/v1/presence/{}", account.account_id), "");
        let router = g.router.clone();
        async move {
            let (status, body) = call(&router, request).await;
            assert_eq!(status, StatusCode::OK, "{body}");
            (body["online"].clone(), body["online_device_ids"].clone())
        }
    };
    let online = |device: &str| (json!(true), json!([device]));
    let hidden = (json!(false), json!([]));

    assert_eq!(devices(&g.alice, &g.alice).await, json!(["alice-mac", "alice-phone"]));
    assert_eq!(devices(&g.alice, &g.bob).await, json!(["bob-phone"]), "a co-member");
    assert_eq!(presence(&g.alice, &g.bob).await, online("bob-phone"));
    assert_eq!(devices(&g.carol, &g.dave).await, json!(["dave-phone"]), "a contact");
    assert_eq!(presence(&g.carol, &g.dave).await, online("dave-phone"));
    assert_eq!(devices(&g.admin, &g.dave).await, json!(["dave-phone"]), "in We together");
    assert_eq!(presence(&g.admin, &g.dave).await, online("dave-phone"));
    // Anybody else gets the public part without them.
    assert_eq!(devices(&g.carol, &g.bob).await, json!([]));
    assert_eq!(presence(&g.carol, &g.bob).await, hidden);
    assert_eq!(devices(&g.bob, &g.dave).await, json!([]));
    assert_eq!(presence(&g.bob, &g.dave).await, hidden);

    // A roster entry is no relationship either.
    for (owner, expected) in [(&g.alice, json!(["bob-phone"])), (&g.carol, json!([]))] {
        let path = format!("/v1/roster/{}", g.bob.account_id);
        let body = json!({ "kind": "person" }).to_string();
        let (status, contact) = call(&g.router, owner.request("PUT", &path, &body)).await;
        assert_eq!(status, StatusCode::OK, "{contact}");
        assert_eq!(contact["active_device_ids"], expected);
        let (_, roster) = call(&g.router, owner.request("GET", "/v1/roster", "")).await;
        assert_eq!(roster["contacts"][0]["active_device_ids"], expected, "{roster}");
    }
    let _ = std::fs::remove_dir_all(&g.dir);
}

// ---- The broker's own pages and the admin routes in a browser ----

#[tokio::test]
async fn the_app_and_admin_pages_run_only_their_own_scripts_and_are_never_framed() {
    use base64::Engine as _;
    use sha2::Digest as _;
    let router = super::router_with_broker(std::sync::Arc::new(Broker::new()));
    for (path, html) in [("/app", super::WEB_APP_HTML), ("/admin", super::ADMIN_APP_HTML)] {
        let response = router
            .clone()
            .oneshot(Request::get(path).body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK, "{path}");
        let headers = response.headers();
        let csp = headers["content-security-policy"].to_str().unwrap();
        // The page's one inline module script, by its hash; nothing inline besides.
        let start = html.find("<script type=\"module\">").unwrap() + "<script type=\"module\">".len();
        let script = &html[start..start + html[start..].find("</script>").unwrap()];
        let hash = base64::engine::general_purpose::STANDARD.encode(sha2::Sha256::digest(script.as_bytes()));
        assert!(csp.contains(&format!("script-src 'sha256-{hash}' https://esm.sh;")), "{path}: {csp}");
        assert!(!csp.contains("unsafe-eval") && !csp.contains("script-src 'unsafe-inline'"), "{csp}");
        assert!(csp.contains("frame-ancestors 'none'"), "{csp}");
        assert!(csp.contains("default-src 'none'"), "{csp}");
        assert_eq!(headers["x-frame-options"], "DENY");
        assert_eq!(headers["x-content-type-options"], "nosniff");
        assert_eq!(headers["referrer-policy"], "no-referrer");
        assert_eq!(html.matches("<script").count(), 1, "{path}: one script, the hashed one");
    }
}

#[tokio::test]
async fn the_admin_routes_answer_no_other_origin() {
    let router = super::router_with_broker(std::sync::Arc::new(Broker::new()));
    let preflight = |path: &str| {
        Request::builder()
            .method("OPTIONS")
            .uri(path)
            .header("origin", "https://elsewhere.example")
            .header("access-control-request-method", "GET")
            .header("access-control-request-headers", "x-tao-admin-token")
            .body(Body::empty())
            .unwrap()
    };
    for path in ["/v1/admin/accounts", "/v1/server-admin/reports"] {
        let response = router.clone().oneshot(preflight(path)).await.unwrap();
        assert!(
            !response.headers().keys().any(|name| name.as_str().starts_with("access-control-")),
            "{path}: {:?}",
            response.headers()
        );
        let mut request = with_token("GET", path, SERVER_ADMIN_TOKEN, "");
        request.headers_mut().insert("origin", "https://elsewhere.example".parse().unwrap());
        let response = router.clone().oneshot(request).await.unwrap();
        assert!(response.headers().get("access-control-allow-origin").is_none(), "{path}");
    }
    // Every other route stays open to browser clients elsewhere: each request is signed.
    let response = router.clone().oneshot(preflight("/v1/roster")).await.unwrap();
    assert_eq!(response.headers()["access-control-allow-origin"], "*");
}

// ---- Live tickets are checked again when they are used ----

/// The status line's code of a live socket opened with `ticket` for `device_id`.
async fn redeem_ticket(address: std::net::SocketAddr, device_id: &str, ticket: String) -> String {
    let device_id = device_id.to_string();
    tokio::task::spawn_blocking(move || {
        use std::io::{Read, Write};
        let mut stream = std::net::TcpStream::connect(address).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        write!(
            stream,
            "GET /v1/live/{device_id}?ticket={ticket} HTTP/1.1\r\nHost: {address}\r\n\
             Upgrade: websocket\r\nConnection: Upgrade\r\n\
             Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        )
        .unwrap();
        let mut head = [0_u8; 12];
        stream.read_exact(&mut head).unwrap();
        String::from_utf8_lossy(&head[9..12]).to_string()
    })
    .await
    .unwrap()
}

#[tokio::test]
async fn a_live_ticket_opens_nothing_once_its_device_is_removed_or_the_keys_changed() {
    // SAFETY: every test that sets it sets the same value.
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let dir = security_dir("ticket-recheck");
    let (_, router) = security_pair(&dir, None).await;
    let address = serve(&router).await;
    let mac = HttpIdentity::new("mac");
    register(&router, &mac).await;
    let account = mac.account_id.clone();
    let ticket_for = |device: &HttpIdentity| {
        let request = device.request("POST", "/v1/live-tickets", "");
        let router = router.clone();
        async move {
            let (status, body) = call(&router, request).await;
            assert_eq!(status, StatusCode::OK, "{body}");
            body["ticket"].as_str().unwrap().to_string()
        }
    };

    let phone = mac.on_device("phone");
    let ipad = mac.on_device("ipad");
    add_device(&router, &phone).await;
    add_device(&router, &ipad).await;

    // The mac reissues the keys after the ipad got its ticket.
    let ticket = ticket_for(&ipad).await;
    let next = rekeyed(&account, "mac");
    let now = crate::clock::unix_millis();
    let body = leaving_out(&rotation_body(&account, 1, &mac, &next, now, json!([])), &["phone", "ipad"]);
    let (status, body) = call(&router, mac.request("POST", "/v1/accounts/me/keys/rotate", &body)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(redeem_ticket(address, "ipad", ticket).await, "401");

    // The admin removes the phone after it got its ticket.
    let ticket = ticket_for(&next.on_device("phone")).await;
    let path = format!("/v1/server-admin/accounts/{account}/devices/phone");
    let (status, _) = call(&router, with_token("DELETE", &path, SERVER_ADMIN_TOKEN, "")).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(redeem_ticket(address, "phone", ticket).await, "404");

    // A ticket of an active device under the current key opens the socket.
    let ticket = ticket_for(&next).await;
    assert_eq!(redeem_ticket(address, "mac", ticket).await, "101");
    std::fs::remove_dir_all(dir).unwrap();
}

// ---- A push picture only from a server-trusted bot (docs/protocol.md "What a push carries") ----

#[tokio::test]
async fn only_a_server_trusted_bot_puts_a_picture_in_a_push() {
    unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
    let dir = security_dir("push-image");
    let broker = std::sync::Arc::new(Broker::new_persistent(dir.join("broker.sqlite3")).unwrap());
    let bot = broker.create_bot(Some("Painter".to_string())).unwrap();
    let router = calls_router(broker.clone());
    let alice = HttpIdentity::new("alice-phone");
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &alice).await;
    register(&router, &bob).await;
    accept_each_other(&router, &alice, &bob).await;
    let subscribe = json!({ "target_account_id": bot.account_id }).to_string();
    let (status, body) = call(&router, bob.request("POST", "/v1/subscriptions/request", &subscribe)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let address = serve(&router).await;
    let socket = open_live_socket(&router, address, &bob).await;
    const PICTURE: &str = "https://tracker.example/pixel.png";

    // A contact's picture is accepted and dropped: bob's phone would fetch it unasked.
    let mut envelope: Value =
        serde_json::from_str(&alice.message(&bob.account_id, "from-alice", None, None)).unwrap();
    envelope["push_image_url"] = json!(PICTURE);
    let (status, body) = call(&router, alice.request("POST", "/v1/messages", &envelope.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let frame = next_json_frame(socket.try_clone().unwrap()).await;
    assert_eq!(frame["message_id"], "from-alice");
    assert!(frame.get("push_image_url").is_none_or(Value::is_null), "{frame}");

    // The broker's own bot keeps its picture.
    let plaintext = encode_b64(br#"{"version":"v1","kind":"tao-silence-message","text":"art"}"#);
    let request = json!({ "recipient_account_id": bob.account_id, "plaintext_b64": plaintext,
                          "push_image_url": PICTURE });
    let (status, body) = call(&router, bot_request(&bot.token, "POST", "/v1/bot-api/messages", request)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let frame = next_json_frame(socket.try_clone().unwrap()).await;
    assert_eq!(frame["sender_account_id"], bot.account_id);
    assert_eq!(frame["push_image_url"], PICTURE);

    let db = dir.join("broker.sqlite3");
    let stored = |sender: &str| {
        count(&db, "SELECT COUNT(*) FROM encrypted_messages
                    WHERE sender_account_id = ?1 AND push_image_url IS NOT NULL", &[sender])
    };
    assert_eq!(stored(&alice.account_id), 0);
    assert_eq!(stored(&bot.account_id), 1);
    std::fs::remove_dir_all(dir).unwrap();
}

// ---- Bounded devices and keys (docs/protocol.md "Registration") ----

#[tokio::test]
async fn device_ids_labels_and_the_number_of_devices_are_bounded() {
    let router = super::router_with_broker(std::sync::Arc::new(Broker::new()));
    let alice = HttpIdentity::new("alice-phone");
    register(&router, &alice).await;
    let add = |device_id: String, label: String| {
        let device = alice.on_device(&device_id);
        let body = json!({ "device_id": device_id, "label": label }).to_string();
        let router = router.clone();
        async move { call(&router, device.request("POST", "/v1/devices", &body)).await }
    };
    for (device_id, label) in [("d".repeat(129), "Mac".to_string()), ("mac".to_string(), "я".repeat(129))] {
        let (status, body) = add(device_id, label).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
    }
    // At the bounds: 128 bytes of id, 128 characters of label (256 bytes of Cyrillic).
    assert_eq!(add("d".repeat(128), "я".repeat(128)).await.0, StatusCode::OK);
    // Two active devices so far; at most 100.
    for n in 2..100 {
        let (status, body) = add(format!("device-{n}"), "Device".to_string()).await;
        assert_eq!(status, StatusCode::OK, "{n}: {body}");
    }
    let (status, body) = add("one-too-many".to_string(), "Device".to_string()).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
    assert!(body["error"].as_str().unwrap().contains("at most 100 active devices"), "{body}");
}

#[tokio::test]
async fn an_encryption_key_that_is_not_32_bytes_registers_nothing() {
    let router = super::router_with_broker(std::sync::Arc::new(Broker::new()));
    for length in [16, 31, 33, 64] {
        let alice = HttpIdentity::new("alice-phone");
        let mut registration: AccountRegistration = serde_json::from_str(&alice.registration()).unwrap();
        registration.encryption_public_key = encode_b64(&vec![9u8; length]);
        registration.key_bundle_signature = alice.sign(&canonical_key_bundle(&registration));
        let request = Request::post("/v1/accounts")
            .header("content-type", "application/json")
            .body(Body::from(serde_json::to_string(&registration).unwrap()))
            .unwrap();
        let (status, body) = call(&router, request).await;
        assert_eq!(
            (status, body),
            (StatusCode::BAD_REQUEST, json!({ "error": "encryption_public_key must be 32 bytes" })),
            "{length} bytes"
        );
    }
}
