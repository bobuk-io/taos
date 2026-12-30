// Closing the old paths (docs/protocol.md "Request canon floor", "Envelope v1, read only"): the
// request canon floor (`TAO_REQUEST_MIN_VERSION`, `TAO_REQUEST_V1` as its alias), the per-device
// canon counters the Server Admin snapshot shows, and no v1 envelope queued for a waking device.
// Included into `http::tests`, so it shares that module's helpers (and those of
// http_security_tests.rs and http_system_tests.rs).

#[test]
fn the_request_floor_reads_its_variable_and_the_old_switch_as_an_alias() {
    use super::RequestCanon::{V1, V2, V3};
    // Unset: today's behaviour, every canon taken.
    assert_eq!(super::request_min_version_from(None, None), (V1, None));
    for (value, floor) in [("v1", V1), ("v2", V2), ("v3", V3), (" V2 ", V2), ("2", V2), ("3", V3)] {
        assert_eq!(super::request_min_version_from(Some(value), None), (floor, None), "{value}");
    }
    // TAO_REQUEST_V1=off is v2; anything else of it is v1.
    assert_eq!(super::request_min_version_from(None, Some(" OFF ")), (V2, None));
    assert_eq!(super::request_min_version_from(None, Some("on")), (V1, None));
    // The new variable wins over the alias, either way.
    assert_eq!(super::request_min_version_from(Some("v1"), Some("off")), (V1, None));
    assert_eq!(super::request_min_version_from(Some("v3"), Some("on")), (V3, None));
    // An unknown value is as if unset (the alias still counts), and says so.
    let (floor, problem) = super::request_min_version_from(Some("v4"), Some("off"));
    assert_eq!(floor, V2);
    assert!(problem.unwrap().contains("v4"));
    let (floor, problem) = super::request_min_version_from(Some("yes"), None);
    assert_eq!(floor, V1);
    assert!(problem.is_some());
    // An empty value is unset.
    assert_eq!(super::request_min_version_from(Some("  "), None), (V1, None));
}

#[test]
fn a_request_below_the_floor_is_refused_with_the_canon_it_needs() {
    use super::RequestCanon::{V1, V2, V3};
    let mut v1 = axum::http::HeaderMap::new();
    for (name, value) in [
        ("x-tao-account-id", "a"),
        ("x-tao-device-id", "d"),
        ("x-tao-nonce", "n"),
        ("x-tao-signature", "s"),
        ("x-tao-timestamp", "1"),
    ] {
        v1.insert(name, axum::http::HeaderValue::from_static(value));
    }
    let mut v2 = v1.clone();
    v2.insert(super::SIGNATURE_VERSION_HEADER, axum::http::HeaderValue::from_static("v2"));
    let refusal = |headers: &axum::http::HeaderMap, floor| super::parse_signed_headers_under(headers, floor).err();

    assert!(refusal(&v1, V1).is_none());
    assert!(refusal(&v2, V1).is_none());
    assert!(refusal(&v2, V2).is_none());
    let error = refusal(&v1, V2).expect("v1 under v2");
    assert_eq!((error.status, error.message.as_str()), (StatusCode::BAD_REQUEST, "request_v2_required"));
    for headers in [&v1, &v2] {
        let error = refusal(headers, V3).expect("below v3");
        assert_eq!((error.status, error.message.as_str()), (StatusCode::BAD_REQUEST, "request_v3_required"));
    }
    assert_eq!(super::parse_signed_headers_under(&v2, V1).unwrap().canon(), "v2");
    assert_eq!(super::parse_signed_headers_under(&v1, V1).unwrap().canon(), "v1");

    // docs/protocol.md "Request canon v3": taken under every floor, counted as v3, and it needs
    // its signer and host headers.
    let mut v3 = v1.clone();
    v3.insert(super::SIGNATURE_VERSION_HEADER, axum::http::HeaderValue::from_static("v3"));
    v3.insert(super::SIGNER_HEADER, axum::http::HeaderValue::from_static("device"));
    v3.insert(super::HOST_HEADER, axum::http::HeaderValue::from_static("https://chat.example.org"));
    for floor in [V1, V2, V3] {
        assert!(refusal(&v3, floor).is_none());
    }
    assert_eq!(super::parse_signed_headers_under(&v3, V3).unwrap().canon(), "v3");
    for missing in [super::SIGNER_HEADER, super::HOST_HEADER] {
        let mut partial = v3.clone();
        partial.remove(missing);
        assert!(refusal(&partial, V1).is_some(), "{missing}");
    }
}

