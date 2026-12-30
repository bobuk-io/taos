// Devices the server admin exempts from the app lock (schema 40): docs/protocol.md "App lock
// interval" (the per-device exemption) and "Server Admin" (`device.app_lock`). Included into
// `http::tests`, so it shares that module's helpers (and those of http_security_tests.rs and
// http_system_tests.rs).

async fn devices_of(router: &Router, device: &HttpIdentity) -> Vec<Value> {
    let (status, body) = call(router, device.request("GET", "/v1/devices", "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body["devices"].as_array().unwrap().clone()
}

/// `app_lock_exempt` of `device_id` in the account's own device list.
async fn exempt_in_list(router: &Router, signer: &HttpIdentity, device_id: &str) -> Value {
    devices_of(router, signer)
        .await
        .into_iter()
        .find(|device| device["device_id"] == device_id)
        .unwrap_or_else(|| panic!("{device_id} is not listed"))["app_lock_exempt"]
        .clone()
}

fn app_lock_command(account_id: &str, device_id: &str, exempt: Value) -> Value {
    json!({ "type": "device.app_lock", "account_id": account_id, "device_id": device_id, "exempt": exempt })
}

#[tokio::test]
async fn the_admin_exempts_a_device_from_the_app_lock_and_the_account_hears_of_it() {
    let (dir, _, router, admin, phone, mac, bob) = wipe_setup("app-lock-exempt", None).await;
    assert!(server_info_capabilities(&router).await.contains(&json!("app-lock-exempt")));
    // Nobody is exempt to begin with, and every entry says so.
    for device in devices_of(&router, &phone).await {
        assert_eq!(device["app_lock_exempt"], json!(false), "{device}");
    }
    let app = server_admin_app(&router, &admin).await;
    let instance = app["instance_id"].as_str().unwrap().to_string();

    // Only the admin: Alice cannot send the command to the admin's app, nor to an app of her own.
    let (status, _) = admin_event(&router, &phone, &instance, "x1",
        app_lock_command(&phone.account_id, "alice-mac", json!(true))).await;
    assert_ne!(status, StatusCode::OK);
    assert_eq!(exempt_in_list(&router, &phone, "alice-mac").await, json!(false));

    let (status, body) = admin_event(&router, &admin, &instance, "l1",
        app_lock_command(&phone.account_id, "alice-mac", json!(true))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    // The flag is on Alice's Mac alone: not on her phone, not on Bob's.
    assert_eq!(exempt_in_list(&router, &phone, "alice-mac").await, json!(true));
    assert_eq!(exempt_in_list(&router, &mac, "alice-mac").await, json!(true));
    assert_eq!(exempt_in_list(&router, &phone, "alice-phone").await, json!(false));
    assert_eq!(exempt_in_list(&router, &bob, "bob-phone").await, json!(false));
    // The Server Admin snapshot shows it.
    let snapshot = admin_state(&router, &admin, &instance).await;
    let alice = snapshot["people"].as_array().unwrap().iter().find(|p| p["account_id"] == phone.account_id).unwrap();
    let flags: Vec<(String, bool)> = alice["devices"].as_array().unwrap().iter()
        .map(|d| (d["device_id"].as_str().unwrap().to_string(), d["app_lock_exempt"].as_bool().unwrap()))
        .collect();
    assert!(flags.contains(&("alice-mac".to_string(), true)), "{flags:?}");
    assert!(flags.contains(&("alice-phone".to_string(), false)), "{flags:?}");

    // The account hears of it, naming the device.
    let body = system_messages_of(&router, &phone, "").await;
    assert_eq!(codes(&body), ["device.added", "device.app_lock_off"]);
    let message = &body["messages"][1];
    assert_eq!(message["severity"], "security");
    assert_eq!(message["params"], json!({ "device_id": "alice-mac", "label": "Alice's Mac", "by": "admin" }));
    assert_eq!(message["text"], "The server admin turned off the app lock on Alice's Mac.");
    // Saying it again changes nothing and is no news.
    let (status, _) = admin_event(&router, &admin, &instance, "l2",
        app_lock_command(&phone.account_id, "alice-mac", json!(true))).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(codes(&system_messages_of(&router, &phone, "").await).len(), 2);

    // Back on.
    let (status, _) = admin_event(&router, &admin, &instance, "l3",
        app_lock_command(&phone.account_id, "alice-mac", json!(false))).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(exempt_in_list(&router, &phone, "alice-mac").await, json!(false));
    let body = system_messages_of(&router, &phone, "").await;
    assert_eq!(codes(&body), ["device.added", "device.app_lock_off", "device.app_lock_on"]);
    assert_eq!(body["messages"][2]["severity"], "info");
    assert_eq!(body["messages"][2]["text"], "The server admin turned the app lock back on for Alice's Mac.");

    // Refusals: not a boolean, an unknown device or account, a missing device id.
    let refused = [
        ("r1", app_lock_command(&phone.account_id, "alice-mac", json!("yes")), StatusCode::BAD_REQUEST),
        ("r2", json!({ "type": "device.app_lock", "account_id": phone.account_id, "device_id": "alice-mac" }), StatusCode::BAD_REQUEST),
        ("r3", app_lock_command(&phone.account_id, "nowhere", json!(true)), StatusCode::NOT_FOUND),
        ("r4", app_lock_command("nobody", "alice-mac", json!(true)), StatusCode::NOT_FOUND),
        ("r5", json!({ "type": "device.app_lock", "account_id": phone.account_id, "exempt": true }), StatusCode::BAD_REQUEST),
    ];
    for (event_id, command, expected) in refused {
        let (status, body) = admin_event(&router, &admin, &instance, event_id, command).await;
        assert_eq!(status, expected, "{event_id}: {body}");
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_wiped_or_removed_device_loses_its_exemption() {
    let (dir, _, router, admin, phone, _mac, _bob) = wipe_setup("app-lock-exempt-wipe", None).await;
    let pad = add_named_device(&router, &phone, "alice-pad", "Alice's iPad").await;
    let app = server_admin_app(&router, &admin).await;
    let instance = app["instance_id"].as_str().unwrap().to_string();
    for (event_id, device_id) in [("e1", "alice-mac"), ("e2", "alice-pad")] {
        let (status, body) = admin_event(&router, &admin, &instance, event_id,
            app_lock_command(&phone.account_id, device_id, json!(true))).await;
        assert_eq!(status, StatusCode::OK, "{body}");
    }
    assert_eq!(exempt_in_list(&router, &phone, "alice-mac").await, json!(true));

    // Erasing: the device stays listed until it says it has, but no longer exempt — and while the
    // order waits, the admin cannot exempt it again.
    let (status, body) = admin_event(&router, &admin, &instance, "w1",
        json!({ "type": "device.wipe", "account_id": phone.account_id, "device_id": "alice-mac" })).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(exempt_in_list(&router, &phone, "alice-mac").await, json!(false));
    let (status, _) = admin_event(&router, &admin, &instance, "e3",
        app_lock_command(&phone.account_id, "alice-mac", json!(true))).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    assert_eq!(exempt_in_list(&router, &phone, "alice-mac").await, json!(false));

    // Removing: the row goes, and with it the flag.
    let (status, body) = admin_event(&router, &admin, &instance, "d1",
        json!({ "type": "device.remove", "account_id": phone.account_id, "device_id": "alice-pad" })).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert!(devices_of(&router, &phone).await.iter().all(|device| device["device_id"] != "alice-pad"));
    let kept: i64 = rusqlite::Connection::open(dir.join("broker.sqlite3"))
        .unwrap()
        .query_row("SELECT COUNT(*) FROM devices WHERE app_lock_exempt = 1", [], |row| row.get(0))
        .unwrap();
    assert_eq!(kept, 0);
    drop(pad);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn only_a_persons_device_can_be_exempt() {
    let (dir, _, router, admin, _phone, _mac, _bob) = wipe_setup("app-lock-exempt-bot", None).await;
    let robo = HttpIdentity::new("robo");
    register_named(&router, &robo, "Robo").await;
    let declare_bot = json!({ "kind": "bot" }).to_string();
    assert_eq!(call(&router, robo.request("PUT", "/v1/accounts/me/profile", &declare_bot)).await.0, StatusCode::OK);
    let app = server_admin_app(&router, &admin).await;
    let instance = app["instance_id"].as_str().unwrap().to_string();
    let (status, body) = admin_event(&router, &admin, &instance, "b1",
        app_lock_command(&robo.account_id, &robo.device_id, json!(true))).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
    std::fs::remove_dir_all(dir).unwrap();
}
