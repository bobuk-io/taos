// docs/protocol.md "Key rotation and device keys" (schema 32) over HTTP, on the shared vectors
// (Bot/tests/envelope_vectors.json, `key_rotation`). Included into `http::tests`, so it shares that
// module's helpers.

fn rotation_vectors() -> Value {
    let vectors: Value =
        serde_json::from_str(include_str!("../../Bot/tests/envelope_vectors.json")).unwrap();
    vectors["key_rotation"].clone()
}

/// The vectors' keys: Ed25519 seed `bytes((s + i) % 256)`.
fn seeded_pair(s: u8) -> Ed25519KeyPair {
    let seed: Vec<u8> = (0..32).map(|i| s.wrapping_add(i)).collect();
    Ed25519KeyPair::from_seed_unchecked(&seed).unwrap()
}

/// An identity of `account_id` that signs with `pair` from `device_id`.
fn signing_as(pair: Ed25519KeyPair, account_id: &str, device_id: &str) -> HttpIdentity {
    HttpIdentity {
        pkcs8: Vec::new(),
        pair,
        account_id: account_id.to_string(),
        device_id: device_id.to_string(),
    }
}

/// A fresh key pair for `account_id`, signing from `device_id` (and, through `on_device`, from others).
fn rekeyed(account_id: &str, device_id: &str) -> HttpIdentity {
    let fresh = HttpIdentity::new(device_id);
    HttpIdentity {
        pkcs8: fresh.pkcs8,
        pair: fresh.pair,
        account_id: account_id.to_string(),
        device_id: device_id.to_string(),
    }
}