/// The device entry `device_id` of the snapshot's people.
fn snapshot_device(snapshot: &Value, account_id: &str, device_id: &str) -> Value {
    snapshot["people"]
        .as_array()
        .unwrap()
        .iter()
        .find(|person| person["account_id"] == account_id)
        .and_then(|person| person["devices"].as_array().unwrap().iter().find(|device| device["device_id"] == device_id))
        .unwrap_or_else(|| panic!("{account_id}/{device_id} is not in {snapshot}"))
        .clone()
}

#[tokio::test]
async fn the_broker_counts_each_devices_request_canons_for_the_admin() {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let dir = security_dir("request-canons");
    let (_, router) = security_pair(&dir, None).await;
    let alice = HttpIdentity::new("alice-mac");
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &alice).await;
    register(&router, &bob).await;
    let read_snapshot = || async {
        let (status, snapshot) = call(&router, with_token("GET", "/v1/server-admin", SERVER_ADMIN_TOKEN, "")).await;
        assert_eq!(status, StatusCode::OK, "{snapshot}");
        snapshot
    };
    let before = read_snapshot().await;
    let count_of = |device: &Value, canon: &str| {
        device["request_canons"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["canon"] == canon)
            .map_or(0, |row| row["request_count"].as_i64().unwrap())
    };
    // Whatever registering took (the request that adds a device comes before the device is there).
    let alice_v1 = count_of(&snapshot_device(&before, &alice.account_id, "alice-mac"), "v1");
    assert_eq!(count_of(&snapshot_device(&before, &bob.account_id, "bob-phone"), "v1"), alice_v1);

    for _ in 0..3 {
        assert_eq!(call(&router, alice.request("GET", "/v1/roster", "")).await.0, StatusCode::OK);
    }
    for _ in 0..2 {
        assert_eq!(call(&router, v2_request(&bob, "GET", "/v1/roster", "", "")).await.0, StatusCode::OK);
    }
    // A refused request is not counted: it was nobody's.
    let mut forged = v2_request(&bob, "GET", "/v1/roster", "", "");
    forged.headers_mut().insert("x-tao-signature", axum::http::HeaderValue::from_static("AAAA"));
    assert_eq!(call(&router, forged).await.0, StatusCode::UNAUTHORIZED);

    let after = read_snapshot().await;
    let alice_mac = snapshot_device(&after, &alice.account_id, "alice-mac");
    assert_eq!(count_of(&alice_mac, "v1"), alice_v1 + 3, "{alice_mac}");
    assert_eq!(count_of(&alice_mac, "v2"), 0);
    assert_eq!(alice_mac["request_canon"], "v1");
    let bob_phone = snapshot_device(&after, &bob.account_id, "bob-phone");
    assert_eq!(count_of(&bob_phone, "v2"), 2, "{bob_phone}");
    assert_eq!(bob_phone["request_canon"], "v2", "the canon of its latest request");
    assert!(bob_phone["request_canons"][0]["last_at"].as_i64().unwrap() > 0);

    // The totals: every canon, its requests, the devices that used it and those of the last week.
    let requests = &after["requests"];
    assert_eq!(requests["min_version"], "v1", "{requests}");
    assert_eq!(requests["recent_days"], 7);
    let total = |canon: &str| {
        requests["canons"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["canon"] == canon)
            .cloned()
            .unwrap_or_else(|| panic!("no {canon} in {requests}"))
    };
    let v2 = total("v2");
    assert_eq!(v2["request_count"], 2);
    assert_eq!(v2["device_count"], 1);
    assert_eq!(v2["recent_device_count"], 1);
    let v1 = total("v1");
    assert_eq!(v1["request_count"], 2 * alice_v1 + 3, "{v1}");
    assert_eq!(v1["device_count"], if alice_v1 == 0 { 1 } else { 2 });
    assert!(v1["last_at"].as_i64().unwrap() >= v1["first_at"].as_i64().unwrap());
    // The variable is in the configuration, with the floor in effect.
    let row = after["config"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["name"] == "TAO_REQUEST_MIN_VERSION")
        .cloned()
        .expect("TAO_REQUEST_MIN_VERSION row");
    assert_eq!(row["group"], "access");
    assert_eq!(row["value"], "v1");

    // A removed device takes its counters with it.
    let db = dir.join("broker.sqlite3");
    assert!(count(&db, "SELECT COUNT(*) FROM request_canons WHERE device_id = 'bob-phone'", &[]) > 0);
    // As the broker removes a device (server_admin/delete_device.sql, with foreign keys on).
    rusqlite::Connection::open(&db)
        .unwrap()
        .execute_batch(
            "PRAGMA foreign_keys = ON;
             DELETE FROM device_deliveries WHERE device_id = 'bob-phone';
             DELETE FROM request_nonces WHERE device_id = 'bob-phone';
             DELETE FROM devices WHERE device_id = 'bob-phone';",
        )
        .unwrap();
    assert_eq!(count(&db, "SELECT COUNT(*) FROM request_canons WHERE device_id = 'bob-phone'", &[]), 0);
    std::fs::remove_dir_all(dir).unwrap();
}

