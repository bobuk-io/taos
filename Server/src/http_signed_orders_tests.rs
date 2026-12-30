// docs/protocol.md "Signed orders (schema 43)": wipe orders and deletion statements the broker stores
// and hands out with their signer, the admin's list of what waits for its signature, and the chain a
// `401 key_rotated` carries. Included into `http::tests`, so it shares that module's helpers.

/// A wipe order of `device_id` of `account_id`, signed by `signer`.
fn signed_wipe_order(signer: &HttpIdentity, account_id: &str, device_id: &str, by: &str, ordered_at: i64) -> Value {
    let canon = format!(
        "tao-silence:device-wipe:v1\naccount-id:{account_id}\ndevice-id:{device_id}\nordered-by:{by}\nsigner-account-id:{}\nordered-at:{ordered_at}",
        signer.account_id
    );
    json!({ "account_id": account_id, "device_id": device_id, "ordered_by": by,
            "signer_account_id": signer.account_id, "ordered_at": ordered_at, "signature": signer.sign(&canon) })
}

/// A deletion statement of `account_id`, signed by `signer`.
fn signed_statement(signer: &HttpIdentity, account_id: &str, by: &str, issued_at: i64) -> Value {
    let canon = format!(
        "tao-silence:account-delete:v1\naccount-id:{account_id}\ndeleted-by:{by}\nsigner-account-id:{}\nissued-at:{issued_at}",
        signer.account_id
    );
    json!({ "account_id": account_id, "deleted_by": by, "signer_account_id": signer.account_id,
            "issued_at": issued_at, "signature": signer.sign(&canon) })
}

fn signer_of(identity: &HttpIdentity) -> Value {
    json!({ "account_id": identity.account_id, "signing_public_key": identity.public_key(), "key_chain": [] })
}

