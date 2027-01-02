// docs/protocol.md "Registration": devices not used for TAO_DEVICE_FORGET_DAYS are forgotten, and come
// back by themselves. Included into `http::tests`, so it shares that module's helpers (and those of
// http_sign_out_tests.rs, http_device_keys_tests.rs and http_security_tests.rs).

const FORGET_AFTER: i64 = 60 * 24 * 3600;

/// Makes the device one that was last seen `days` ago and sleeps since a week after that.
fn unused_for(dir: &std::path::Path, device: &HttpIdentity, days: i64) {
    let seen = crate::clock::unix_millis() - days * 24 * 3600 * 1000;
    let changed = rusqlite::Connection::open(dir.join("broker.sqlite3"))
        .unwrap()
        .execute(
            "UPDATE devices SET created_at = ?3, last_seen_at = ?3, dormant_since = ?3 + 604800000
             WHERE account_id = ?1 AND device_id = ?2",
            rusqlite::params![device.account_id, device.device_id, seen],
        )
        .unwrap();
    assert_eq!(changed, 1);
}

fn key_of(device: &HttpIdentity) -> (String, String) {
    (device.account_id.clone(), device.device_id.clone())
}

#[tokio::test]
async fn a_device_unused_for_long_is_forgotten_and_comes_back_when_it_is_opened() {
    let (dir, broker, router, _, phone, mac, _) = wipe_setup("forget", None).await;
    fcm_token_with(&router, &phone, "fcm-phone", json!({})).await;
    let key = claim(&router, &phone).await;
    let none = std::collections::HashSet::new();

    // Not long enough, and then long enough but holding a live socket: it stays.
    unused_for(&dir, &phone, 59);
    assert!(broker.forget_idle_devices(FORGET_AFTER, &none).unwrap().is_empty());
    unused_for(&dir, &phone, 61);
    assert!(broker.forget_idle_devices(FORGET_AFTER, &std::collections::HashSet::from([key_of(&phone)])).unwrap().is_empty());

    assert_eq!(broker.forget_idle_devices(FORGET_AFTER, &none).unwrap(), vec![key_of(&phone)]);
    for table in ["devices", "device_push_tokens", "device_deliveries", "request_nonces"] {
        assert_eq!(rows_of(&dir, table, &phone), 0, "{table}");
    }
    assert!(broker.forget_idle_devices(FORGET_AFTER, &none).unwrap().is_empty());
    // The other device hears it once, quietly; the account's keys are not due.
    let (_, devices) = call(&router, mac.request("GET", "/v1/devices", "")).await;
    assert_eq!(devices["devices"].as_array().unwrap().len(), 1, "{devices}");
    assert_ne!(devices["key_rotation_due"], json!(true));
    let told = system_messages_of(&router, &mac, "").await["messages"].as_array().unwrap().last().unwrap().clone();
    assert_eq!(
        (told["code"].clone(), told["severity"].clone(), told["params"].clone()),
        (json!("devices.forgotten"), json!("info"), json!({ "count": 1, "devices": "device" })),
    );

    // Opened again, its app still believes its request key is bound: it is told that it is not, and
    // registers the same id with the same key, signed by the account.
    let certificate = certificate_v2(&phone, "alice-phone", &key, &package_key(), 0);
    let body = json!({ "device_id": "alice-phone", "label": "device", "device_key": certificate }).to_string();
    assert_eq!(
        call(&router, v3_request(&phone, Some(&key), "POST", "/v1/devices", &body)).await,
        (StatusCode::UNAUTHORIZED, json!({ "error": "device_key_unknown" }))
    );
    let (status, answer) = call(&router, v3_request(&phone, None, "POST", "/v1/devices", &body)).await;
    assert_eq!(status, StatusCode::OK, "{answer}");
    let (status, inbox) = call(&router, v3_request(&phone, Some(&key), "GET", "/v1/inbox/alice-phone", "")).await;
    assert_eq!(status, StatusCode::OK, "{inbox}");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn an_account_nobody_uses_keeps_its_devices() {
    let (dir, broker, _, _, phone, mac, bob) = wipe_setup("forget-not", None).await;
    let none = std::collections::HashSet::new();
    for device in [&phone, &mac, &bob] {
        unused_for(&dir, device, 400);
    }
    assert!(broker.forget_idle_devices(FORGET_AFTER, &none).unwrap().is_empty());
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_device_that_never_erased_itself_is_forgotten_but_its_order_stays() {
    let (dir, broker, router, _, phone, mac, _) = wipe_setup("forget-wiped", None).await;
    let none = std::collections::HashSet::new();
    fcm_token_with(&router, &phone, "fcm-phone", json!({})).await;
    let key = claim(&router, &phone).await;
    let (status, body) = call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert!(broker.forget_idle_devices(FORGET_AFTER, &none).unwrap().is_empty(), "seen today");
    unused_for(&dir, &phone, 61);
    assert!(broker.forget_idle_devices(FORGET_AFTER, &none).unwrap().is_empty(), "a push may still reach it");

    // Thirty days on, the broker stops sending the signal and drops the token.
    let later = crate::clock::unix_millis() + 31 * 24 * 3600 * 1000;
    assert_eq!(broker.due_wipe_signals(later).unwrap().1, 1);
    assert_eq!(broker.forget_idle_devices(FORGET_AFTER, &none).unwrap(), vec![key_of(&phone)]);
    let (_, devices) = call(&router, mac.request("GET", "/v1/devices", "")).await;
    let ids: Vec<_> = devices["devices"].as_array().unwrap().iter().map(|device| device["device_id"].clone()).collect();
    assert_eq!((ids, devices["wiped"].clone()), (vec![json!("alice-mac")], json!([])));
    let told = system_messages_of(&router, &mac, "").await;
    assert!(told["messages"].as_array().unwrap().iter().all(|message| message["code"] != "devices.forgotten"), "{told}");

    // It connects after all: its own key is not known any more, so the account's key signs, and it
    // hears the order, cannot register again, and says when it has erased itself.
    let inbox = |key| v3_request(&phone, key, "GET", "/v1/inbox/alice-phone", "");
    assert_eq!(call(&router, inbox(Some(&key))).await, (StatusCode::UNAUTHORIZED, json!({ "error": "device_key_unknown" })));
    let registration = json!({ "device_id": "alice-phone", "label": "device" }).to_string();
    for request in [inbox(None), v3_request(&phone, None, "POST", "/v1/devices", &registration)] {
        let (status, body) = call(&router, request).await;
        assert_eq!((status, body["error"].clone()), (StatusCode::FORBIDDEN, json!("device_wiped")), "{body}");
    }
    let (status, body) = call(&router, v3_request(&phone, None, "POST", "/v1/devices/alice-phone/wiped", "{}")).await;
    assert_eq!((status, body), (StatusCode::OK, json!({ "device_id": "alice-phone", "wiped": true })));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn an_external_bot_keeps_its_sleeping_devices() {
    let (dir, broker, router, _, phone, mac, _) = wipe_setup("forget-bot", None).await;
    let declare_bot = json!({ "kind": "bot" }).to_string();
    let (status, body) = call(&router, mac.request("PUT", "/v1/accounts/me/profile", &declare_bot)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let bot_rows: i64 = rusqlite::Connection::open(dir.join("broker.sqlite3"))
        .unwrap()
        .query_row("SELECT COUNT(*) FROM bots WHERE account_id = ?1", [&phone.account_id], |row| row.get(0))
        .unwrap();
    assert_eq!(bot_rows, 0);

    unused_for(&dir, &phone, 61);
    let none = std::collections::HashSet::new();
    assert!(broker.forget_idle_devices(FORGET_AFTER, &none).unwrap().is_empty());
    assert_eq!(rows_of(&dir, "devices", &phone), 1);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn the_days_until_a_device_is_forgotten() {
    for (value, days) in [(None, 60), (Some(" 90 "), 90), (Some("0"), 0), (Some("-1"), 60), (Some("soon"), 60), (Some("99999999999"), 60)] {
        assert_eq!(super::forget_days(value), days, "{value:?}");
    }
}
