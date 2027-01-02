// docs/protocol.md "Device request keys" and "Request canon v3" (schema 44) over HTTP: devices bind
// their own request keys, and a device holding the account's keys can no longer act in a sibling's
// name. Included into `http::tests`, so it shares that module's helpers (and those of
// http_rotation_tests.rs).

/// The host every v3 request here is sent to: no `public_url`, so the broker checks `x-tao-host`
/// against the request's own `Host`.
const DEVICE_KEYS_HOST: &str = "broker.test";
const DEVICE_KEYS_ORIGIN: &str = "https://broker.test";

fn device_keys_router(dir: &std::path::Path) -> (std::sync::Arc<Broker>, Router) {
    let broker = std::sync::Arc::new(Broker::new_persistent(dir.join("broker.sqlite3")).unwrap());
    (broker.clone(), super::router_with_broker(broker))
}

fn fresh_pair() -> Ed25519KeyPair {
    let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
    Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap()
}

fn public_of(pair: &Ed25519KeyPair) -> String {
    encode_b64(pair.public_key().as_ref())
}

/// 32 random bytes, base64url: a package key the broker only stores.
fn package_key() -> String {
    let mut bytes = [0_u8; 32];
    SystemRandom::new().fill(&mut bytes).unwrap();
    encode_b64(&bytes)
}

/// A certificate v2 for `account`'s `device_id`, the account's signature by `account` (its key at
/// `generation`) and the request key's by `request`.
fn certificate_v2(account: &HttpIdentity, device_id: &str, request: &Ed25519KeyPair, package: &str, generation: u32) -> Value {
    let issued_at = crate::clock::unix_millis();
    let canon = crate::protocol::canonical_device_key_v2(
        &account.account_id,
        device_id,
        &public_of(request),
        package,
        generation,
        issued_at,
    );
    json!({
        "version": 2,
        "request_public_key": public_of(request),
        "package_public_key": package,
        "key_generation": generation,
        "issued_at": issued_at,
        "signature": account.sign(&canon),
        "request_signature": encode_b64(request.sign(canon.as_bytes()).as_ref()),
    })
}

/// A v3 request from `identity`'s account and device, to `uri` (path and query), signed by `device`
/// (the device's request key) or, when `None`, by the account's key; for `origin`, sent with `Host:
/// host`.
fn v3_request_to(
    identity: &HttpIdentity,
    device: Option<&Ed25519KeyPair>,
    method: &str,
    uri: &str,
    body: &str,
    origin: &str,
    host: &str,
) -> Request<Body> {
    let (path, query) = uri.split_once('?').unwrap_or((uri, ""));
    let signer = if device.is_some() { crate::protocol::RequestSigner::Device } else { crate::protocol::RequestSigner::Account };
    let mut nonce = [0_u8; 12];
    SystemRandom::new().fill(&mut nonce).unwrap();
    let signed = SignedRequest {
        account_id: identity.account_id.clone(),
        device_id: identity.device_id.clone(),
        timestamp: crate::clock::unix_seconds(),
        nonce: encode_b64(&nonce),
        signature: String::new(),
        v2_query: Some(query.to_string()),
        v3: Some(crate::protocol::RequestV3 { host: origin.to_string(), signer, arrived_host: None }),
    };
    let canon = crate::protocol::canonical_signed_request(&signed, method, path, body.as_bytes());
    let signature = match device {
        Some(key) => encode_b64(key.sign(canon.as_bytes()).as_ref()),
        None => identity.sign(&canon),
    };
    Request::builder()
        .method(method)
        .uri(uri)
        .header("host", host)
        .header("content-type", "application/json")
        .header("x-tao-account-id", &identity.account_id)
        .header("x-tao-device-id", &identity.device_id)
        .header("x-tao-timestamp", signed.timestamp.to_string())
        .header("x-tao-nonce", signed.nonce)
        .header("x-tao-signature", signature)
        .header("x-tao-signature-version", "v3")
        .header("x-tao-signer", signer.name())
        .header("x-tao-host", origin)
        .body(Body::from(body.to_string()))
        .unwrap()
}

fn v3_request(identity: &HttpIdentity, device: Option<&Ed25519KeyPair>, method: &str, uri: &str, body: &str) -> Request<Body> {
    v3_request_to(identity, device, method, uri, body, DEVICE_KEYS_ORIGIN, DEVICE_KEYS_HOST)
}

/// The v2 canon, the account's key: what a client from before sends.
fn account_v2_request(identity: &HttpIdentity, method: &str, path: &str, body: &str) -> Request<Body> {
    let mut request = identity.request(method, path, body);
    let timestamp: i64 = request.headers()["x-tao-timestamp"].to_str().unwrap().parse().unwrap();
    let nonce = request.headers()["x-tao-nonce"].to_str().unwrap().to_string();
    let canon = crate::protocol::canonical_request_v2(
        method,
        path,
        "",
        timestamp,
        &nonce,
        body.as_bytes(),
        &identity.account_id,
        &identity.device_id,
    );
    let headers = request.headers_mut();
    headers.insert("x-tao-signature", identity.sign(&canon).parse().unwrap());
    headers.insert("x-tao-signature-version", "v2".parse().unwrap());
    request
}