#[tokio::test]
async fn signed_orders_are_a_capability_and_the_vectors_canons_are_the_brokers() {
    let (dir, _, router, _, _, _, _) = wipe_setup("orders-capability", None).await;
    assert!(server_info_capabilities(&router).await.contains(&json!("signed-orders")));
    let vectors: Value = serde_json::from_str(include_str!("../../Bot/tests/envelope_vectors.json")).unwrap();
    let orders = &vectors["signed_orders"];
    let order: crate::store::WipeOrderBody = serde_json::from_value(orders["wipe_orders"][0]["order"].clone()).unwrap();
    assert_eq!(crate::store::canonical_device_wipe(&order), orders["canonical_wipe"].as_str().unwrap());
    let statement: crate::store::DeletionStatementBody =
        serde_json::from_value(orders["deletion_statements"][0]["statement"].clone()).unwrap();
    assert_eq!(crate::store::canonical_account_delete(&statement), orders["canonical_delete"].as_str().unwrap());
    // Every vector order the account signed for itself verifies under its signer's key.
    for case in orders["wipe_orders"].as_array().unwrap() {
        let Ok(order) = serde_json::from_value::<crate::store::WipeOrderBody>(case["order"].clone()) else { continue };
        let key = case["signer"]["signing_public_key"].as_str().unwrap();
        let verifies = crate::crypto::verify_ed25519(key, crate::store::canonical_device_wipe(&order).as_bytes(), &order.signature).is_ok();
        if case["valid"] == json!(true) {
            assert!(verifies, "{}", case["name"]);
        }
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_signed_wipe_order_is_stored_and_handed_out_with_its_signer() {
    let (google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let (dir, _, router, _, phone, mac, _) = wipe_setup("orders-wipe", Some(std::sync::Arc::new(fcm))).await;
    let token = json!({ "platform": "fcm", "token": "fcm-alice-phone" }).to_string();
    assert_eq!(call(&router, phone.request("POST", "/v1/devices/alice-phone/push-token", &token)).await.0, StatusCode::OK);
    let address = serve(&router).await;
    let socket = open_live_socket(&router, address, &phone).await;
    let order = signed_wipe_order(&mac, &phone.account_id, "alice-phone", "account", 1_795_000_000_000);
    let (status, answer) = call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", &json!({ "order": order }).to_string())).await;
    assert_eq!(status, StatusCode::OK, "{answer}");
    assert_eq!(answer["wipe"]["signed"], json!(true));
    let signer = signer_of(&mac);
    // The frame, the push and every refusal carry the order and its signer.
    let frame = next_json_frame(socket.try_clone().unwrap()).await;
    assert_eq!(frame, json!({ "type": "wipe", "by": "account", "order": order, "signer": signer }));
    let mut push = tokio::time::timeout(Duration::from_secs(5), sent.recv()).await.unwrap().unwrap();
    while push["message"]["data"]["kind"] == "system" {
        push = tokio::time::timeout(Duration::from_secs(5), sent.recv()).await.unwrap().unwrap();
    }
    let data = &push["message"]["data"];
    assert_eq!(data["kind"], "wipe");
    assert_eq!(serde_json::from_str::<Value>(data["order"].as_str().unwrap()).unwrap(), order);
    assert_eq!(data["signing_public_key"], json!(mac.public_key()));
    drop(google);
    let (status, refused) = call(&router, phone.request("GET", "/v1/inbox/alice-phone", "")).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    assert_eq!(refused, json!({ "error": "device_wiped", "by": "account", "order": order, "signer": signer }));
    // The device list says the order is signed.
    let (_, devices) = call(&router, mac.request("GET", "/v1/devices", "")).await;
    let listed = devices["devices"].as_array().unwrap().iter().find(|d| d["device_id"] == "alice-phone").unwrap().clone();
    assert_eq!(listed["wipe"]["signed"], json!(true));
    // The APNs push carries the order and the key too.
    let payload = crate::apns::wipe_payload("alice-phone", "account", Some(&json!({ "order": order, "signer": signer })));
    assert_eq!(payload["order"], order);
    assert_eq!(payload["signing_public_key"], json!(mac.public_key()));
    assert!(serde_json::to_vec(&payload).unwrap().len() < 1024);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_wipe_order_that_does_not_match_or_verify_orders_nothing() {
    let (dir, _, router, _, phone, mac, bob) = wipe_setup("orders-refused", None).await;
    let now = 1_795_000_000_000;
    for (order, expected) in [
        (signed_wipe_order(&mac, &phone.account_id, "alice-mac", "account", now), StatusCode::BAD_REQUEST),
        (signed_wipe_order(&mac, &phone.account_id, "alice-phone", "admin", now), StatusCode::BAD_REQUEST),
        (signed_wipe_order(&bob, &phone.account_id, "alice-phone", "account", now), StatusCode::BAD_REQUEST),
        (signed_wipe_order(&mac, &bob.account_id, "alice-phone", "account", now), StatusCode::BAD_REQUEST),
        ({
            let mut forged = signed_wipe_order(&mac, &phone.account_id, "alice-phone", "account", now);
            forged["ordered_at"] = json!(now + 1);
            forged
        }, StatusCode::UNAUTHORIZED),
        (json!({ "account_id": phone.account_id }), StatusCode::BAD_REQUEST),
    ] {
        let body = json!({ "order": order }).to_string();
        let (status, answer) = call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", &body)).await;
        assert_eq!(status, expected, "{order} {answer}");
    }
    // Nothing was ordered: the phone still works.
    assert_eq!(call(&router, phone.request("GET", "/v1/inbox/alice-phone", "")).await.0, StatusCode::OK);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn an_unsigned_order_takes_a_signature_later_but_never_a_second_one() {
    let (dir, _, router, _, phone, mac, _) = wipe_setup("orders-later", None).await;
    let (status, first) = call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", "{}")).await;
    assert_eq!(status, StatusCode::OK, "{first}");
    assert_eq!(first["wipe"]["signed"], json!(false));
    // Unsigned: the refusal says only who.
    assert_eq!(call(&router, phone.request("GET", "/v1/roster", "")).await.1, json!({ "error": "device_wiped", "by": "account" }));
    let order = signed_wipe_order(&mac, &phone.account_id, "alice-phone", "account", 1_795_000_000_000);
    let (status, signed) = call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", &json!({ "order": order }).to_string())).await;
    assert_eq!(status, StatusCode::OK, "{signed}");
    assert_eq!(signed["wipe"]["signed"], json!(true));
    assert_eq!(signed["wipe"]["ordered_at"], first["wipe"]["ordered_at"]);
    let later = signed_wipe_order(&mac, &phone.account_id, "alice-phone", "account", 1_795_000_000_001);
    call(&router, mac.request("POST", "/v1/devices/alice-phone/wipe", &json!({ "order": later }).to_string())).await;
    assert_eq!(call(&router, phone.request("GET", "/v1/roster", "")).await.1["order"], order);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn the_admin_signs_what_it_ordered() {
    let (dir, broker, router, admin, _, _, bob) = wipe_setup("orders-admin", None).await;
    let bob_mac = add_named_device(&router, &bob, "bob-mac", "Bob's Mac").await;
    let before = broker.groups_revision(&admin.account_id).unwrap();
    let route = format!("/v1/server-admin/accounts/{}/devices/bob-mac/wipe", bob.account_id);
    let (status, ordered) = call(&router, with_token("POST", &route, SERVER_ADMIN_TOKEN, "{}")).await;
    assert_eq!(status, StatusCode::OK, "{ordered}");
    assert_eq!(ordered["wipe"]["signed"], json!(false));
    assert!(broker.groups_revision(&admin.account_id).unwrap() > before, "the admin's client hears of it");
    // What waits for the admin's signature.
    let (status, list) = call(&router, admin.request("GET", "/v1/server-admin/wipe-orders", "")).await;
    assert_eq!(status, StatusCode::OK, "{list}");
    assert_eq!(list["unsigned"], json!([{ "account_id": bob.account_id, "display_name": "Bob", "device_id": "bob-mac",
        "label": "Bob's Mac", "ordered_at": ordered["wipe"]["ordered_at"] }]));
    assert_eq!(list["unsigned_deletions"], json!([]));
    assert_eq!(call(&router, bob.request("GET", "/v1/server-admin/wipe-orders", "")).await.0, StatusCode::FORBIDDEN);
    // Only the admin's own device signs, with its own key, the order as it stands.
    let at = ordered["wipe"]["ordered_at"].as_i64().unwrap();
    let sign_route = format!("/v1/server-admin/accounts/{}/devices/bob-mac/wipe/order", bob.account_id);
    let order = signed_wipe_order(&admin, &bob.account_id, "bob-mac", "admin", at);
    let body = json!({ "order": order }).to_string();
    let (status, _) = call(&router, with_token("PUT", &sign_route, SERVER_ADMIN_TOKEN, &body)).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    assert_eq!(call(&router, bob.request("PUT", &sign_route, &body)).await.0, StatusCode::FORBIDDEN);
    let by_bob = json!({ "order": signed_wipe_order(&bob, &bob.account_id, "bob-mac", "admin", at) }).to_string();
    assert_eq!(call(&router, admin.request("PUT", &sign_route, &by_bob)).await.0, StatusCode::BAD_REQUEST);
    let as_account = json!({ "order": signed_wipe_order(&admin, &bob.account_id, "bob-mac", "account", at) }).to_string();
    assert_eq!(call(&router, admin.request("PUT", &sign_route, &as_account)).await.0, StatusCode::BAD_REQUEST);
    let mut forged = order.clone();
    forged["signature"] = json!(bob.sign("something else"));
    let forged = json!({ "order": forged }).to_string();
    assert_eq!(call(&router, admin.request("PUT", &sign_route, &forged)).await.0, StatusCode::UNAUTHORIZED);
    let nothing = format!("/v1/server-admin/accounts/{}/devices/bob-phone/wipe/order", bob.account_id);
    let other = json!({ "order": signed_wipe_order(&admin, &bob.account_id, "bob-phone", "admin", at) }).to_string();
    assert_eq!(call(&router, admin.request("PUT", &nothing, &other)).await.0, StatusCode::NOT_FOUND);
    for _ in 0..2 {
        let (status, signed) = call(&router, admin.request("PUT", &sign_route, &body)).await;
        assert_eq!(status, StatusCode::OK, "{signed}");
        assert_eq!(signed["wipe"]["signed"], json!(true));
    }
    let (status, refused) = call(&router, bob_mac.request("GET", "/v1/inbox/bob-mac", "")).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    assert_eq!(refused, json!({ "error": "device_wiped", "by": "admin", "order": order, "signer": signer_of(&admin) }));
    assert_eq!(call(&router, admin.request("GET", "/v1/server-admin/wipe-orders", "")).await.1["unsigned"], json!([]));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_deleted_account_hears_the_statement_with_every_410() {
    let (dir, _, router, admin, phone, mac, bob) = wipe_setup("orders-delete", None).await;
    // A statement that does not verify deletes nothing.
    let mut forged = signed_statement(&phone, &phone.account_id, "account", 1_795_000_000_000);
    forged["issued_at"] = json!(1_795_000_000_001_i64);
    let (status, _) = call(&router, phone.request("DELETE", "/v1/accounts/me", &json!({ "statement": forged }).to_string())).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let other = signed_statement(&phone, &bob.account_id, "account", 1_795_000_000_000);
    let (status, _) = call(&router, phone.request("DELETE", "/v1/accounts/me", &json!({ "statement": other }).to_string())).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(call(&router, mac.request("GET", "/v1/roster", "")).await.0, StatusCode::OK);
    // Signed: every 410 carries it, with the key that signed.
    let statement = signed_statement(&phone, &phone.account_id, "account", 1_795_000_000_000);
    let (status, body) = call(&router, phone.request("DELETE", "/v1/accounts/me", &json!({ "statement": statement }).to_string())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, gone) = call(&router, mac.request("GET", "/v1/roster", "")).await;
    assert_eq!(status, StatusCode::GONE);
    assert_eq!(gone, json!({ "error": "account deleted", "statement": statement, "signer": signer_of(&phone) }));
    // Unsigned ({} from a client from before): the 410 says only that.
    let (status, _) = call(&router, bob.request("DELETE", "/v1/accounts/me", "{}")).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(call(&router, bob.request("GET", "/v1/roster", "")).await.1, json!({ "error": "account deleted" }));
    // Neither waits for the admin.
    let (_, list) = call(&router, admin.request("GET", "/v1/server-admin/wipe-orders", "")).await;
    assert_eq!(list["unsigned_deletions"], json!([]));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn the_admin_signs_a_deletion_it_made() {
    let (dir, broker, router, admin, _, _, bob) = wipe_setup("orders-admin-delete", None).await;
    let before = broker.groups_revision(&admin.account_id).unwrap();
    let route = format!("/v1/server-admin/accounts/{}", bob.account_id);
    assert_eq!(call(&router, with_token("DELETE", &route, SERVER_ADMIN_TOKEN, "")).await.0, StatusCode::OK);
    assert!(broker.groups_revision(&admin.account_id).unwrap() > before);
    let (_, list) = call(&router, admin.request("GET", "/v1/server-admin/wipe-orders", "")).await;
    let waiting = list["unsigned_deletions"].as_array().unwrap();
    assert_eq!(waiting.len(), 1, "{list}");
    assert_eq!(waiting[0]["account_id"], json!(bob.account_id));
    assert_eq!(waiting[0]["display_name"], "Bob");
    let at = waiting[0]["deleted_at"].as_i64().unwrap();
    assert_eq!(call(&router, bob.request("GET", "/v1/roster", "")).await.1, json!({ "error": "account deleted" }));
    let statement = signed_statement(&admin, &bob.account_id, "admin", at);
    let sign_route = format!("/v1/server-admin/accounts/{}/statement", bob.account_id);
    let body = json!({ "statement": statement }).to_string();
    assert_eq!(call(&router, with_token("PUT", &sign_route, SERVER_ADMIN_TOKEN, &body)).await.0, StatusCode::FORBIDDEN);
    let (status, signed) = call(&router, admin.request("PUT", &sign_route, &body)).await;
    assert_eq!(status, StatusCode::OK, "{signed}");
    assert_eq!(signed, json!({ "account_id": bob.account_id, "deleted": true, "signed": true }));
    let (status, gone) = call(&router, bob.request("GET", "/v1/roster", "")).await;
    assert_eq!(status, StatusCode::GONE);
    assert_eq!(gone, json!({ "error": "account deleted", "statement": statement, "signer": signer_of(&admin) }));
    assert_eq!(call(&router, admin.request("GET", "/v1/server-admin/wipe-orders", "")).await.1["unsigned_deletions"], json!([]));
    // An account that is not deleted has nothing to sign.
    let carol = HttpIdentity::new("carol-phone");
    register_named(&router, &carol, "Carol").await;
    let route = format!("/v1/server-admin/accounts/{}/statement", carol.account_id);
    let body = json!({ "statement": signed_statement(&admin, &carol.account_id, "admin", at) }).to_string();
    assert_eq!(call(&router, admin.request("PUT", &route, &body)).await.0, StatusCode::NOT_FOUND);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn key_rotated_carries_the_accounts_chain() {
    let (dir, _, router, _, phone, mac, _) = wipe_setup("orders-rotated", None).await;
    let next = rekeyed(&mac.account_id, "alice-mac");
    let now = crate::clock::unix_millis();
    let mut body: Value = serde_json::from_str(&rotation_body(&mac.account_id, 1, &mac, &next, now, json!([]))).unwrap();
    body["leave_out"] = json!(["alice-phone"]);
    let (status, rotated) = call(&router, mac.request("POST", "/v1/accounts/me/keys/rotate", &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{rotated}");
    let (status, refused) = call(&router, phone.request("GET", "/v1/roster", "")).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_eq!(refused, json!({ "error": "key_rotated", "key_generation": 1, "key_chain": rotated["key_chain"] }));
    std::fs::remove_dir_all(dir).unwrap();
}
