// docs/protocol.md "Signing out" (schema 49) over HTTP: a device takes itself off its account, for
// good and at once, and no other device by it. Included into `http::tests`, so it shares that module's
// helpers (and those of http_device_keys_tests.rs, http_security_tests.rs and http_rotation_tests.rs).

/// Binds `device`, registered from before, to a request key of its own, as an updated client does.
async fn claim(router: &Router, device: &HttpIdentity) -> Ed25519KeyPair {
    let key = fresh_pair();
    let body = json!({ "device_key": certificate_v2(device, &device.device_id, &key, &package_key(), 0) });
    let route = format!("/v1/devices/{}/key", device.device_id);
    let (status, answer) = call(router, v3_request(device, None, "PUT", &route, &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{answer}");
    key
}

fn sign_out_request(device: &HttpIdentity, key: &Ed25519KeyPair, body: &str) -> Request<Body> {
    v3_request(device, Some(key), "POST", &format!("/v1/devices/{}/sign-out", device.device_id), body)
}

fn signed_out(device: &HttpIdentity) -> (StatusCode, Value) {
    (StatusCode::OK, json!({ "device_id": device.device_id, "signed_out": true }))
}

fn refused_for_good() -> (StatusCode, Value) {
    (StatusCode::FORBIDDEN, json!({ "error": "device_signed_out" }))
}

fn rows_of(dir: &std::path::Path, table: &str, device: &HttpIdentity) -> i64 {
    let sql = format!("SELECT COUNT(*) FROM {table} WHERE account_id = ?1 AND device_id = ?2");
    count(&dir.join("broker.sqlite3"), &sql, &[&device.account_id, &device.device_id])
}

#[tokio::test]
async fn a_device_that_signs_out_takes_everything_of_its_own_and_nothing_of_the_others() {
    let (dir, _, router, _, phone, mac, bob) = wipe_setup("sign-out", None).await;
    assert!(server_info_capabilities(&router).await.contains(&json!("device-sign-out")));
    for device in [&phone, &mac] {
        fcm_token_with(&router, device, &format!("fcm-{}", device.device_id), json!({})).await;
        let voip = json!({
            "token": crate::crypto::sha256_hex(device.device_id.as_bytes()), "environment": "production",
            "bundle_id": "org.example.TaoS.iOS",
        });
        let route = format!("/v1/devices/{}/voip-token", device.device_id);
        assert_eq!(call(&router, device.request("POST", &route, &voip.to_string())).await.0, StatusCode::OK);
        open_transfer(&router, device).await;
    }
    send(&router, &bob, bob.message(&phone.account_id, "waits-for-both", None, None)).await;
    let address = serve(&router).await;
    let phone_socket = open_live_socket(&router, address, &phone).await;
    let mac_socket = open_live_socket(&router, address, &mac).await;
    let (_, ticket) = call(&router, phone.request("POST", "/v1/live-tickets", "")).await;
    let ticket = ticket["ticket"].as_str().unwrap().to_string();
    let tables = [
        "devices", "device_push_tokens", "device_voip_tokens", "account_transfers", "device_deliveries",
        "request_nonces", "request_canons",
    ];
    for table in tables {
        assert!(rows_of(&dir, table, &phone) > 0, "{table}");
    }

    let key = claim(&router, &phone).await;
    assert_eq!(call(&router, sign_out_request(&phone, &key, "{}")).await, signed_out(&phone));

    assert_eq!(next_frame_header(phone_socket).await[0], 0x88, "a close frame");
    for table in tables {
        assert_eq!(rows_of(&dir, table, &phone), 0, "{table}");
        assert!(rows_of(&dir, table, &mac) > 0, "{table} of the other device");
    }
    // The ticket made before opens nothing.
    let status = tokio::task::spawn_blocking(move || {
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
    assert_eq!(status, "HTTP/1.1 404");

    // The other device: its waiting message, its socket, its place in the list; the keys are due.
    let (_, inbox) = call(&router, mac.request("GET", "/v1/inbox/alice-mac", "")).await;
    assert_eq!(inbox["messages"][0]["envelope"]["message_id"], "waits-for-both", "{inbox}");
    assert_eq!(inbox["key_rotation_due"], true);
    let (_, devices) = call(&router, mac.request("GET", "/v1/devices", "")).await;
    let ids: Vec<_> = devices["devices"].as_array().unwrap().iter().map(|device| device["device_id"].clone()).collect();
    assert_eq!((ids, devices["wiped"].clone()), (vec![json!("alice-mac")], json!([])));
    send(&router, &bob, bob.message(&phone.account_id, "after", None, None)).await;
    assert!(next_json_frame(mac_socket).await.to_string().contains("after"));
    assert_eq!(rows_of(&dir, "device_deliveries", &phone), 0);
    // It hears who left, and until it reissues the keys nobody joins, whoever copied them.
    let system = system_messages_of(&router, &mac, "").await;
    let told = system["messages"].as_array().unwrap().last().unwrap().clone();
    assert_eq!(
        (told["code"].clone(), told["severity"].clone(), told["params"].clone()),
        (json!("device.signed_out"), json!("security"), json!({ "device_id": "alice-phone", "label": "device" })),
    );
    assert_eq!(told["text"], "device signed out of your account.");
    let (status, body) = join_bound(&router, &phone.on_device("alice-thief"), &fresh_pair(), 0).await;
    assert_eq!((status, body), (StatusCode::CONFLICT, json!({ "error": "key_rotation_due" })));
    // There is no such device to erase or to remove any more.
    assert_eq!(call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await.0, StatusCode::NOT_FOUND);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn no_device_signs_out_another() {
    let (dir, _, router, _, phone, mac, _) = wipe_setup("sign-out-self", None).await;
    let needs_own_key = (StatusCode::UNAUTHORIZED, json!({ "error": "device_key_required" }));
    // The phone has no key of its own yet: the account's, which the Mac has too, is not enough.
    let route = "/v1/devices/alice-phone/sign-out";
    assert_eq!(call(&router, phone.request("POST", route, "{}")).await, needs_own_key);
    assert_eq!(call(&router, v3_request(&phone, None, "POST", route, "{}")).await, needs_own_key);
    let phone_key = claim(&router, &phone).await;
    let mac_key = claim(&router, &mac).await;
    assert_eq!(call(&router, v3_request(&phone, None, "POST", route, "{}")).await, needs_own_key);
    // The Mac, as itself and in the phone's name.
    assert_eq!(
        call(&router, v3_request(&mac, Some(&mac_key), "POST", route, "{}")).await,
        (StatusCode::BAD_REQUEST, json!({ "error": "a device signs out only itself" }))
    );
    assert_eq!(call(&router, v3_request(&phone, Some(&mac_key), "POST", route, "{}")).await.0, StatusCode::UNAUTHORIZED);
    for (body, error) in [
        (r#"{"last_device":"yes"}"#, Some("last_device must be true or false")),
        (r#"{"last_device":null}"#, Some("last_device must be true or false")),
        ("[]", None),
        ("{", None),
    ] {
        let (status, answer) = call(&router, sign_out_request(&phone, &phone_key, body)).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{body}: {answer}");
        if let Some(error) = error {
            assert_eq!(answer, json!({ "error": error }));
        }
    }
    for (device, key) in [(&phone, &phone_key), (&mac, &mac_key)] {
        assert_eq!(call(&router, v3_request(device, Some(key), "GET", "/v1/roster", "")).await.0, StatusCode::OK);
    }
    assert_eq!(count(&dir.join("broker.sqlite3"), "SELECT COUNT(*) FROM device_sign_outs", &[]), 0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn the_only_device_signs_out_when_it_says_so_and_the_account_waits_for_its_keys() {
    let (dir, _, router, _, _, _, bob) = wipe_setup("sign-out-last", None).await;
    let carol = HttpIdentity::new("carol-phone");
    register_named(&router, &carol, "Carol").await;
    accept_each_other(&router, &carol, &bob).await;
    send(&router, &bob, bob.message(&carol.account_id, "before", None, None)).await;
    let key = claim(&router, &carol).await;
    for body in ["", "{}", r#"{"last_device":false}"#] {
        assert_eq!(
            call(&router, sign_out_request(&carol, &key, body)).await,
            (StatusCode::CONFLICT, json!({ "error": "last_device" }))
        );
    }
    let (_, inbox) = call(&router, v3_request(&carol, Some(&key), "GET", "/v1/inbox/carol-phone", "")).await;
    assert_eq!(inbox["messages"][0]["envelope"]["message_id"], "before", "nothing changed");
    let says = r#"{"last_device":true}"#;
    assert_eq!(call(&router, sign_out_request(&carol, &key, says)).await, signed_out(&carol));

    // The account is there; what is sent to it waits for nobody.
    let sent = send(&router, &bob, bob.message(&carol.account_id, "nobody-home", None, None)).await;
    assert_eq!(sent["delivered_device_ids"], json!([]));
    // Its id is spent, for whoever holds the account's keys too; under a new one they join as ever.
    assert_eq!(join_bound(&router, &carol, &fresh_pair(), 0).await, refused_for_good());
    let back = carol.on_device("carol-new-phone");
    let back_key = fresh_pair();
    assert_eq!(join_bound(&router, &back, &back_key, 0).await.0, StatusCode::OK);
    let read = |uri: &'static str| call(&router, v3_request(&back, Some(&back_key), "GET", uri, ""));
    let (_, inbox) = read("/v1/inbox/carol-new-phone").await;
    assert_eq!(inbox["messages"], json!([]), "undelivered messages are not queued again");
    let (_, history) = read("/v1/history/carol-new-phone").await;
    assert_eq!(history["messages"].as_array().unwrap().len(), 2, "{history}");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_repeated_or_replayed_sign_out_changes_nothing() {
    let (dir, _, router, _, phone, mac, _) = wipe_setup("sign-out-again", None).await;
    let key = claim(&router, &phone).await;
    let request = sign_out_request(&phone, &key, "{}");
    let mut copy = Request::builder().method("POST").uri(request.uri().clone());
    for (name, value) in request.headers() {
        copy = copy.header(name, value);
    }
    let copy = copy.body(Body::from("{}")).unwrap();
    assert_eq!(call(&router, request).await, signed_out(&phone));
    assert_eq!(call(&router, copy).await, signed_out(&phone));
    assert_eq!(call(&router, sign_out_request(&phone, &key, "{}")).await, signed_out(&phone));

    // Everything else in its name is refused, whichever key signs it.
    for (method, uri) in [
        ("GET", "/v1/inbox/alice-phone"),
        ("GET", "/v1/devices/alice-phone/key-package"),
        ("PUT", "/v1/devices/alice-phone/key"),
        ("POST", "/v1/devices/alice-phone/wiped"),
        ("POST", "/v1/devices"),
        ("DELETE", "/v1/accounts/me"),
    ] {
        assert_eq!(call(&router, v3_request(&phone, Some(&key), method, uri, "{}")).await, refused_for_good(), "{uri}");
        assert_eq!(call(&router, v3_request(&phone, None, method, uri, "{}")).await, refused_for_good(), "{uri}");
    }
    let sign_out = "/v1/devices/alice-phone/sign-out";
    assert_eq!(call(&router, phone.request("POST", sign_out, "{}")).await, refused_for_good());
    // Only for a request that is signed at all.
    assert_eq!(call(&router, sign_out_request(&phone, &fresh_pair(), "{}")).await.0, StatusCode::UNAUTHORIZED);

    // The account reissued its keys and was frozen since: the lost answer is still there to have.
    let gen1 = rekeyed(&phone.account_id, "alice-mac");
    let rotation = rotation_body(&phone.account_id, 1, &mac, &gen1, crate::clock::unix_millis(), json!([]));
    let (status, body) = call(&router, mac.request("POST", "/v1/accounts/me/keys/rotate", &rotation)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(call(&router, sign_out_request(&phone, &key, "{}")).await, signed_out(&phone));
    assert_eq!(call(&router, phone.request("GET", "/v1/roster", "")).await, refused_for_good());
    freeze(&router, &phone.account_id).await;
    assert_eq!(call(&router, sign_out_request(&phone, &key, "{}")).await, signed_out(&phone));

    let db = dir.join("broker.sqlite3");
    assert_eq!(count(&db, "SELECT COUNT(*) FROM device_sign_outs", &[]), 1);
    assert_eq!(count(&db, "SELECT COUNT(*) FROM system_messages WHERE code = 'device.signed_out'", &[]), 1);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_wipe_and_a_freeze_go_before_a_sign_out_and_a_configured_account_keeps_its_only_device() {
    let (dir, _, router, admin, phone, mac, bob) = wipe_setup("sign-out-refused", None).await;
    let phone_key = claim(&router, &phone).await;
    assert_eq!(call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await.0, StatusCode::OK);
    assert_eq!(call(&router, sign_out_request(&phone, &phone_key, "{}")).await, (StatusCode::FORBIDDEN, wiped_error("account")));
    // The Mac is the only one left: a device ordered to erase itself does not count.
    let mac_key = claim(&router, &mac).await;
    assert_eq!(call(&router, sign_out_request(&mac, &mac_key, "{}")).await.1, json!({ "error": "last_device" }));

    let bob_key = claim(&router, &bob).await;
    let says = r#"{"last_device":true}"#;
    freeze(&router, &bob.account_id).await;
    let (status, body) = call(&router, sign_out_request(&bob, &bob_key, says)).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::FORBIDDEN, json!("account_frozen")));
    unfreeze(&router, &bob.account_id).await;
    assert_eq!(call(&router, sign_out_request(&bob, &bob_key, says)).await, signed_out(&bob));

    let admin_key = claim(&router, &admin).await;
    assert_eq!(
        call(&router, sign_out_request(&admin, &admin_key, says)).await,
        (StatusCode::BAD_REQUEST, json!({
            "error": "this account is the server admin (TAO_ADMIN_ACCOUNT_ID) and this is its only device"
        }))
    );
    let other = admin.on_device("admin-phone");
    assert_eq!(join_bound(&router, &other, &fresh_pair(), 0).await.0, StatusCode::OK);
    assert_eq!(call(&router, sign_out_request(&admin, &admin_key, "{}")).await, signed_out(&admin));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn signing_out_ends_the_calls_the_device_placed() {
    let router = calls_router(std::sync::Arc::new(Broker::new()));
    let (alice, bob, _) = call_pair(&router).await;
    let (status, started) = place_call(&router, &alice, &bob.account_id, None).await;
    assert_eq!(status, StatusCode::OK, "{started}");
    let ringing = |calls: Value| calls["calls"].as_array().unwrap().iter().filter(|call| call["state"] == "ringing").count();
    assert_eq!(ringing(call(&router, bob.request("GET", "/v1/calls", "")).await.1), 1);
    let key = claim(&router, &alice).await;
    assert_eq!(call(&router, sign_out_request(&alice, &key, r#"{"last_device":true}"#)).await, signed_out(&alice));
    assert_eq!(ringing(call(&router, bob.request("GET", "/v1/calls", "")).await.1), 0);
}

#[test]
fn a_database_at_48_gains_the_sign_outs_table() {
    let dir = device_keys_dir("migration49");
    let path = dir.join("broker.sqlite3");
    drop(Broker::new_persistent(&path).unwrap());
    rusqlite::Connection::open(&path)
        .unwrap()
        .execute_batch("DROP TABLE device_sign_outs; PRAGMA user_version = 48;")
        .unwrap();
    for _ in 0..2 {
        drop(Broker::new_persistent(&path).unwrap());
        assert_eq!(count(&path, "PRAGMA user_version", &[]), 49);
        assert_eq!(count(&path, "SELECT COUNT(*) FROM device_sign_outs", &[]), 0);
    }
    std::fs::remove_dir_all(dir).unwrap();
}
