// Muted chats, push tags and the extra pushes (schema 48) over HTTP: docs/protocol.md "Muted chats",
// "Push tags and extra pushes". Included into `http::tests`, so it shares that module's helpers (and
// those of http_security_tests.rs, http_groups_tests.rs and http_system_tests.rs).

type PushReceiver = tokio::sync::mpsc::UnboundedReceiver<Value>;

fn in_ms(ms: i64) -> i64 {
    crate::clock::unix_millis() + ms
}

const HOUR_MS: i64 = 3_600_000;

async fn mute(router: &Router, device: &HttpIdentity, chat_id: &str, body: Value) -> (StatusCode, Value) {
    let path = format!("/v1/chats/{chat_id}/mute");
    call(router, device.request("PUT", &path, &body.to_string())).await
}

async fn unmute(router: &Router, device: &HttpIdentity, chat_id: &str) -> (StatusCode, Value) {
    let path = format!("/v1/chats/{chat_id}/mute");
    call(router, device.request("DELETE", &path, "")).await
}

async fn mutes_of(router: &Router, device: &HttpIdentity) -> Value {
    let (status, body) = call(router, device.request("GET", "/v1/mutes", "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body
}

/// The device's FCM token, with what it says of itself.
async fn fcm_token_with(router: &Router, device: &HttpIdentity, token: &str, extra: Value) {
    let path = format!("/v1/devices/{}/push-token", device.device_id);
    let mut body = json!({ "platform": "fcm", "token": token });
    body.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
    let (status, body) = call(router, device.request("POST", &path, &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
}

async fn next_push(sent: &mut PushReceiver) -> Value {
    tokio::time::timeout(Duration::from_secs(10), sent.recv())
        .await
        .expect("a push within 10 s")
        .expect("push")["message"]
        .clone()
}

/// The pushes of the setup itself (a device was added) out of the way.
async fn settled(sent: &mut PushReceiver) {
    while tokio::time::timeout(Duration::from_millis(300), sent.recv()).await.is_ok() {}
}

async fn no_push(sent: &mut PushReceiver, why: &str) {
    if let Ok(push) = tokio::time::timeout(Duration::from_millis(300), sent.recv()).await {
        panic!("{why}: {push:?}");
    }
}

#[tokio::test]
async fn a_mute_is_the_accounts_and_every_device_reads_it() {
    let (dir, _, router, _, phone, mac, bob) = wipe_setup("mute-routes", None).await;
    let capabilities = server_info_capabilities(&router).await;
    assert!(capabilities.contains(&json!("chat-mute")) && capabilities.contains(&json!("push-tags")));
    assert_eq!(mutes_of(&router, &phone).await, json!({ "revision": 0, "mutes": [] }));
    assert!(inbox_body(&router, &mac).await.get("mutes_revision").is_none());

    let until = in_ms(HOUR_MS);
    let (status, body) = mute(&router, &phone, &bob.account_id, json!({ "until_ms": until })).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["revision"], 1);
    let row = body["mute"].clone();
    assert!(row["set_at_ms"].as_i64().unwrap() <= in_ms(0));
    assert_eq!(
        row,
        json!({
            "chat_id": bob.account_id, "until_ms": until, "forever": false, "set_by": "account",
            "set_by_device_id": "alice-phone", "set_at_ms": row["set_at_ms"],
        })
    );
    // The Mac reads the same, and its inbox says there is something to read; Bob hears nothing.
    assert_eq!(mutes_of(&router, &mac).await, json!({ "revision": 1, "mutes": [row] }));
    assert_eq!(inbox_body(&router, &mac).await["mutes_revision"], 1);
    assert_eq!(mutes_of(&router, &bob).await, json!({ "revision": 0, "mutes": [] }));
    assert!(inbox_body(&router, &bob).await.get("mutes_revision").is_none());

    // The same end from the other device changes nothing: the first device stays named.
    let (_, same) = mute(&router, &mac, &bob.account_id, json!({ "until_ms": until })).await;
    assert_eq!(same, body);
    // Forever instead, from the Mac.
    let (status, forever) = mute(&router, &mac, &bob.account_id, json!({ "forever": true })).await;
    assert_eq!(status, StatusCode::OK, "{forever}");
    assert_eq!(forever["revision"], 2);
    assert_eq!(forever["mute"]["forever"], true);
    assert_eq!(forever["mute"]["set_by_device_id"], "alice-mac");
    assert!(forever["mute"].get("until_ms").is_none());
    // We is a chat like any other.
    assert_eq!(mute(&router, &phone, "we", json!({ "forever": true })).await.0, StatusCode::OK);
    assert_eq!(mutes_of(&router, &phone).await["mutes"].as_array().unwrap().len(), 2);

    let (status, body) = unmute(&router, &phone, &bob.account_id).await;
    assert_eq!((status, body), (StatusCode::OK, json!({ "revision": 4, "mute": null })));
    // A chat that is not muted, or was never there, is as good as unmuted.
    for chat_id in [bob.account_id.as_str(), "nobody"] {
        assert_eq!(unmute(&router, &phone, chat_id).await, (StatusCode::OK, json!({ "revision": 4, "mute": null })));
    }
    // The person's own changes are no system message.
    assert_eq!(codes(&system_messages_of(&router, &phone, "").await), ["device.added"]);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_mute_is_refused_unsigned_malformed_and_for_chats_that_are_not_the_accounts() {
    let g = groups_setup("mute-refused").await;
    let forever = || json!({ "forever": true });
    for (method, path) in [("GET", "/v1/mutes"), ("PUT", "/v1/chats/we/mute"), ("DELETE", "/v1/chats/we/mute")] {
        let unsigned = Request::builder().method(method).uri(path).body(Body::from(forever().to_string())).unwrap();
        assert_eq!(call(&g.router, unsigned).await.0, StatusCode::UNAUTHORIZED, "{method} {path}");
    }
    // Signed by one account in the name of another: Bob's key, Alice's id.
    let mut forged = g.bob.on_device("alice-phone");
    forged.account_id = g.alice.account_id.clone();
    assert_eq!(mute(&g.router, &forged, "we", forever()).await.0, StatusCode::UNAUTHORIZED);

    for (body, message) in [
        (json!({}), "a mute needs until_ms or forever: true"),
        (json!({ "forever": false }), "a mute needs until_ms or forever: true"),
        (json!({ "forever": "yes" }), "a mute needs until_ms or forever: true"),
        (json!({ "forever": true, "until_ms": in_ms(HOUR_MS) }), "a mute needs until_ms or forever: true"),
        (json!({ "until_ms": "tomorrow" }), "until_ms must be a time in Unix ms"),
        (json!({ "until_ms": 1.5 }), "until_ms must be a time in Unix ms"),
        (json!({ "until_ms": in_ms(-1) }), "until_ms must be in the future"),
        // Seconds instead of milliseconds.
        (json!({ "until_ms": in_ms(HOUR_MS) / 1000 }), "until_ms must be in the future"),
        (json!({ "until_ms": in_ms(367 * 24 * HOUR_MS) }), "until_ms must be at most 366 days ahead"),
        (json!({ "until_ms": i64::MAX }), "until_ms must be at most 366 days ahead"),
    ] {
        assert_eq!(mute(&g.router, &g.alice, "we", body).await, (StatusCode::BAD_REQUEST, error(message)));
    }
    let (status, body) = mute(&g.router, &g.alice, &g.alice.account_id, forever()).await;
    assert_eq!((status, body), (StatusCode::BAD_REQUEST, error("Saved Messages cannot be muted")));
    assert_eq!(mute(&g.router, &g.alice, "nobody", forever()).await.0, StatusCode::NOT_FOUND);
    let (status, body) = mute(&g.router, &g.wika, "we", forever()).await;
    assert_eq!((status, body), (StatusCode::BAD_REQUEST, error("only a person mutes chats")));

    // A group: its members, and nobody else learns from the answer that it exists.
    let group_id = new_group_id("mute");
    create_group(&g, &group_id, &[&g.alice, &g.bob], None).await;
    assert_eq!(mute(&g.router, &g.alice, &group_id, forever()).await.0, StatusCode::OK);
    let outsider = mute(&g.router, &g.carol, &group_id, forever()).await;
    assert_eq!(outsider.0, StatusCode::NOT_FOUND);
    assert_eq!(outsider, mute(&g.router, &g.carol, &new_group_id("none"), forever()).await);
    // Nothing refused left a trace.
    assert_eq!(mutes_of(&g.router, &g.carol).await, json!({ "revision": 0, "mutes": [] }));
    assert_eq!(mutes_of(&g.router, &g.alice).await["revision"], 1);
    std::fs::remove_dir_all(g.dir).unwrap();
}

#[tokio::test]
async fn a_muted_chat_is_delivered_but_not_announced() {
    let (_google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let (dir, _, router, _, phone, mac, bob) = wipe_setup("mute-push", Some(std::sync::Arc::new(fcm))).await;
    let carol = HttpIdentity::new("carol-phone");
    register_named(&router, &carol, "Carol").await;
    accept_each_other(&router, &carol, &phone).await;
    fcm_token(&router, &phone).await;
    settled(&mut sent).await;
    assert_eq!(mute(&router, &mac, &bob.account_id, json!({ "forever": true })).await.0, StatusCode::OK);

    send(&router, &bob, bob.message(&phone.account_id, "quiet", Some(PushBehavior::Notify), None)).await;
    no_push(&mut sent, "a muted chat is not announced").await;
    assert_eq!(inbox_of(&router, &phone).await.len(), 1, "it is delivered all the same");
    // Only this chat, and only for Alice.
    send(&router, &carol, carol.message(&phone.account_id, "loud", None, None)).await;
    assert_eq!(next_push(&mut sent).await["data"]["message_id"], "loud");
    fcm_token_with(&router, &bob, "bob-token", json!({})).await;
    send(&router, &phone, phone.message(&bob.account_id, "to-bob", None, None)).await;
    assert_eq!(next_push(&mut sent).await["data"]["message_id"], "to-bob");

    // The muted message opened no push window: the first one after the mute knocks.
    assert_eq!(unmute(&router, &phone, &bob.account_id).await.0, StatusCode::OK);
    send(&router, &bob, bob.message(&phone.account_id, "again", None, None)).await;
    assert_eq!(next_push(&mut sent).await["data"]["message_id"], "again");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_mute_ends_by_itself() {
    let (_google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let (dir, _, router, _, phone, _, bob) = wipe_setup("mute-expiry", Some(std::sync::Arc::new(fcm))).await;
    fcm_token(&router, &phone).await;
    settled(&mut sent).await;
    let (status, _) = mute(&router, &phone, &bob.account_id, json!({ "until_ms": in_ms(700) })).await;
    assert_eq!(status, StatusCode::OK);
    send(&router, &bob, bob.message(&phone.account_id, "during", None, None)).await;
    no_push(&mut sent, "muted").await;
    tokio::time::sleep(Duration::from_millis(600)).await;
    send(&router, &bob, bob.message(&phone.account_id, "after", None, None)).await;
    assert_eq!(next_push(&mut sent).await["data"]["message_id"], "after");
    // An ended mute is no mute, and its end is no change.
    assert_eq!(mutes_of(&router, &phone).await, json!({ "revision": 1, "mutes": [] }));
    let db = dir.join("broker.sqlite3");
    assert_eq!(count(&db, "SELECT COUNT(*) FROM chat_mutes", &[]), 1);
    // The next change clears it away.
    assert_eq!(unmute(&router, &phone, "we").await.1, json!({ "revision": 1, "mute": null }));
    assert_eq!(count(&db, "SELECT COUNT(*) FROM chat_mutes", &[]), 0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_message_held_in_a_push_window_asks_the_mute_again() {
    let (_google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let (dir, _, router, _, phone, _, bob) = wipe_setup("mute-held", Some(std::sync::Arc::new(fcm))).await;
    fcm_token(&router, &phone).await;
    settled(&mut sent).await;
    send(&router, &bob, bob.message(&phone.account_id, "first", None, None)).await;
    assert_eq!(next_push(&mut sent).await["data"]["message_id"], "first");
    // Held until the window ends; muted before it does.
    send(&router, &bob, bob.message(&phone.account_id, "held", None, None)).await;
    assert_eq!(mute(&router, &phone, &bob.account_id, json!({ "forever": true })).await.0, StatusCode::OK);
    let window = super::push_notification_min_interval() + Duration::from_millis(500);
    assert!(tokio::time::timeout(window, sent.recv()).await.is_err(), "muted while it was held");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_device_that_takes_muted_pushes_is_woken_quietly() {
    let (_google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let (dir, _, router, _, phone, _, bob) = wipe_setup("mute-wake", Some(std::sync::Arc::new(fcm))).await;
    fcm_token_with(&router, &phone, "alice-token", json!({ "accepts": ["muted", "someday"] })).await;
    settled(&mut sent).await;
    assert_eq!(mute(&router, &phone, &bob.account_id, json!({ "forever": true })).await.0, StatusCode::OK);
    send(&router, &bob, bob.message(&phone.account_id, "quiet", None, None)).await;
    assert_eq!(
        next_push(&mut sent).await,
        json!({
            "token": "alice-token",
            "data": {
                "kind": "message", "muted": "true", "notification_sound": "family",
                "sender_account_id": bob.account_id, "message_id": "quiet"
            },
            "android": {
                "priority": "NORMAL", "ttl": "14400s", "collapse_key": format!("taos-{}", bob.account_id)
            }
        })
    );
    // Registered again without the word (an older app over it): nothing.
    fcm_token_with(&router, &phone, "alice-token", json!({})).await;
    assert_eq!(unmute(&router, &phone, &bob.account_id).await.0, StatusCode::OK);
    assert_eq!(mute(&router, &phone, &bob.account_id, json!({ "forever": true })).await.0, StatusCode::OK);
    tokio::time::sleep(super::push_notification_min_interval()).await;
    send(&router, &bob, bob.message(&phone.account_id, "quieter", None, None)).await;
    no_push(&mut sent, "the app does not know muted pushes").await;
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_direct_mute_leaves_we_and_groups_and_a_groups_mute_its_people() {
    let (_google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let admin = HttpIdentity::new("admin");
    let alice = HttpIdentity::new("alice");
    let bob = HttpIdentity::new("bob");
    let broker = std::sync::Arc::new(Broker::new().with_admin_account_id(Some(&admin.account_id)));
    let router = super::router_with_services(broker, None, Some(std::sync::Arc::new(fcm)), None, None, None);
    for (identity, name) in [(&admin, "Admin"), (&alice, "Alice"), (&bob, "Bob")] {
        register_named(&router, identity, name).await;
    }
    accept_each_other(&router, &alice, &bob).await;
    fcm_token(&router, &bob).await;
    let group_id = new_group_id("mute");
    let first = signed_by(&admin, draft(&admin, &group_id, 1, "", &[&alice, &bob], None));
    assert_eq!(put_group(&router, &admin, &first, &[]).await.0, StatusCode::OK);
    let to_group = |message_id: &str| {
        vec![group_copy(&alice, &bob, message_id, &group_id, None), group_copy(&alice, &alice, &format!("{message_id}-own"), &group_id, None)]
    };

    // Alice's direct chat muted: what she writes in the group still knocks.
    assert_eq!(mute(&router, &bob, &alice.account_id, json!({ "forever": true })).await.0, StatusCode::OK);
    assert_eq!(send_group(&router, &alice, &group_id, to_group("one")).await.0, StatusCode::OK);
    assert_eq!(next_push(&mut sent).await["data"]["chat_id"], json!(group_id));
    // The group muted instead: her direct message knocks, the group does not.
    assert_eq!(unmute(&router, &bob, &alice.account_id).await.0, StatusCode::OK);
    assert_eq!(mute(&router, &bob, &group_id, json!({ "forever": true })).await.0, StatusCode::OK);
    tokio::time::sleep(super::push_notification_min_interval()).await;
    assert_eq!(send_group(&router, &alice, &group_id, to_group("two")).await.0, StatusCode::OK);
    no_push(&mut sent, "the group is muted").await;
    send(&router, &alice, alice.message(&bob.account_id, "direct", None, None)).await;
    assert_eq!(next_push(&mut sent).await["data"]["message_id"], "direct");
}

#[tokio::test]
async fn calls_system_messages_and_wipes_are_never_muted() {
    let (_google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let livekit = crate::calls::LiveKitConfig::from_values(
        Some(LIVEKIT_URL.to_string()), Some(LIVEKIT_KEY.to_string()), Some(LIVEKIT_SECRET.to_string()),
    ).unwrap().map(std::sync::Arc::new);
    let router = super::router_with_services(
        std::sync::Arc::new(Broker::new()), None, Some(std::sync::Arc::new(fcm)), None, livekit, None);
    let (alice, bob, bob_mac) = call_pair(&router).await;
    fcm_token_with(&router, &bob, "bob-token", json!({ "accepts": ["call"] })).await;
    // An Android device whose app has no calls is not rung.
    fcm_token_with(&router, &bob_mac, "older-token", json!({})).await;
    settled(&mut sent).await;
    for chat_id in [alice.account_id.as_str(), "we"] {
        assert_eq!(mute(&router, &bob, chat_id, json!({ "forever": true })).await.0, StatusCode::OK);
    }

    let (status, started) = place_call(&router, &alice, &bob.account_id, None).await;
    assert_eq!(status, StatusCode::OK, "{started}");
    let ring = next_push(&mut sent).await;
    assert_eq!(ring["token"], "bob-token");
    assert_eq!(
        ring["data"],
        json!({
            "kind": "call", "call_id": started["call"]["call_id"], "media": "audio",
            "caller_account_id": alice.account_id, "caller_display_name": "Alice",
            "ring_expires_at_ms": started["call"]["ring_expires_at_ms"].as_i64().unwrap().to_string(),
        })
    );
    assert_eq!(ring["android"]["priority"], "HIGH");
    let ttl: i64 = ring["android"]["ttl"].as_str().unwrap().trim_end_matches('s').parse().unwrap();
    assert!((55..=60).contains(&ttl), "{ttl}");
    no_push(&mut sent, "only the device that takes calls").await;

    // A new device (security) wakes the others, and an erased one is told.
    let _pad = add_named_device(&router, &bob, "bob-pad", "Pad").await;
    let mut kinds = [next_push(&mut sent).await, next_push(&mut sent).await].map(|push| push["data"]["kind"].clone());
    assert_eq!(kinds, [json!("system"), json!("system")]);
    let (status, _) = call(&router, bob.request("POST", "/v1/devices/bob-mac/wipe", "{}")).await;
    assert_eq!(status, StatusCode::OK);
    kinds = [next_push(&mut sent).await, next_push(&mut sent).await].map(|push| push["data"]["kind"].clone());
    assert!(kinds.contains(&json!("wipe")), "{kinds:?}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn live_sockets_get_mutes_frames_only_when_they_ask() {
    let (dir, _, router, admin, phone, mac, bob) = wipe_setup("mute-live", None).await;
    let address = serve(&router).await;
    assert_eq!(mute(&router, &phone, "we", json!({ "forever": true })).await.0, StatusCode::OK);
    let asked = open_live_socket_with(&router, address, &mac, "mutes=1&").await;
    let plain = open_live_socket(&router, address, &phone).await;
    let others = open_live_socket_with(&router, address, &bob, "mutes=1&").await;
    let next = |stream: &std::net::TcpStream| next_json_frame(stream.try_clone().unwrap());
    let frame = |revision: i64| json!({ "type": "mutes", "revision": revision });
    // The revision so far, then each change, the admin's too.
    assert_eq!(next(&asked).await, frame(1));
    assert_eq!(unmute(&router, &phone, "we").await.0, StatusCode::OK);
    assert_eq!(next(&asked).await, frame(2));
    // Nothing changed: no frame.
    assert_eq!(unmute(&router, &phone, "we").await.0, StatusCode::OK);
    let app = server_admin_app(&router, &admin).await;
    let instance = app["instance_id"].as_str().unwrap();
    let command = json!({ "type": "chat.mute", "account_id": phone.account_id, "chat_id": bob.account_id, "forever": true });
    assert_eq!(admin_event(&router, &admin, instance, "m1", command).await.0, StatusCode::OK);
    assert_eq!(next(&asked).await, frame(3));
    // The socket that did not ask, and the other account's, got none of it before this message.
    send(&router, &bob, bob.message(&phone.account_id, "to-alice", None, None)).await;
    assert_eq!(next(&plain).await["message_id"], "to-alice");
    send(&router, &phone, phone.message(&bob.account_id, "to-bob", None, None)).await;
    assert_eq!(next(&others).await["message_id"], "to-bob");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn the_admin_mutes_a_chat_for_a_person_who_hears_of_it_and_may_undo_it() {
    let (_google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let (dir, _, router, admin, phone, mac, bob) = wipe_setup("mute-admin", Some(std::sync::Arc::new(fcm))).await;
    fcm_token(&router, &phone).await;
    settled(&mut sent).await;
    let app = server_admin_app(&router, &admin).await;
    let instance = app["instance_id"].as_str().unwrap().to_string();
    let command = |kind: &str, account_id: &str, chat_id: &str, extra: Value| {
        let mut event = json!({ "type": kind, "account_id": account_id, "chat_id": chat_id });
        event.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        event
    };
    let until = 4_102_444_800_000_i64.min(in_ms(8 * HOUR_MS));

    // Only the admin: neither Alice for herself nor Bob for her.
    for (event_id, other) in [("x1", &phone), ("x2", &bob)] {
        let event = command("chat.mute", &phone.account_id, &bob.account_id, json!({ "forever": true }));
        assert_ne!(admin_event(&router, other, &instance, event_id, event).await.0, StatusCode::OK);
    }
    assert_eq!(mutes_of(&router, &phone).await["revision"], 0);

    let event = command("chat.mute", &phone.account_id, &bob.account_id, json!({ "until_ms": until }));
    let (status, body) = admin_event(&router, &admin, &instance, "m1", event.clone()).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let row = mutes_of(&router, &mac).await["mutes"][0].clone();
    assert_eq!(row["set_by"], "admin");
    assert_eq!(row["until_ms"], until);
    assert!(row.get("set_by_device_id").is_none());
    // It holds: Bob's message is delivered, unannounced.
    send(&router, &bob, bob.message(&phone.account_id, "quiet", None, None)).await;
    no_push(&mut sent, "muted by the admin; and the news of it wakes nobody").await;

    let body = system_messages_of(&router, &phone, "").await;
    assert_eq!(codes(&body), ["device.added", "chat.muted"]);
    let told = &body["messages"][1];
    assert_eq!(told["severity"], "info");
    assert_eq!(told["params"], json!({ "chat_id": bob.account_id, "name": "Bob", "until_ms": until, "by": "admin" }));
    let at = crate::clock::utc_minute(until).unwrap();
    assert_eq!(told["text"], format!("The server admin muted “Bob” until {at} UTC."));
    // The same event again (a retry), and the same mute again, are no news.
    for event_id in ["m1", "m2"] {
        assert_eq!(admin_event(&router, &admin, &instance, event_id, event.clone()).await.0, StatusCode::OK);
    }
    assert_eq!(codes(&system_messages_of(&router, &phone, "").await).len(), 2);
    assert_eq!(mutes_of(&router, &phone).await["revision"], 1);

    // The snapshot shows whose it is, on Alice alone.
    let snapshot = admin_state(&router, &admin, &instance).await;
    let person = |account_id: &str| {
        snapshot["people"].as_array().unwrap().iter().find(|p| p["account_id"] == account_id).unwrap().clone()
    };
    let mut listed = row.clone();
    listed["name"] = json!("Bob");
    assert_eq!(person(&phone.account_id)["mutes"], json!([listed]));
    assert_eq!(person(&bob.account_id)["mutes"], json!([]));

    // The person has the last word until the admin speaks again.
    assert_eq!(unmute(&router, &phone, &bob.account_id).await.0, StatusCode::OK);
    assert_eq!(mutes_of(&router, &mac).await["mutes"], json!([]));
    assert_eq!(codes(&system_messages_of(&router, &phone, "").await).len(), 2, "her own change is no news");
    let event = command("chat.mute", &phone.account_id, "we", json!({ "forever": true }));
    assert_eq!(admin_event(&router, &admin, &instance, "m3", event).await.0, StatusCode::OK);
    let event = command("chat.unmute", &phone.account_id, "we", json!({}));
    assert_eq!(admin_event(&router, &admin, &instance, "m4", event.clone()).await.0, StatusCode::OK);
    assert_eq!(admin_event(&router, &admin, &instance, "m5", event).await.0, StatusCode::OK);
    let body = system_messages_of(&router, &phone, "").await;
    assert_eq!(codes(&body)[2..], ["chat.muted", "chat.unmuted"]);
    assert_eq!(body["messages"][2]["text"], "The server admin muted We.");
    assert_eq!(body["messages"][2]["params"], json!({ "chat_id": "we", "forever": true, "by": "admin" }));
    assert_eq!(body["messages"][3]["text"], "The server admin unmuted We.");

    for (event_id, event, expected) in [
        ("r1", command("chat.mute", "nobody", "we", json!({ "forever": true })), StatusCode::NOT_FOUND),
        ("r2", command("chat.mute", &phone.account_id, "nobody", json!({ "forever": true })), StatusCode::NOT_FOUND),
        ("r3", command("chat.mute", &phone.account_id, "we", json!({})), StatusCode::BAD_REQUEST),
        ("r4", command("chat.mute", &phone.account_id, "we", json!({ "until_ms": 1 })), StatusCode::BAD_REQUEST),
        ("r5", command("chat.mute", &phone.account_id, "", json!({ "forever": true })), StatusCode::BAD_REQUEST),
        ("r6", command("chat.mute", &phone.account_id, &phone.account_id, json!({ "forever": true })), StatusCode::BAD_REQUEST),
        ("r7", command("chat.mute", &phone.account_id, &new_group_id("none"), json!({ "forever": true })), StatusCode::NOT_FOUND),
    ] {
        let (status, body) = admin_event(&router, &admin, &instance, event_id, event).await;
        assert_eq!(status, expected, "{event_id}: {body}");
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn the_admins_snapshot_offers_a_persons_groups_and_a_groups_mute_names_it() {
    let g = groups_setup("mute-admin-group").await;
    let group_id = new_group_id("mute");
    create_group(&g, &group_id, &[&g.alice, &g.bob], Some(&g.wika)).await;
    let app = server_admin_app(&g.router, &g.admin).await;
    let instance = app["instance_id"].as_str().unwrap();
    let event = json!({ "type": "chat.mute", "account_id": g.alice.account_id, "chat_id": group_id, "forever": true });
    assert_eq!(admin_event(&g.router, &g.admin, instance, "m1", event).await.0, StatusCode::OK);
    let snapshot = admin_state(&g.router, &g.admin, instance).await;
    let person = |device: &HttpIdentity| {
        snapshot["people"].as_array().unwrap().iter().find(|p| p["account_id"] == device.account_id).unwrap().clone()
    };
    assert_eq!(person(&g.alice)["group_chats"], json!([{ "chat_id": group_id, "title": "Family" }]));
    assert_eq!(person(&g.alice)["mutes"][0]["name"], "Family");
    assert_eq!(person(&g.carol)["group_chats"], json!([]));
    let body = system_messages_of(&g.router, &g.alice, "").await;
    assert_eq!(body["messages"][1]["text"], "The server admin muted “Family”.");
    std::fs::remove_dir_all(g.dir).unwrap();
}

#[tokio::test]
async fn mutes_go_with_either_account() {
    let (dir, _, router, _, phone, _, bob) = wipe_setup("mute-deleted", None).await;
    let carol = HttpIdentity::new("carol-phone");
    register_named(&router, &carol, "Carol").await;
    assert_eq!(mute(&router, &phone, &bob.account_id, json!({ "forever": true })).await.0, StatusCode::OK);
    assert_eq!(mute(&router, &phone, &carol.account_id, json!({ "forever": true })).await.0, StatusCode::OK);
    assert_eq!(mute(&router, &bob, &phone.account_id, json!({ "forever": true })).await.0, StatusCode::OK);
    let (status, body) = call(&router, bob.request("DELETE", "/v1/accounts/me", "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let left = mutes_of(&router, &phone).await["mutes"].clone();
    assert_eq!(left.as_array().unwrap().len(), 1);
    assert_eq!(left[0]["chat_id"], json!(carol.account_id));
    let db = dir.join("broker.sqlite3");
    assert_eq!(count(&db, "SELECT COUNT(*) FROM chat_mutes", &[]), 1);
    assert_eq!(count(&db, "SELECT COUNT(*) FROM account_mute_state", &[]), 1);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn two_accounts_of_one_phone_share_a_token_and_each_push_says_whose_it_is() {
    let (_google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let (dir, _, router, _, phone, _, bob) = wipe_setup("push-tags", Some(std::sync::Arc::new(fcm))).await;
    // One phone, one token: Alice's account and Carol's, both friends of Bob.
    let carol = HttpIdentity::new("carol-on-alice-phone");
    register_named(&router, &carol, "Carol").await;
    accept_each_other(&router, &carol, &bob).await;
    fcm_token_with(&router, &phone, "one-token", json!({ "push_tag": "tag_A-1" })).await;
    fcm_token_with(&router, &carol, "one-token", json!({ "push_tag": "tag_B-2" })).await;
    settled(&mut sent).await;
    let mut collapse_keys = Vec::new();
    for (account, message_id, tag) in [(&phone, "to-alice", "tag_A-1"), (&carol, "to-carol", "tag_B-2")] {
        send(&router, &bob, bob.message(&account.account_id, message_id, None, None)).await;
        let push = next_push(&mut sent).await;
        assert_eq!(push["token"], "one-token");
        assert_eq!(push["data"]["message_id"], message_id);
        assert_eq!(push["data"]["push_tag"], tag);
        assert!(!push.to_string().contains(&account.account_id), "the push service learns no recipient");
        collapse_keys.push(push["android"]["collapse_key"].as_str().unwrap().to_string());
    }
    // The same friend wrote to both: neither push replaces the other.
    assert_ne!(collapse_keys[0], collapse_keys[1]);
    assert!(collapse_keys.iter().all(|key| key.starts_with("taos-") && key.len() <= 64));

    // The second account leaves the phone: the first keeps its token.
    let (status, _) = call(&router, carol.request("DELETE", "/v1/accounts/me", "")).await;
    assert_eq!(status, StatusCode::OK);
    tokio::time::sleep(super::push_notification_min_interval()).await;
    send(&router, &bob, bob.message(&phone.account_id, "still", None, None)).await;
    assert_eq!(next_push(&mut sent).await["data"]["message_id"], "still");

    let long = "x".repeat(65);
    for tag in ["", "with space", "tag\"", long.as_str()] {
        let body = json!({ "platform": "fcm", "token": "one-token", "push_tag": tag }).to_string();
        let refused = call(&router, phone.request("POST", "/v1/devices/alice-phone/push-token", &body)).await;
        assert_eq!(refused, (StatusCode::BAD_REQUEST, error("push_tag must be 1 to 64 characters of [A-Za-z0-9_-]")));
        let voip = json!({
            "token": crate::crypto::sha256_hex(b"voip"), "environment": "production",
            "bundle_id": "org.example.TaoS.iOS", "push_tag": tag,
        }).to_string();
        let refused = call(&router, phone.request("POST", "/v1/devices/alice-phone/voip-token", &voip)).await;
        assert_eq!(refused.0, StatusCode::BAD_REQUEST);
    }
    std::fs::remove_dir_all(dir).unwrap();
}

/// docs/protocol.md "What a push carries", `category`: no Reply where the broker would refuse it.
#[tokio::test]
async fn a_push_offers_an_answer_only_where_the_recipient_may_write() {
    let (dir, broker, router, admin, phone, _, bob) = wipe_setup("push-category", None).await;
    let (alice, bob_id) = (phone.account_id.as_str(), bob.account_id.as_str());
    // Bob got Alice's message; may he answer her?
    assert!(broker.may_write_to(bob_id, alice));
    // Strangers, and an account that does not exist.
    assert!(!broker.may_write_to(bob_id, &admin.account_id));
    assert!(!broker.may_write_to(bob_id, "nobody"));
    // Alice blocks Bob: her messages still reach him, his answer would not reach her.
    let route = format!("/v1/blocks/{bob_id}");
    assert_eq!(call(&router, phone.request("PUT", &route, "")).await.0, StatusCode::OK);
    assert!(!broker.may_write_to(bob_id, alice));
    assert!(broker.may_write_to(alice, bob_id));
    assert_eq!(call(&router, phone.request("DELETE", &route, "")).await.0, StatusCode::OK);
    assert!(broker.may_write_to(bob_id, alice));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn the_server_admin_page_mutes_chats_in_three_languages() {
    let html = include_str!("../web/server-admin.html");
    for key in ["mutesTitle:", "muteHour:", "muteMorning:", "muteAlways:", "unmuteDone:", "muteFailed:", "'only a person mutes chats':"] {
        assert_eq!(html.matches(key).count(), 3, "{key}");
    }
}