fn rotation_dir(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tao-rotation-{name}-{}",
        crate::clock::unix_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn rotation_router(dir: &std::path::Path) -> Router {
    let broker = std::sync::Arc::new(Broker::new_persistent(dir.join("broker.sqlite3")).unwrap());
    super::router_with_broker(broker)
}

/// Registers an account whose encryption key is `encryption_public_key` (the vectors' keys).
async fn register_with_keys(router: &Router, identity: &HttpIdentity, encryption_public_key: &str) {
    let mut registration = AccountRegistration {
        display_name: None,
        signing_public_key: identity.public_key(),
        encryption_public_key: encryption_public_key.to_string(),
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
}

async fn add_device_with_key(router: &Router, identity: &HttpIdentity, device_key: Option<Value>) -> (StatusCode, Value) {
    let mut device = json!({ "device_id": identity.device_id, "label": identity.device_id });
    if let Some(key) = device_key {
        device["device_key"] = key;
    }
    call(router, identity.request("POST", "/v1/devices", &device.to_string())).await
}

/// A rotation of `account_id` from `previous` to `next` (whose encryption key is `next`'s signing key,
/// as `HttpIdentity::registration` has it), and its body with `packages`.
fn rotation_body(account_id: &str, generation: u32, previous: &HttpIdentity, next: &HttpIdentity, issued_at: i64, packages: Value) -> String {
    let mut record = crate::protocol::KeyRotation {
        generation,
        previous_signing_public_key: previous.public_key(),
        signing_public_key: next.public_key(),
        encryption_public_key: next.public_key(),
        issued_at,
        previous_signature: String::new(),
        signature: String::new(),
    };
    let canon = crate::protocol::canonical_key_rotation(account_id, &record);
    record.previous_signature = previous.sign(&canon);
    record.signature = next.sign(&canon);
    json!({ "rotation": record, "key_bundle": next.key_bundle(issued_at), "packages": packages }).to_string()
}

#[tokio::test]
async fn the_vector_chain_rotates_alice_and_retired_keys_sign_only_their_past() {
    let dir = rotation_dir("vectors");
    let router = rotation_router(&dir);
    let rotation = rotation_vectors();
    let account = rotation["account_id"].as_str().unwrap();
    let keys = &rotation["keys"];
    let first_mac = signing_as(seeded_pair(1), account, "alice-mac");
    assert_eq!(first_mac.public_key(), keys["first"]["signing_public_key"].as_str().unwrap());
    register_with_keys(&router, &first_mac, keys["first"]["encryption_public_key"].as_str().unwrap()).await;
    assert_eq!(add_device_with_key(&router, &first_mac, None).await.0, StatusCode::OK);
    // alice-phone registers with the key the vectors certified under the first key.
    let phone_key = rotation["device_key"]["valid"][1].clone();
    let first_phone = signing_as(seeded_pair(1), account, "alice-phone");
    let device_key = json!({"public_key": phone_key["public_key"], "signature": phone_key["signature"]});
    let (status, body) = add_device_with_key(&router, &first_phone, Some(device_key.clone())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    // alice-mac's key is certified by gen1, which the account does not hold yet.
    let mac_key = rotation["device_key"]["valid"][0].clone();
    let mac_key = json!({"device_key": {"public_key": mac_key["public_key"], "signature": mac_key["signature"]}});
    let (status, _) = call(&router, first_mac.request("PUT", "/v1/devices/alice-mac/key", &mac_key.to_string())).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);

    // Bob, to send the vector envelopes to.
    let bob = signing_as(seeded_pair(3), "", "bob-phone");
    let bob = signing_as(seeded_pair(3), &account_id_from_signing_key(&bob.public_key()).unwrap(), "bob-phone");
    register_with_keys(&router, &bob, "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA").await;
    add_device(&router, &bob).await;
    accept_each_other(&router, &first_mac, &bob).await;

    // The first rotation, from the mac: a package for the phone.
    let chain = rotation["key_chain"].as_array().unwrap();
    let gen1_bundle = {
        let gen1 = signing_as(seeded_pair(11), account, "x");
        KeyBundle {
            version: 2,
            issued_at: chain[0]["issued_at"].as_i64().unwrap(),
            signature: gen1.sign(&canonical_key_bundle_v2(
                keys["gen1"]["signing_public_key"].as_str().unwrap(),
                keys["gen1"]["encryption_public_key"].as_str().unwrap(),
                chain[0]["issued_at"].as_i64().unwrap(),
            )),
        }
    };
    let first = json!({
        "rotation": chain[0],
        "key_bundle": gen1_bundle,
        "packages": [{"device_id": "alice-phone", "package": "cGFja2FnZS1mb3ItdGhlLXBob25l"}],
    });
    let (status, body) = call(&router, first_mac.request("POST", "/v1/accounts/me/keys/rotate", &first.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["signing_public_key"], keys["gen1"]["signing_public_key"]);
    assert_eq!(body["key_chain"], json!([chain[0]]));

    // The first key is retired: refused, but for the package of its own device.
    let (status, body) = call(&router, first_mac.request("GET", "/v1/inbox/alice-mac", "")).await;
    assert_eq!((status, body.clone()), (StatusCode::UNAUTHORIZED, json!({"error": "key_rotated", "key_generation": 1, "key_chain": [chain[0]]})));
    let (status, body) = call(&router, first_mac.request("POST", "/v1/devices", &json!({"device_id": "thief", "label": "x"}).to_string())).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("key_rotated")));
    let (status, body) = call(&router, first_phone.request("GET", "/v1/devices/alice-phone/key-package", "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body, json!({"key_generation": 1, "package": "cGFja2FnZS1mb3ItdGhlLXBob25l", "key_chain": [chain[0]]}));
    let (status, body) = call(&router, first_mac.request("GET", "/v1/devices/alice-mac/key-package", "")).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::NOT_FOUND, json!("key_package_not_found")));
    let (status, _) = call(&router, first_mac.request("GET", "/v1/devices/alice-phone/key-package", "")).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED, "a retired key fetches only its own device's package");

    // Under gen1 the mac registers its key and the phone reissues again, with the vectors' package.
    let gen1_mac = signing_as(seeded_pair(11), account, "alice-mac");
    let gen1_phone = signing_as(seeded_pair(11), account, "alice-phone");
    let (status, body) = call(&router, gen1_mac.request("PUT", "/v1/devices/alice-mac/key", &mac_key.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let second = json!({
        "rotation": chain[1],
        "key_bundle": rotation["key_bundle"],
        "packages": [{"device_id": "alice-mac", "package": rotation["package"]["response"]["package"]}],
    });
    let (status, body) = call(&router, gen1_phone.request("POST", "/v1/accounts/me/keys/rotate", &second.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, body) = call(&router, gen1_mac.request("GET", "/v1/devices/alice-mac/key-package", "")).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(body, rotation["package"]["response"]);
    // The phone's package went with the newer rotation.
    let (status, _) = call(&router, gen1_phone.request("GET", "/v1/devices/alice-phone/key-package", "")).await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    // Everyone sees the chain and the current keys.
    let (_, account_view) = call(&router, bob.request("GET", &format!("/v1/accounts/{account}"), "")).await;
    assert_eq!(account_view["key_chain"], rotation["key_chain"]);
    assert_eq!(account_view["signing_public_key"], rotation["signing_public_key"]);
    assert_eq!(account_view["encryption_public_key"], rotation["encryption_public_key"]);
    assert_eq!(account_view["key_bundle"], rotation["key_bundle"]);
    let (_, roster) = call(&router, bob.request("PUT", &format!("/v1/roster/{account}"), &json!({"kind": "person"}).to_string())).await;
    let _ = roster;
    let (_, roster) = call(&router, bob.request("GET", "/v1/roster", "")).await;
    let contact = roster["contacts"].as_array().unwrap().iter().find(|c| c["account_id"] == account).unwrap().clone();
    assert_eq!(contact["key_chain"], rotation["key_chain"]);

    // The vector envelopes: what a retired key signed before its retirement verifies, nothing after.
    let gen2_mac = signing_as(seeded_pair(21), account, "alice-mac");
    for case in rotation["envelopes"].as_array().unwrap() {
        assert_eq!(case["envelope"]["recipient_account_id"], json!(bob.account_id));
        let (status, body) = call(&router, gen2_mac.request("POST", "/v1/messages", &case["envelope"].to_string())).await;
        let expected = if case["valid"].as_bool().unwrap() { StatusCode::OK } else { StatusCode::UNAUTHORIZED };
        assert_eq!(status, expected, "{}: {body}", case["why"]);
    }

    // Neither the current key nor a retired one registers an account.
    for (s, encryption) in [(21, "gen2"), (11, "gen1")] {
        let claimant = signing_as(seeded_pair(s), "", "x");
        let mut registration = AccountRegistration {
            display_name: None,
            signing_public_key: claimant.public_key(),
            encryption_public_key: keys[encryption]["encryption_public_key"].as_str().unwrap().to_string(),
            key_bundle_signature: String::new(),
            key_bundle: None,
            invite_code: None,
        };
        registration.key_bundle_signature = claimant.sign(&canonical_key_bundle(&registration));
        let request = Request::post("/v1/accounts")
            .header("content-type", "application/json")
            .body(Body::from(serde_json::to_string(&registration).unwrap()))
            .unwrap();
        assert_eq!(call(&router, request).await.0, StatusCode::CONFLICT, "{encryption}");
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_rotation_is_refused_unless_it_is_the_next_one_signed_by_both_keys() {
    let dir = rotation_dir("refusals");
    let router = rotation_router(&dir);
    let alice = HttpIdentity::new("alice-mac");
    register(&router, &alice).await;
    let account = alice.account_id.clone();
    let next = rekeyed(&account, "alice-mac");
    let mallory = HttpIdentity::new("mallory");
    let now = crate::clock::unix_millis();
    let rotate = |body: String| alice.request("POST", "/v1/accounts/me/keys/rotate", &body);

    // Generation 2 first, and a record that replaces another key: stale.
    let (status, body) = call(&router, rotate(rotation_body(&account, 2, &alice, &next, now, json!([])))).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::CONFLICT, json!("key_rotation_stale")));
    let (status, _) = call(&router, rotate(rotation_body(&account, 1, &mallory, &next, now, json!([])))).await;
    assert_eq!(status, StatusCode::CONFLICT);
    // Signed by the old key only, or by mallory as the new one: not the account's.
    let mut forged: Value = serde_json::from_str(&rotation_body(&account, 1, &alice, &next, now, json!([]))).unwrap();
    forged["rotation"]["signature"] = forged["rotation"]["previous_signature"].clone();
    assert_eq!(call(&router, rotate(forged.to_string())).await.0, StatusCode::UNAUTHORIZED);
    let mut forged: Value = serde_json::from_str(&rotation_body(&account, 1, &alice, &next, now, json!([]))).unwrap();
    forged["rotation"]["previous_signature"] = json!(mallory.sign("whatever"));
    assert_eq!(call(&router, rotate(forged.to_string())).await.0, StatusCode::UNAUTHORIZED);
    // A bundle of another moment.
    let mut forged: Value = serde_json::from_str(&rotation_body(&account, 1, &alice, &next, now, json!([]))).unwrap();
    forged["key_bundle"] = json!(next.key_bundle(now + 1));
    assert_eq!(call(&router, rotate(forged.to_string())).await.0, StatusCode::BAD_REQUEST);
    // Another account's key.
    register(&router, &mallory).await;
    let mallory_as_next = signing_as(Ed25519KeyPair::from_pkcs8(&mallory.pkcs8).unwrap(), &account, "alice-mac");
    let (status, body) = call(&router, rotate(rotation_body(&account, 1, &alice, &mallory_as_next, now, json!([])))).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::CONFLICT, json!("key_in_use")));
    // The next one, signed by both: taken, and the old key is refused from then on.
    let (status, body) = call(&router, rotate(rotation_body(&account, 1, &alice, &next, now, json!([])))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, _) = call(&router, rotate(rotation_body(&account, 2, &alice, &rekeyed(&account, "x"), now + 1, json!([])))).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn packages_go_only_to_the_accounts_other_devices_with_a_key() {
    let dir = rotation_dir("packages");
    let router = rotation_router(&dir);
    let mac = HttpIdentity::new("mac");
    register(&router, &mac).await;
    let account = mac.account_id.clone();
    let phone = mac.on_device("phone");
    let old = mac.on_device("old");
    let key = |identity: &HttpIdentity, device_id: &str| {
        let public_key = encode_b64(&[7_u8; 32]);
        json!({"public_key": public_key, "signature": identity.sign(&crate::protocol::canonical_device_key(&identity.account_id, device_id, &public_key))})
    };
    assert_eq!(add_device_with_key(&router, &phone, Some(key(&phone, "phone"))).await.0, StatusCode::OK);
    assert_eq!(add_device_with_key(&router, &old, None).await.0, StatusCode::OK);
    // A certificate for another device id, or not the account's: refused.
    let (status, _) = add_device_with_key(&router, &mac.on_device("ipad"), Some(key(&mac, "phone"))).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let (status, _) = call(&router, mac.request("PUT", "/v1/devices/phone/key", &json!({"device_key": key(&mac, "phone")}).to_string())).await;
    assert_eq!(status, StatusCode::FORBIDDEN, "a device registers only its own key");
    let (_, devices) = call(&router, mac.request("GET", "/v1/devices", "")).await;
    let listed: Vec<(String, bool)> = devices["devices"].as_array().unwrap().iter()
        .map(|d| (d["device_id"].as_str().unwrap().to_string(), !d["device_key"].is_null())).collect();
    assert!(listed.contains(&("phone".to_string(), true)) && listed.contains(&("old".to_string(), false)), "{listed:?}");
    assert_eq!(devices["key_chain"], json!([]));

    let next = rekeyed(&account, "mac");
    let now = crate::clock::unix_millis();
    for (packages, why) in [
        (json!([{"device_id": "old", "package": "cA"}]), "a device without a key"),
        (json!([{"device_id": "mac", "package": "cA"}]), "the signer"),
        (json!([{"device_id": "nobody", "package": "cA"}]), "no such device"),
        (json!([{"device_id": "phone", "package": "cA"}, {"device_id": "phone", "package": "cA"}]), "twice"),
        (json!([{"device_id": "phone", "package": "x".repeat(16 * 1024 + 1)}]), "too large"),
    ] {
        let (status, _) = call(&router, mac.request("POST", "/v1/accounts/me/keys/rotate", &rotation_body(&account, 1, &mac, &next, now, packages))).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{why}");
    }
    // The device without a key gets no package, so it is left out by name.
    let phone_only = rotation_body(&account, 1, &mac, &next, now, json!([{"device_id": "phone", "package": "cA"}]));
    let (status, body) = call(&router, mac.request("POST", "/v1/accounts/me/keys/rotate", &phone_only)).await;
    assert_eq!(
        (status, body),
        (StatusCode::BAD_REQUEST, json!({"error": "key_rotation_devices_unlisted", "device_ids": ["old"]}))
    );
    let (status, body) = call(&router, mac.request("POST", "/v1/accounts/me/keys/rotate", &leaving_out(&phone_only, &["old"]))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, _) = call(&router, old.request("GET", "/v1/devices/old/key-package", "")).await;
    assert_eq!(status, StatusCode::NOT_FOUND, "left out");
    let (status, body) = call(&router, phone.request("GET", "/v1/devices/phone/key-package", "")).await;
    assert_eq!((status, body["package"].clone()), (StatusCode::OK, json!("cA")));
    // The new key works at once; a second rotation with the same generation is stale.
    let (status, _) = call(&router, next.request("GET", "/v1/inbox/mac", "")).await;
    assert_eq!(status, StatusCode::OK);
    let (status, _) = call(&router, next.request("POST", "/v1/accounts/me/keys/rotate", &rotation_body(&account, 1, &next, &HttpIdentity::new("m"), now + 1, json!([])))).await;
    assert_eq!(status, StatusCode::CONFLICT);
    std::fs::remove_dir_all(dir).unwrap();
}

/// A rotation body with `leave_out` added.
fn leaving_out(body: &str, device_ids: &[&str]) -> String {
    let mut body: Value = serde_json::from_str(body).unwrap();
    body["leave_out"] = json!(device_ids);
    body.to_string()
}

#[tokio::test]
async fn a_rotation_names_every_other_active_device_it_gives_no_package() {
    // S-02: a thief with the account's keys cannot leave the owner's devices behind by sending no
    // packages; every one is given a package or named in leave_out.
    let dir = rotation_dir("leave-out");
    let router = rotation_router(&dir);
    let mac = HttpIdentity::new("mac");
    register(&router, &mac).await;
    let account = mac.account_id.clone();
    for device in ["phone", "ipad", "erased"] {
        add_device(&router, &mac.on_device(device)).await;
    }
    // A device being erased is no longer active: nobody has to name it.
    let (status, _) = call(&router, mac.request("POST", "/v1/devices/erased/wipe", "{}")).await;
    assert_eq!(status, StatusCode::OK);
    let next = rekeyed(&account, "mac");
    let now = crate::clock::unix_millis();
    let rotate = |body: String| mac.request("POST", "/v1/accounts/me/keys/rotate", &body);
    let empty = rotation_body(&account, 1, &mac, &next, now, json!([]));

    let (status, body) = call(&router, rotate(empty.clone())).await;
    assert_eq!(
        (status, body),
        (StatusCode::BAD_REQUEST, json!({"error": "key_rotation_devices_unlisted", "device_ids": ["ipad", "phone"]}))
    );
    let (status, body) = call(&router, rotate(leaving_out(&empty, &["phone"]))).await;
    assert_eq!((status, body["device_ids"].clone()), (StatusCode::BAD_REQUEST, json!(["ipad"])));
    for (leave_out, why) in [
        (vec!["phone", "ipad", "mac"], "the signer"),
        (vec!["phone", "ipad", "ipad"], "twice"),
    ] {
        let (status, body) = call(&router, rotate(leaving_out(&empty, &leave_out))).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{why}: {body}");
        assert_ne!(body["error"], json!("key_rotation_devices_unlisted"), "{why}");
    }
    let too_many: Vec<String> = (0..101).map(|n| format!("d{n}")).collect();
    let too_many: Vec<&str> = too_many.iter().map(String::as_str).collect();
    assert_eq!(call(&router, rotate(leaving_out(&empty, &too_many))).await.0, StatusCode::BAD_REQUEST);
    // Nothing changed so far: the old key still works.
    assert_eq!(call(&router, mac.request("GET", "/v1/inbox/mac", "")).await.0, StatusCode::OK);

    // Named, every one of them (an id the account has no active device under is let be): taken.
    let (status, body) = call(&router, rotate(leaving_out(&empty, &["phone", "ipad", "erased", "gone"]))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    // A lone device names nobody.
    let lonely = HttpIdentity::new("only");
    register(&router, &lonely).await;
    let lonely_next = rekeyed(&lonely.account_id, "only");
    let body = rotation_body(&lonely.account_id, 1, &lonely, &lonely_next, now, json!([]));
    let (status, body) = call(&router, lonely.request("POST", "/v1/accounts/me/keys/rotate", &body)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_wipe_or_a_removal_makes_the_keys_due_and_holds_new_devices_until_they_change() {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let dir = rotation_dir("due");
    let router = rotation_router(&dir);
    let mac = HttpIdentity::new("mac");
    register(&router, &mac).await;
    let account = mac.account_id.clone();
    let phone = mac.on_device("phone");
    add_device(&router, &phone).await;
    let (_, inbox) = call(&router, mac.request("GET", "/v1/inbox/mac", "")).await;
    assert!(inbox.get("key_rotation_due").is_none());

    // The mac erases the phone: the keys are due, and no device joins until they change.
    let (status, _) = call(&router, mac.request("POST", "/v1/devices/phone/wipe", "{}")).await;
    assert_eq!(status, StatusCode::OK);
    let (_, inbox) = call(&router, mac.request("GET", "/v1/inbox/mac", "")).await;
    assert_eq!(inbox["key_rotation_due"], json!(true));
    let (_, devices) = call(&router, mac.request("GET", "/v1/devices", "")).await;
    assert_eq!(devices["key_rotation_due"], json!(true));
    let (status, body) = add_device_with_key(&router, &mac.on_device("thief"), None).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::CONFLICT, json!("key_rotation_due")));

    let next = rekeyed(&account, "mac");
    let now = crate::clock::unix_millis();
    let (status, _) = call(&router, mac.request("POST", "/v1/accounts/me/keys/rotate", &rotation_body(&account, 1, &mac, &next, now, json!([])))).await;
    assert_eq!(status, StatusCode::OK);
    let (_, inbox) = call(&router, next.request("GET", "/v1/inbox/mac", "")).await;
    assert!(inbox.get("key_rotation_due").is_none());
    // The erased phone, with the old key, is still told it was wiped and may acknowledge it.
    let (status, body) = call(&router, phone.request("GET", "/v1/inbox/phone", "")).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::FORBIDDEN, json!("device_wiped")));
    let (status, _) = call(&router, phone.request("POST", "/v1/devices/phone/wiped", "{}")).await;
    assert_eq!(status, StatusCode::OK);
    // A thief with the old key cannot come back under a new id; the account's new key can.
    let (status, body) = add_device_with_key(&router, &mac.on_device("thief"), None).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("key_rotated")));
    assert_eq!(add_device_with_key(&router, &next.on_device("ipad"), None).await.0, StatusCode::OK);

    // The admin removes a device: due again while another device is left, not for the last one.
    let path = format!("/v1/server-admin/accounts/{account}/devices/ipad");
    let (status, _) = call(&router, with_token("DELETE", &path, SERVER_ADMIN_TOKEN, "")).await;
    assert_eq!(status, StatusCode::OK);
    let (_, inbox) = call(&router, next.request("GET", "/v1/inbox/mac", "")).await;
    assert_eq!(inbox["key_rotation_due"], json!(true));
    let lonely = HttpIdentity::new("only");
    register(&router, &lonely).await;
    let path = format!("/v1/server-admin/accounts/{}/devices/only", lonely.account_id);
    let (status, _) = call(&router, with_token("DELETE", &path, SERVER_ADMIN_TOKEN, "")).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(add_device_with_key(&router, &lonely, None).await.0, StatusCode::OK, "the only device registers again");
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_database_at_33_without_the_rotation_columns_gets_them() {
    let dir = rotation_dir("migration");
    let path = dir.join("broker.sqlite3");
    drop(Broker::new_persistent(&path).unwrap());
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch(
        "DROP TABLE device_key_packages;
         DROP TABLE account_key_rotations;
         ALTER TABLE accounts DROP COLUMN key_generation;
         ALTER TABLE accounts DROP COLUMN key_rotation_due_at;
         ALTER TABLE devices DROP COLUMN device_public_key;
         ALTER TABLE devices DROP COLUMN device_key_signature;
         PRAGMA user_version = 33;",
    )
    .unwrap();
    drop(db);
    drop(Broker::new_persistent(&path).unwrap());
    assert_eq!(count(&path, "PRAGMA user_version", &[]), 49);
    assert_eq!(count(&path, "SELECT COUNT(*) FROM pragma_table_info('accounts') WHERE name IN ('key_generation', 'key_rotation_due_at')", &[]), 2);
    assert_eq!(count(&path, "SELECT COUNT(*) FROM pragma_table_info('devices') WHERE name IN ('device_public_key', 'device_key_signature')", &[]), 2);
    assert_eq!(count(&path, "SELECT COUNT(*) FROM sqlite_master WHERE name IN ('account_key_rotations', 'device_key_packages')", &[]), 2);
    std::fs::remove_dir_all(dir).unwrap();
}