/// A v1 envelope for `recipient` as the broker stored it before the flag day (`envelope_version`
/// NULL), accepted now: only the queueing is looked at here.
fn store_v1_row(dir: &std::path::Path, sender: &HttpIdentity, recipient: &HttpIdentity, message_id: &str) {
    let db = rusqlite::Connection::open(dir.join("broker.sqlite3")).unwrap();
    db.execute(
        "INSERT INTO encrypted_messages (message_id, sender_account_id, sender_device_id,
             recipient_account_id, sent_at, server_sequence, nonce, ciphertext, envelope_signature,
             accepted_at)
         VALUES (?1, ?2, ?3, ?4, 1793000001000,
                 (SELECT COALESCE(MAX(server_sequence), 0) + 1 FROM encrypted_messages),
                 'nonce', 'ciphertext', 'signature', ?5)",
        rusqlite::params![
            message_id,
            sender.account_id,
            sender.device_id,
            recipient.account_id,
            crate::clock::unix_millis() + 1_000,
        ],
    )
    .unwrap();
}

/// docs/protocol.md "Envelope v1, read only": a device that wakes up is queued what it missed,
/// but never a v1 envelope; history still hands that one out.
#[tokio::test]
async fn a_waking_device_is_not_queued_a_v1_envelope() {
    let dir = security_dir("wake-v1");
    let (broker, router) = security_pair(&dir, None).await;
    let alice = HttpIdentity::new("alice-mac");
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &alice).await;
    register(&router, &bob).await;
    accept_each_other(&router, &alice, &bob).await;
    let slept = broker.sleep_idle_devices(-1, &std::collections::HashSet::new()).expect("sleep");
    assert!(slept.contains(&(bob.account_id.clone(), "bob-phone".to_string())), "{slept:?}");
    send(&router, &alice, alice.message(&bob.account_id, "v2-while-asleep", None, None)).await;
    store_v1_row(&dir, &alice, &bob, "v1-while-asleep");

    let (status, inbox) = call(&router, bob.request("GET", "/v1/inbox/bob-phone", "")).await;
    assert_eq!(status, StatusCode::OK, "{inbox}");
    let queued: Vec<&str> = inbox["messages"]
        .as_array()
        .unwrap()
        .iter()
        .map(|item| item["envelope"]["message_id"].as_str().unwrap())
        .collect();
    assert_eq!(queued, vec!["v2-while-asleep"]);
    let (status, history) = call(&router, bob.request("GET", "/v1/history/bob-phone", "")).await;
    assert_eq!(status, StatusCode::OK, "{history}");
    assert!(
        history["messages"].as_array().unwrap().iter().any(|m| m["message_id"] == "v1-while-asleep"),
        "{history}"
    );
    std::fs::remove_dir_all(dir).unwrap();
}