/// Joins `identity`'s device with a certificate v2 (signed by the account), as a new device does.
async fn join_bound(router: &Router, identity: &HttpIdentity, request: &Ed25519KeyPair, generation: u32) -> (StatusCode, Value) {
    let body = json!({
        "device_id": identity.device_id,
        "label": identity.device_id,
        "device_key": certificate_v2(identity, &identity.device_id, request, &package_key(), generation),
    });
    call(router, v3_request(identity, None, "POST", "/v1/devices", &body.to_string())).await
}

async fn register_account(router: &Router, identity: &HttpIdentity) {
    let register = Request::post("/v1/accounts")
        .header("content-type", "application/json")
        .body(Body::from(identity.registration()))
        .unwrap();
    assert_eq!(call(router, register).await.0, StatusCode::OK);
}

fn device_keys_dir(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tao-device-keys-{name}-{}",
        crate::clock::unix_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[tokio::test]
async fn the_shared_vectors_hold_for_certificates_and_v3_requests() {
    let vectors: Value = serde_json::from_str(include_str!("../../Bot/tests/envelope_vectors.json")).unwrap();
    let certificates = &vectors["device_key_v2"];
    let account = certificates["account_id"].as_str().unwrap();
    let signing_key = certificates["account_signing_public_key"].as_str().unwrap();
    let generation = certificates["account_key_generation"].as_u64().unwrap() as u32;
    for case in certificates["valid"].as_array().unwrap() {
        let key: crate::protocol::DeviceKey = serde_json::from_value(case["device_key"].clone()).unwrap();
        let device = case["device_id"].as_str().unwrap();
        let canon = crate::protocol::canonical_device_key_v2(
            account,
            device,
            key.request_public_key.as_deref().unwrap(),
            key.package_public_key.as_deref().unwrap(),
            key.key_generation.unwrap(),
            key.issued_at.unwrap(),
        );
        assert_eq!(canon, case["canonical"].as_str().unwrap());
        crate::store::check_device_key_for_test(account, device, signing_key, generation, &key)
            .unwrap_or_else(|error| panic!("{}: {error:?}", case["why"]));
    }
    for case in certificates["invalid"].as_array().unwrap() {
        let key: crate::protocol::DeviceKey = serde_json::from_value(case["device_key"].clone()).unwrap();
        let device = case["device_id"].as_str().unwrap();
        let refused = !key.is_v2()
            || crate::store::check_device_key_for_test(account, device, signing_key, generation, &key).is_err();
        assert!(refused, "{} was taken", case["why"]);
    }

    let requests = &vectors["request_v3"];
    let account = requests["account_id"].as_str().unwrap();
    let key_of = |signer: &str| match signer {
        "device" => requests["device_request_public_key"].as_str().unwrap().to_string(),
        _ => requests["account_signing_public_key"].as_str().unwrap().to_string(),
    };
    let rebuild = |case: &Value| {
        let signed = SignedRequest {
            account_id: account.to_string(),
            device_id: case["device_id"].as_str().unwrap().to_string(),
            timestamp: case["timestamp"].as_i64().unwrap(),
            nonce: case["nonce"].as_str().unwrap().to_string(),
            signature: case["signature"].as_str().unwrap().to_string(),
            v2_query: Some(case["query"].as_str().unwrap().to_string()),
            v3: Some(crate::protocol::RequestV3 {
                host: case["host"].as_str().unwrap().to_string(),
                signer: crate::protocol::RequestSigner::parse(case["signer"].as_str().unwrap()).unwrap(),
                arrived_host: None,
            }),
        };
        crate::protocol::canonical_signed_request(
            &signed,
            case["method"].as_str().unwrap(),
            case["path"].as_str().unwrap(),
            case["body"].as_str().unwrap().as_bytes(),
        )
    };
    for case in requests["valid"].as_array().unwrap() {
        let canon = rebuild(case);
        assert_eq!(canon, case["canonical"].as_str().unwrap(), "{}", case["name"]);
        crate::crypto::verify_ed25519(&key_of(case["signer"].as_str().unwrap()), canon.as_bytes(), case["signature"].as_str().unwrap())
            .unwrap_or_else(|_| panic!("{} does not verify", case["name"]));
    }
    for case in requests["invalid"].as_array().unwrap() {
        let canon = rebuild(case);
        assert!(
            crate::crypto::verify_ed25519(&key_of(case["signer"].as_str().unwrap()), canon.as_bytes(), case["signature"].as_str().unwrap()).is_err(),
            "{} verified",
            case["name"]
        );
    }
}

#[tokio::test]
async fn the_broker_lists_device_keys_v2_and_request_v3() {
    let dir = device_keys_dir("capabilities");
    let (_, router) = device_keys_router(&dir);
    let capabilities = server_info_capabilities(&router).await;
    assert!(capabilities.contains(&json!("device-keys-v2")));
    assert!(capabilities.contains(&json!("request-v3")));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_bound_device_signs_with_its_request_key_and_the_account_key_no_longer_does() {
    let dir = device_keys_dir("bound");
    let (_, router) = device_keys_router(&dir);
    let mac = HttpIdentity::new("alice-mac");
    let mac_key = fresh_pair();
    register_account(&router, &mac).await;
    let (status, body) = join_bound(&router, &mac, &mac_key, 0).await;
    assert_eq!(status, StatusCode::OK, "{body}");

    // Its own key: everything.
    let (status, body) = call(&router, v3_request(&mac, Some(&mac_key), "GET", "/v1/roster", "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, body) = call(&router, v3_request(&mac, Some(&mac_key), "GET", "/v1/history/alice-mac?limit=5", "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");

    // The account's key, in any canon: nothing.
    for request in [
        v3_request(&mac, None, "GET", "/v1/roster", ""),
        account_v2_request(&mac, "GET", "/v1/roster", ""),
        mac.request("GET", "/v1/roster", ""),
    ] {
        let (status, body) = call(&router, request).await;
        assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("device_key_required")));
    }
    // Another key in the device's name: a bad signature.
    let (status, body) = call(&router, v3_request(&mac, Some(&fresh_pair()), "GET", "/v1/roster", "")).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("invalid signature")));

    // The device list gives the certificate out, with `public_key` for readers from before.
    let (_, devices) = call(&router, v3_request(&mac, Some(&mac_key), "GET", "/v1/devices", "")).await;
    let key = &devices["devices"][0]["device_key"];
    assert_eq!(key["version"], json!(2));
    assert_eq!(key["request_public_key"], json!(public_of(&mac_key)));
    assert_eq!(key["public_key"], key["package_public_key"]);
    assert_eq!(key["key_generation"], json!(0));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_device_that_is_not_bound_keeps_signing_with_the_account_key_and_claims_its_id() {
    let dir = device_keys_dir("claim");
    let (_, router) = device_keys_router(&dir);
    let phone = HttpIdentity::new("alice-phone");
    register(&router, &phone).await;
    // A client from before: v1 and v2, and v3 by the account, all taken.
    for request in [
        phone.request("GET", "/v1/roster", ""),
        account_v2_request(&phone, "GET", "/v1/roster", ""),
        v3_request(&phone, None, "GET", "/v1/roster", ""),
    ] {
        assert_eq!(call(&router, request).await.0, StatusCode::OK);
    }
    // Its own key before it is bound: unknown, decided on the headers before a body is read.
    let phone_key = fresh_pair();
    let (status, body) = call(&router, v3_request(&phone, Some(&phone_key), "GET", "/v1/roster", "")).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("device_key_unknown")));
    let message = phone.message(&phone.account_id, "before-binding", None, None);
    let (status, body) = call(&router, v3_request(&phone, Some(&phone_key), "POST", "/v1/messages", &message)).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("device_key_unknown")));

    // The claim, signed with the account's key: the first one wins.
    let claim = json!({ "device_key": certificate_v2(&phone, "alice-phone", &phone_key, &package_key(), 0) });
    let (status, body) = call(&router, v3_request(&phone, None, "PUT", "/v1/devices/alice-phone/key", &claim.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["device_key"]["request_public_key"], json!(public_of(&phone_key)));
    let thief = json!({ "device_key": certificate_v2(&phone, "alice-phone", &fresh_pair(), &package_key(), 0) });
    let (status, body) = call(&router, v3_request(&phone, None, "PUT", "/v1/devices/alice-phone/key", &thief.to_string())).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("device_key_required")));

    // The device itself changes its keys, signing with the current request key; a v1 certificate
    // would unbind it.
    let next_key = fresh_pair();
    let change = json!({ "device_key": certificate_v2(&phone, "alice-phone", &next_key, &package_key(), 0) });
    let (status, body) = call(&router, v3_request(&phone, Some(&phone_key), "PUT", "/v1/devices/alice-phone/key", &change.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, _) = call(&router, v3_request(&phone, Some(&phone_key), "GET", "/v1/roster", "")).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED, "the old request key is gone");
    let v1_public = package_key();
    let v1_signature = phone.sign(&crate::protocol::canonical_device_key(&phone.account_id, "alice-phone", &v1_public));
    let v1_key = json!({ "device_key": {"public_key": v1_public, "signature": v1_signature} });
    let (status, _) = call(&router, v3_request(&phone, Some(&next_key), "PUT", "/v1/devices/alice-phone/key", &v1_key.to_string())).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn certificates_that_do_not_hold_are_refused() {
    let dir = device_keys_dir("certificates");
    let (_, router) = device_keys_router(&dir);
    let mac = HttpIdentity::new("alice-mac");
    register(&router, &mac).await;
    let request = fresh_pair();
    let good = certificate_v2(&mac, "alice-mac", &request, &package_key(), 0);
    let mallory = HttpIdentity::new("alice-mac");
    let mut no_request_signature = good.clone();
    no_request_signature.as_object_mut().unwrap().remove("request_signature");
    let mut swapped_request_key = good.clone();
    swapped_request_key["request_public_key"] = json!(public_of(&fresh_pair()));
    for (why, key, expected) in [
        ("another device's id", certificate_v2(&mac, "alice-phone", &request, &package_key(), 0), StatusCode::UNAUTHORIZED),
        ("mallory's account signature", certificate_v2(&mallory, "alice-mac", &request, &package_key(), 0), StatusCode::UNAUTHORIZED),
        ("no request signature", no_request_signature, StatusCode::BAD_REQUEST),
        ("a request key swapped after signing", swapped_request_key, StatusCode::UNAUTHORIZED),
    ] {
        let body = json!({ "device_key": key });
        let (status, answer) = call(&router, v3_request(&mac, None, "PUT", "/v1/devices/alice-mac/key", &body.to_string())).await;
        assert_eq!(status, expected, "{why}: {answer}");
    }
    // A generation the account does not have: the certifying key is not the current one.
    let ahead = json!({ "device_key": certificate_v2(&mac, "alice-mac", &request, &package_key(), 1) });
    let (status, body) = call(&router, v3_request(&mac, None, "PUT", "/v1/devices/alice-mac/key", &ahead.to_string())).await;
    assert_eq!((status, body["error"].clone(), body["key_generation"].clone()), (StatusCode::UNAUTHORIZED, json!("key_rotated"), json!(0)));
    assert!(body["key_chain"].is_array(), "{body}");
    std::fs::remove_dir_all(dir).unwrap();
}

/// Alice's old iPad holds the account's keys and was erased; alice's phone has bound its
/// request key. The iPad can neither act in the phone's name nor replace the phone's key nor take
/// the phone's package.
#[tokio::test]
async fn s03_a_wiped_device_cannot_sign_in_a_siblings_name_or_replace_its_key() {
    let dir = device_keys_dir("s03");
    let (_, router) = device_keys_router(&dir);
    let mac = HttpIdentity::new("alice-mac");
    let mac_key = fresh_pair();
    register_account(&router, &mac).await;
    assert_eq!(join_bound(&router, &mac, &mac_key, 0).await.0, StatusCode::OK);
    let phone = mac.on_device("alice-phone");
    let phone_key = fresh_pair();
    assert_eq!(join_bound(&router, &phone, &phone_key, 0).await.0, StatusCode::OK);
    let ipad = mac.on_device("alice-ipad");
    add_device(&router, &ipad).await;

    // The mac erases the iPad.
    let (status, body) = call(&router, v3_request(&mac, Some(&mac_key), "POST", "/v1/devices/alice-ipad/wipe", "{}")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, body) = call(&router, account_v2_request(&ipad, "GET", "/v1/roster", "")).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::FORBIDDEN, json!("device_wiped")));

    // In the phone's name, with the account's key: refused, in every canon and on every route.
    let as_phone = mac.on_device("alice-phone");
    for (method, path, body) in [
        ("GET", "/v1/inbox/alice-phone", ""),
        ("GET", "/v1/devices/alice-phone/key-package", ""),
        ("GET", "/v1/devices", ""),
    ] {
        for request in [
            v3_request(&as_phone, None, method, path, body),
            account_v2_request(&as_phone, method, path, body),
            as_phone.request(method, path, body),
        ] {
            let (status, answer) = call(&router, request).await;
            assert_eq!(
                (status, answer["error"].clone()),
                (StatusCode::UNAUTHORIZED, json!("device_key_required")),
                "{method} {path}"
            );
        }
    }
    // Nor with a request key of its own making.
    let (status, _) = call(&router, v3_request(&as_phone, Some(&fresh_pair()), "GET", "/v1/inbox/alice-phone", "")).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);

    // Replacing the phone's key: as the phone with the account's key, refused; registering the
    // phone's id again with its own certificate, refused; from another device, 403.
    let replacement = json!({ "device_key": certificate_v2(&mac, "alice-phone", &fresh_pair(), &package_key(), 0) });
    let (status, body) = call(&router, v3_request(&as_phone, None, "PUT", "/v1/devices/alice-phone/key", &replacement.to_string())).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("device_key_required")));
    let (status, body) = call(&router, account_v2_request(&as_phone, "PUT", "/v1/devices/alice-phone/key", &replacement.to_string())).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("device_key_required")));
    let register_again = json!({
        "device_id": "alice-phone",
        "label": "phone",
        "device_key": replacement["device_key"].clone(),
    });
    let (status, body) = call(&router, v3_request(&as_phone, None, "POST", "/v1/devices", &register_again.to_string())).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::CONFLICT, json!("device_key_bound")));
    let (status, body) = call(&router, v3_request(&mac, Some(&mac_key), "PUT", "/v1/devices/alice-phone/key", &replacement.to_string())).await;
    assert_eq!(status, StatusCode::FORBIDDEN, "{body}");

    // The phone's key is still its own.
    let (status, devices) = call(&router, v3_request(&phone, Some(&phone_key), "GET", "/v1/devices", "")).await;
    assert_eq!(status, StatusCode::OK);
    let listed = devices["devices"]
        .as_array()
        .unwrap()
        .iter()
        .find(|device| device["device_id"] == "alice-phone")
        .unwrap()
        .clone();
    assert_eq!(listed["device_key"]["request_public_key"], json!(public_of(&phone_key)));
    // The phone registering again (its own key) is the old "device already exists".
    let (status, body) = call(&router, v3_request(&phone, Some(&phone_key), "POST", "/v1/devices", &json!({"device_id": "alice-phone", "label": "phone"}).to_string())).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::CONFLICT, json!("device already exists")));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_wiped_bound_device_acknowledges_with_its_request_key() {
    let dir = device_keys_dir("wiped-ack");
    let (_, router) = device_keys_router(&dir);
    let mac = HttpIdentity::new("alice-mac");
    let mac_key = fresh_pair();
    register_account(&router, &mac).await;
    assert_eq!(join_bound(&router, &mac, &mac_key, 0).await.0, StatusCode::OK);
    let phone = mac.on_device("alice-phone");
    let phone_key = fresh_pair();
    assert_eq!(join_bound(&router, &phone, &phone_key, 0).await.0, StatusCode::OK);
    assert_eq!(call(&router, v3_request(&mac, Some(&mac_key), "POST", "/v1/devices/alice-phone/wipe", "{}")).await.0, StatusCode::OK);
    // The mac reissues the keys (as a client does after an erase): the phone's certificate is stale
    // now, and still it is told it was wiped and may acknowledge it.
    let gen1 = rekeyed(&mac.account_id, "alice-mac");
    let mut rotation: Value = serde_json::from_str(&rotation_body(&mac.account_id, 1, &mac, &gen1, crate::clock::unix_millis(), json!([]))).unwrap();
    rotation["device_key"] = certificate_v2(&gen1, "alice-mac", &mac_key, &package_key(), 1);
    let (status, body) = call(&router, v3_request(&mac, Some(&mac_key), "POST", "/v1/accounts/me/keys/rotate", &rotation.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, body) = call(&router, v3_request(&phone, Some(&phone_key), "GET", "/v1/roster", "")).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::FORBIDDEN, json!("device_wiped")));
    let (status, body) = call(&router, v3_request(&phone, None, "POST", "/v1/devices/alice-phone/wiped", "{}")).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("device_key_required")));
    let (status, body) = call(&router, v3_request(&phone, Some(&phone_key), "POST", "/v1/devices/alice-phone/wiped", "{}")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_rotation_recertifies_the_signer_and_the_others_recertify_after_their_package() {
    let dir = device_keys_dir("rotation");
    let (_, router) = device_keys_router(&dir);
    let mac = HttpIdentity::new("alice-mac");
    let mac_key = fresh_pair();
    register_account(&router, &mac).await;
    assert_eq!(join_bound(&router, &mac, &mac_key, 0).await.0, StatusCode::OK);
    let phone = mac.on_device("alice-phone");
    let phone_key = fresh_pair();
    assert_eq!(join_bound(&router, &phone, &phone_key, 0).await.0, StatusCode::OK);
    let account = mac.account_id.clone();
    let gen1 = rekeyed(&account, "alice-mac");
    let issued_at = crate::clock::unix_millis();
    let packages = json!([{ "device_id": "alice-phone", "package": "sealed-for-the-phone" }]);
    let body: Value = serde_json::from_str(&rotation_body(&account, 1, &mac, &gen1, issued_at, packages)).unwrap();

    // A bound signer must recertify itself in the rotation, keeping its request key.
    let (status, answer) = call(&router, v3_request(&mac, Some(&mac_key), "POST", "/v1/accounts/me/keys/rotate", &body.to_string())).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{answer}");
    let mut other_key = body.clone();
    other_key["device_key"] = certificate_v2(&gen1, "alice-mac", &fresh_pair(), &package_key(), 1);
    let (status, answer) = call(&router, v3_request(&mac, Some(&mac_key), "POST", "/v1/accounts/me/keys/rotate", &other_key.to_string())).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{answer}");
    let mut with_key = body.clone();
    with_key["device_key"] = certificate_v2(&gen1, "alice-mac", &mac_key, &package_key(), 1);
    let (status, answer) = call(&router, v3_request(&mac, Some(&mac_key), "POST", "/v1/accounts/me/keys/rotate", &with_key.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{answer}");
    // The mac goes on at once; its certificate is at generation 1.
    let (status, _) = call(&router, v3_request(&mac, Some(&mac_key), "GET", "/v1/roster", "")).await;
    assert_eq!(status, StatusCode::OK);

    // The phone's certificate is stale: key_rotated, but for its package and its key.
    let (status, answer) = call(&router, v3_request(&phone, Some(&phone_key), "GET", "/v1/roster", "")).await;
    assert_eq!((status, answer["error"].clone(), answer["key_generation"].clone()), (StatusCode::UNAUTHORIZED, json!("key_rotated"), json!(1)));
    // The same answer as for a retired key (docs/protocol.md "Signed orders"): the chain to generation 1.
    assert_eq!(answer["key_chain"].as_array().map(Vec::len), Some(1), "{answer}");
    let (status, answer) = call(&router, v3_request(&phone, Some(&phone_key), "GET", "/v1/devices/alice-phone/key-package", "")).await;
    assert_eq!((status, answer["package"].clone()), (StatusCode::OK, json!("sealed-for-the-phone")));
    // The account's new key cannot take it in the phone's name.
    let gen1_as_phone = rekeyed(&account, "alice-phone");
    let gen1_as_phone = HttpIdentity { pair: Ed25519KeyPair::from_pkcs8(&gen1.pkcs8).unwrap(), pkcs8: gen1.pkcs8.clone(), ..gen1_as_phone };
    let (status, answer) = call(&router, v3_request(&gen1_as_phone, None, "GET", "/v1/devices/alice-phone/key-package", "")).await;
    assert_eq!((status, answer["error"].clone()), (StatusCode::UNAUTHORIZED, json!("device_key_required")));
    // Recertified under the new keys, signed with its request key.
    let recertify = json!({ "device_key": certificate_v2(&gen1, "alice-phone", &phone_key, &package_key(), 1) });
    let (status, answer) = call(&router, v3_request(&phone, Some(&phone_key), "PUT", "/v1/devices/alice-phone/key", &recertify.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{answer}");
    let (status, _) = call(&router, v3_request(&phone, Some(&phone_key), "GET", "/v1/roster", "")).await;
    assert_eq!(status, StatusCode::OK);
    std::fs::remove_dir_all(dir).unwrap();
}

/// docs/protocol.md "Late devices": a device offline through two reissues (two erasures in a row) takes
/// the last package and goes on; one a rotation left out stays out, and a retired key changes nothing.
#[tokio::test]
async fn a_late_device_gets_a_package_only_while_the_last_one_waits_for_it() {
    let dir = device_keys_dir("stale-package");
    let (_, router) = device_keys_router(&dir);
    let mac = HttpIdentity::new("alice-mac");
    let mac_key = fresh_pair();
    register_account(&router, &mac).await;
    assert_eq!(join_bound(&router, &mac, &mac_key, 0).await.0, StatusCode::OK);
    let phone = mac.on_device("alice-phone");
    let phone_key = fresh_pair();
    assert_eq!(join_bound(&router, &phone, &phone_key, 0).await.0, StatusCode::OK);
    // A device from before (a v1 certificate) still gets packages.
    let ipad = mac.on_device("alice-ipad");
    let (status, _) = add_device_with_key(&router, &ipad, Some(json!({
        "public_key": package_key(),
        "signature": "",
    }))).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "an empty signature is no certificate");
    let ipad_key = package_key();
    let v1 = json!({ "public_key": ipad_key, "signature": mac.sign(&crate::protocol::canonical_device_key(&mac.account_id, "alice-ipad", &ipad_key)) });
    assert_eq!(add_device_with_key(&router, &ipad, Some(v1)).await.0, StatusCode::OK);

    let account = mac.account_id.clone();
    let gen1 = rekeyed(&account, "alice-mac");
    let issued_at = crate::clock::unix_millis();
    let packages = json!([
        { "device_id": "alice-phone", "package": "p1" },
        { "device_id": "alice-ipad", "package": "i1" },
    ]);
    let mut body: Value = serde_json::from_str(&rotation_body(&account, 1, &mac, &gen1, issued_at, packages)).unwrap();
    body["device_key"] = certificate_v2(&gen1, "alice-mac", &mac_key, &package_key(), 1);
    let (status, answer) = call(&router, v3_request(&mac, Some(&mac_key), "POST", "/v1/accounts/me/keys/rotate", &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{answer}");

    // The phone has not taken its package: the list says so, for it and the ipad, not for the mac.
    let waiting = |answer: &Value| {
        let mut ids: Vec<String> = answer["devices"].as_array().unwrap().iter()
            .filter(|device| device["key_package_waiting"] == json!(true))
            .map(|device| device["device_id"].as_str().unwrap().to_string()).collect();
        ids.sort();
        ids
    };
    let (_, devices) = call(&router, v3_request(&mac, Some(&mac_key), "GET", "/v1/devices", "")).await;
    assert_eq!(waiting(&devices), ["alice-ipad", "alice-phone"], "{devices}");

    // The second reissue gives the late phone a package again. A client from before leaves it out.
    let gen2 = rekeyed(&account, "alice-mac");
    let packages = json!([{ "device_id": "alice-phone", "package": "p2" }]);
    let mut body: Value = serde_json::from_str(&rotation_body(&account, 2, &gen1, &gen2, issued_at + 1, packages)).unwrap();
    body["device_key"] = certificate_v2(&gen2, "alice-mac", &mac_key, &package_key(), 2);
    body["leave_out"] = json!(["alice-ipad"]);
    let (status, answer) = call(&router, v3_request(&mac, Some(&mac_key), "POST", "/v1/accounts/me/keys/rotate", &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{answer}");
    let (_, devices) = call(&router, v3_request(&mac, Some(&mac_key), "GET", "/v1/devices", "")).await;
    assert_eq!(waiting(&devices), ["alice-phone"]);

    // Two generations later the phone takes the last package, certifies itself and goes on.
    let (status, answer) = call(&router, v3_request(&phone, Some(&phone_key), "GET", "/v1/devices/alice-phone/key-package", "")).await;
    assert_eq!((status, answer["package"].clone(), answer["key_chain"].as_array().unwrap().len()), (StatusCode::OK, json!("p2"), 2));
    // Not under a retired key.
    let retired = json!({ "device_key": certificate_v2(&gen1, "alice-phone", &phone_key, &package_key(), 1) });
    let (status, answer) = call(&router, v3_request(&phone, Some(&phone_key), "PUT", "/v1/devices/alice-phone/key", &retired.to_string())).await;
    assert_eq!((status, answer["error"].clone()), (StatusCode::UNAUTHORIZED, json!("key_rotated")));
    let recertify = json!({ "device_key": certificate_v2(&gen2, "alice-phone", &phone_key, &package_key(), 2) });
    let (status, answer) = call(&router, v3_request(&phone, Some(&phone_key), "PUT", "/v1/devices/alice-phone/key", &recertify.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{answer}");
    let (status, devices) = call(&router, v3_request(&phone, Some(&phone_key), "GET", "/v1/devices", "")).await;
    assert_eq!(status, StatusCode::OK);
    assert!(waiting(&devices).is_empty(), "{devices}");

    // A third reissue leaves the phone out: it has no package at the current generation then, and
    // the fourth cannot give it one.
    let gen3 = rekeyed(&account, "alice-mac");
    let mut body: Value = serde_json::from_str(&rotation_body(&account, 3, &gen2, &gen3, issued_at + 2, json!([]))).unwrap();
    body["device_key"] = certificate_v2(&gen3, "alice-mac", &mac_key, &package_key(), 3);
    body["leave_out"] = json!(["alice-phone", "alice-ipad"]);
    let (status, answer) = call(&router, v3_request(&mac, Some(&mac_key), "POST", "/v1/accounts/me/keys/rotate", &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{answer}");
    let (status, answer) = call(&router, v3_request(&phone, Some(&phone_key), "GET", "/v1/devices/alice-phone/key-package", "")).await;
    assert_eq!((status, answer["error"].clone()), (StatusCode::NOT_FOUND, json!("key_package_not_found")));
    let gen4 = rekeyed(&account, "alice-mac");
    let packages = json!([{ "device_id": "alice-phone", "package": "p4" }]);
    let mut body: Value = serde_json::from_str(&rotation_body(&account, 4, &gen3, &gen4, issued_at + 3, packages)).unwrap();
    body["device_key"] = certificate_v2(&gen4, "alice-mac", &mac_key, &package_key(), 4);
    body["leave_out"] = json!(["alice-ipad"]);
    let (status, answer) = call(&router, v3_request(&mac, Some(&mac_key), "POST", "/v1/accounts/me/keys/rotate", &body.to_string())).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{answer}");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_new_device_joins_only_with_the_account_key_and_never_signed_by_an_unknown_key() {
    let dir = device_keys_dir("join");
    let (_, router) = device_keys_router(&dir);
    let mac = HttpIdentity::new("alice-mac");
    register_account(&router, &mac).await;
    let key = fresh_pair();
    let body = json!({
        "device_id": "alice-mac",
        "label": "mac",
        "device_key": certificate_v2(&mac, "alice-mac", &key, &package_key(), 0),
    });
    let (status, answer) = call(&router, v3_request(&mac, Some(&key), "POST", "/v1/devices", &body.to_string())).await;
    assert_eq!((status, answer["error"].clone()), (StatusCode::UNAUTHORIZED, json!("device_key_unknown")));
    let (status, answer) = call(&router, v3_request(&mac, None, "POST", "/v1/devices", &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{answer}");
    // Sent again, signed by the account with the same certificate: done already.
    let (status, answer) = call(&router, v3_request(&mac, None, "POST", "/v1/devices", &body.to_string())).await;
    assert_eq!((status, answer["error"].clone()), (StatusCode::CONFLICT, json!("device already exists")));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_v3_request_names_the_host_it_was_signed_for() {
    let dir = device_keys_dir("host");
    let broker = Broker::new_persistent(dir.join("broker.sqlite3"))
        .unwrap()
        .with_public_base_url("https://chat.example.org")
        .with_request_host_aliases("http://tao-silence:1033");
    let router = super::router_with_broker(std::sync::Arc::new(broker));
    let alice = HttpIdentity::new("alice-mac");
    register(&router, &alice).await;
    for (origin, host, expected) in [
        ("https://chat.example.org", "chat.example.org", StatusCode::OK),
        // The alias, whatever Host the proxy sent.
        ("http://tao-silence:1033", "tao-silence:1033", StatusCode::OK),
        // Another broker's origin; and the request's own Host does not count once there is a public_url.
        ("https://other.example.org", "chat.example.org", StatusCode::UNAUTHORIZED),
        ("https://localhost:8080", "localhost:8080", StatusCode::UNAUTHORIZED),
        // Not normalized: the client signs the origin as the broker spells it.
        ("https://Chat.example.org", "chat.example.org", StatusCode::UNAUTHORIZED),
    ] {
        let (status, body) = call(&router, v3_request_to(&alice, None, "GET", "/v1/roster", "", origin, host)).await;
        assert_eq!(status, expected, "{origin}: {body}");
        if expected == StatusCode::UNAUTHORIZED {
            assert_eq!(body, json!({ "error": "wrong_host", "public_url": "https://chat.example.org" }));
        }
    }
    // Before the body.
    let message = alice.message(&alice.account_id, "elsewhere", None, None);
    let (status, body) = call(&router, v3_request_to(&alice, None, "POST", "/v1/messages", &message, "https://other.example.org", "chat.example.org")).await;
    assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("wrong_host")));

    // Without a public_url, the request's own Host, https or http.
    let open_dir = device_keys_dir("host-open");
    let (_, open) = device_keys_router(&open_dir);
    register(&open, &alice).await;
    for (origin, host, expected) in [
        ("https://broker.test", "broker.test", StatusCode::OK),
        ("http://192.168.1.5:1033", "192.168.1.5:1033", StatusCode::OK),
        ("https://broker.test", "broker.test:443", StatusCode::OK),
        ("https://other.example.org", "broker.test", StatusCode::UNAUTHORIZED),
    ] {
        let (status, body) = call(&open, v3_request_to(&alice, None, "GET", "/v1/roster", "", origin, host)).await;
        assert_eq!(status, expected, "{origin}: {body}");
    }
    let (status, body) = call(&open, v3_request_to(&alice, None, "GET", "/v1/roster", "", "https://other.example.org", "broker.test")).await;
    assert_eq!(body, json!({ "error": "wrong_host" }), "{status}");

    // The v3 headers: both required, a known signer.
    let mut no_signer = v3_request(&alice, None, "GET", "/v1/roster", "");
    no_signer.headers_mut().remove("x-tao-signer");
    assert_eq!(call(&open, no_signer).await.0, StatusCode::UNAUTHORIZED);
    let mut no_host = v3_request(&alice, None, "GET", "/v1/roster", "");
    no_host.headers_mut().remove("x-tao-host");
    assert_eq!(call(&open, no_host).await.0, StatusCode::UNAUTHORIZED);
    let mut other_signer = v3_request(&alice, None, "GET", "/v1/roster", "");
    other_signer.headers_mut().insert("x-tao-signer", "admin".parse().unwrap());
    assert_eq!(call(&open, other_signer).await.0, StatusCode::BAD_REQUEST);
    // The signer line is signed: a device signature presented as the account's fails.
    let mut swapped = v3_request(&alice, None, "GET", "/v1/roster", "");
    swapped.headers_mut().insert("x-tao-signature-version", "v2".parse().unwrap());
    assert_eq!(call(&open, swapped).await.0, StatusCode::UNAUTHORIZED);
    std::fs::remove_dir_all(dir).unwrap();
    std::fs::remove_dir_all(open_dir).unwrap();
}

#[tokio::test]
async fn the_live_socket_takes_canon_v3_from_a_bound_device() {
    let dir = device_keys_dir("live");
    let (_, router) = device_keys_router(&dir);
    let mac = HttpIdentity::new("alice-mac");
    let mac_key = fresh_pair();
    register_account(&router, &mac).await;
    assert_eq!(join_bound(&router, &mac, &mac_key, 0).await.0, StatusCode::OK);
    let address = serve(&router).await;
    let handshake = |device: Option<&Ed25519KeyPair>| {
        let request = v3_request_to(
            &mac,
            device,
            "GET",
            "/v1/live/alice-mac?calls=1",
            "",
            &format!("http://{address}"),
            &address.to_string(),
        );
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
                "GET /v1/live/alice-mac?calls=1 HTTP/1.1\r\nHost: {address}\r\nUpgrade: websocket\r\n\
                 Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
                 Sec-WebSocket-Version: 13\r\n{extra}\r\n"
            )
            .unwrap();
            let mut status = [0_u8; 12];
            stream.read_exact(&mut status).unwrap();
            String::from_utf8_lossy(&status).to_string()
        })
    };
    assert_eq!(handshake(Some(&mac_key)).await.unwrap(), "HTTP/1.1 101");
    assert_eq!(handshake(None).await.unwrap(), "HTTP/1.1 401");
    std::fs::remove_dir_all(dir).unwrap();
}
