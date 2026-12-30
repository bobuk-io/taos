// An invitation from its message to a conversation (schema 47): the creator becomes the newcomer's
// contact, and the invitation's page serves the builds of TAO_DOWNLOADS_DIR. docs/protocol.md
// "Invites", "Downloads", "Invites and circles". Included into `http::tests`, so it shares that
// module's helpers (and those of http_system_tests.rs).

fn flow_dir(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tao-invite-flow-{name}-{}",
        crate::clock::unix_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// A broker with every optional setting of the flow: an admin, a public address, the install links
/// and a downloads directory.
fn flow_router(admin: Option<&str>, downloads: Option<&std::path::Path>) -> (std::sync::Arc<Broker>, Router) {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let broker = std::sync::Arc::new(
        Broker::new()
            .with_registration_mode(crate::store::RegistrationMode::Invite)
            .with_admin_account_id(admin)
            .with_public_base_url("https://chat.example.org")
            .with_install_url(Some("https://chat.example.org/get"))
            .with_install_url_ios(Some("https://apps.example.org/taos-ios"))
            .with_downloads_dir(downloads),
    );
    (broker.clone(), super::router_with_broker(broker))
}

/// A broker with none of them: no admin, no public address, no install links, no downloads.
fn bare_router() -> (std::sync::Arc<Broker>, Router) {
    unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
    let broker = std::sync::Arc::new(
        Broker::new()
            .with_registration_mode(crate::store::RegistrationMode::Invite)
            .with_admin_account_id(None)
            .with_install_url(None)
            .with_install_url_ios(None)
            .with_downloads_dir(None),
    );
    (broker.clone(), super::router_with_broker(broker))
}

/// The admin, registered with the operator's token and with an active device.
async fn flow_admin(router: &Router, name: &str) -> HttpIdentity {
    let admin = HttpIdentity::new(name);
    assert_eq!(call(router, registration_request(&admin, None, Some(SERVER_ADMIN_TOKEN))).await.0, StatusCode::OK);
    add_device(router, &admin).await;
    admin
}

/// `identity` registers with `code`, gets a device, and answers OK.
async fn join_with(router: &Router, identity: &HttpIdentity, code: &str) {
    let (status, body) = call(router, registration_request(identity, Some(code), None)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    add_device(router, identity).await;
}

async fn roster_ids(router: &Router, identity: &HttpIdentity) -> Vec<String> {
    let (status, roster) = call(router, identity.request("GET", "/v1/roster", "")).await;
    assert_eq!(status, StatusCode::OK, "{roster}");
    roster["contacts"]
        .as_array()
        .unwrap()
        .iter()
        .map(|contact| contact["account_id"].as_str().unwrap().to_string())
        .collect()
}

async fn signed_invite(router: &Router, admin: &HttpIdentity, body: Value) -> Value {
    let (status, invite) = call(router, admin.request("POST", "/v1/server-admin/invites", &body.to_string())).await;
    assert_eq!(status, StatusCode::OK, "{invite}");
    invite
}

/// The raw response of a GET, for the routes that are not JSON.
async fn raw_get(router: &Router, path: &str, range: Option<&str>) -> (StatusCode, axum::http::HeaderMap, Vec<u8>) {
    let mut request = Request::get(path);
    if let Some(range) = range {
        request = request.header("range", range);
    }
    let response = router.clone().oneshot(request.body(Body::empty()).unwrap()).await.unwrap();
    let status = response.status();
    let headers = response.headers().clone();
    let bytes = axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap().to_vec();
    (status, headers, bytes)
}

#[tokio::test]
async fn an_invitation_makes_its_creator_and_the_newcomer_contacts() {
    let admin = HttpIdentity::new("admin-phone");
    let (broker, router) = flow_router(Some(&admin.account_id), None);
    assert_eq!(call(&router, registration_request(&admin, None, Some(SERVER_ADMIN_TOKEN))).await.0, StatusCode::OK);
    add_device(&router, &admin).await;

    // Made with the admin's signed request: the admin is its creator.
    let invite = signed_invite(&router, &admin, json!({"circle": "outer", "label": "Bob"})).await;
    assert_eq!(invite["created_by"], admin.account_id);
    let code = invite["code"].as_str().unwrap().to_string();
    assert_eq!(invites_by_token(&router).await[0]["created_by"], admin.account_id);

    let bob = HttpIdentity::new("bob-phone");
    join_with(&router, &bob, &code).await;

    // An accepted subscription, both rosters, nothing pending: they can write at once.
    assert_eq!(
        broker.subscription_state_for_test(&admin.account_id, &bob.account_id),
        Some(crate::protocol::SubscriptionState::Accepted)
    );
    assert_eq!(roster_ids(&router, &bob).await, std::slice::from_ref(&admin.account_id));
    assert_eq!(roster_ids(&router, &admin).await, std::slice::from_ref(&bob.account_id));
    for identity in [&admin, &bob] {
        assert_eq!(
            call(&router, identity.request("GET", "/v1/subscriptions/pending", "")).await,
            (StatusCode::OK, json!({"requests": []}))
        );
    }
    let (_, roster) = call(&router, bob.request("GET", "/v1/roster", "")).await;
    assert_eq!(roster["contacts"][0]["kind"], "person");
    assert_eq!(roster["contacts"][0]["roster_display_name"], Value::Null);
    // A client that asks again (it does before every send) is answered `accepted`.
    let again = json!({ "target_account_id": admin.account_id }).to_string();
    let (status, answer) = call(&router, bob.request("POST", "/v1/subscriptions/request", &again)).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(answer["state"], "accepted");

    // Not into We.
    assert!(broker.we_members().unwrap().iter().all(|member| member.account_id != bob.account_id));

    // The admin still hears of it, and that the newcomer is now a contact.
    let messages = system_messages_of(&router, &admin, "").await;
    assert_eq!(codes(&messages), ["account.joined"]);
    assert_eq!(messages["messages"][0]["params"]["account_id"], bob.account_id);
    assert_eq!(messages["messages"][0]["params"]["contact_added"], true);

    // The Server Admin app's command makes the signing admin the creator too.
    let carol = HttpIdentity::new("carol-phone");
    let listed_before = invites_by_token(&router).await.len();
    let made = broker
        .create_invite(
            &crate::store::InviteCreate { label: None, circle: "member".into(), expires_in_hours: 1, max_uses: 1 },
            Some(&admin.account_id),
        )
        .unwrap();
    assert_eq!(invites_by_token(&router).await.len(), listed_before + 1);
    join_with(&router, &carol, &made.code).await;
    let mut contacts = roster_ids(&router, &admin).await;
    contacts.sort();
    let mut expected = vec![bob.account_id.clone(), carol.account_id.clone()];
    expected.sort();
    assert_eq!(contacts, expected);
}

#[tokio::test]
async fn the_operator_token_makes_the_admin_the_creator_or_nobody() {
    // With an admin: an invitation made with the operator's token is the admin's.
    let admin = HttpIdentity::new("admin-mac");
    let (broker, router) = flow_router(Some(&admin.account_id), None);
    assert_eq!(call(&router, registration_request(&admin, None, Some(SERVER_ADMIN_TOKEN))).await.0, StatusCode::OK);
    add_device(&router, &admin).await;
    let invite = create_invite(&router, json!({"circle": "member"})).await;
    assert_eq!(invite["created_by"], admin.account_id);
    let dora = HttpIdentity::new("dora-phone");
    join_with(&router, &dora, invite["code"].as_str().unwrap()).await;
    assert_eq!(roster_ids(&router, &dora).await, std::slice::from_ref(&admin.account_id));
    assert_eq!(
        broker.subscription_state_for_test(&admin.account_id, &dora.account_id),
        Some(crate::protocol::SubscriptionState::Accepted)
    );

    // Without one (TAO_ADMIN_ACCOUNT_ID unset): nobody, and registering makes no contact at all.
    let (broker, router) = bare_router();
    let invite = create_invite(&router, json!({"circle": "member"})).await;
    assert_eq!(invite["created_by"], Value::Null);
    let erin = HttpIdentity::new("erin-phone");
    join_with(&router, &erin, invite["code"].as_str().unwrap()).await;
    assert_eq!(roster_ids(&router, &erin).await, Vec::<String>::new());
    assert_eq!(call(&router, erin.request("GET", "/v1/subscriptions/pending", "")).await.1, json!({"requests": []}));
    assert_eq!(broker.invites().unwrap()[0].use_count, 1);
}

#[tokio::test]
async fn a_frozen_blocking_or_deleted_creator_makes_no_contact_and_registration_goes_on() {
    let admin = HttpIdentity::new("admin-phone");
    let (broker, router) = flow_router(Some(&admin.account_id), None);
    assert_eq!(call(&router, registration_request(&admin, None, Some(SERVER_ADMIN_TOKEN))).await.0, StatusCode::OK);
    add_device(&router, &admin).await;
    let invites: Vec<String> = {
        let mut codes = Vec::new();
        for _ in 0..2 {
            let invite = signed_invite(&router, &admin, json!({"circle": "member"})).await;
            codes.push(invite["code"].as_str().unwrap().to_string());
        }
        codes
    };

    // The creator blocks the newcomer's account id (it may block any id).
    let blocked = HttpIdentity::new("blocked-phone");
    broker.execute_for_test(&format!(
        "INSERT INTO account_blocks (blocker_account_id, blocked_account_id, blocked_at)
         VALUES ('{}', '{}', 1)",
        admin.account_id, blocked.account_id
    ));
    join_with(&router, &blocked, &invites[0]).await;
    assert_eq!(broker.subscription_state_for_test(&admin.account_id, &blocked.account_id), None);
    assert_eq!(roster_ids(&router, &blocked).await, Vec::<String>::new());

    // A frozen creator.
    // (The server admin itself cannot be frozen through the routes; an admin account changed since can be.)
    broker.execute_for_test(&format!("UPDATE accounts SET frozen_at = 1 WHERE account_id = '{}'", admin.account_id));
    let frosty = HttpIdentity::new("frosty-phone");
    join_with(&router, &frosty, &invites[1]).await;
    assert_eq!(broker.subscription_state_for_test(&admin.account_id, &frosty.account_id), None);
    assert_eq!(roster_ids(&router, &frosty).await, Vec::<String>::new());
    broker.execute_for_test(&format!("UPDATE accounts SET frozen_at = NULL WHERE account_id = '{}'", admin.account_id));

    // A deleted creator (a former admin; the admin itself cannot be deleted): the invitation stays,
    // without a creator.
    let former = flow_admin(&router, "former-admin").await;
    let orphan = broker
        .create_invite(
            &crate::store::InviteCreate { label: None, circle: "member".into(), expires_in_hours: 1, max_uses: 1 },
            Some(&former.account_id),
        )
        .unwrap();
    assert_eq!(orphan.created_by.as_deref(), Some(former.account_id.as_str()));
    broker.delete_account(&former.account_id, crate::store::WipeBy::Admin, None).unwrap();
    let listed = invites_by_token(&router).await;
    let left = listed.iter().find(|invite| invite["code"] == orphan.code).unwrap();
    assert_eq!(left["created_by"], Value::Null);
    let late = HttpIdentity::new("late-phone");
    join_with(&router, &late, &orphan.code).await;
    assert_eq!(roster_ids(&router, &late).await, Vec::<String>::new());
}

#[tokio::test]
async fn the_invitation_page_serves_the_builds_while_it_may_be_installed_with() {
    let dir = flow_dir("serve");
    let mac = b"a zip of the mac app".repeat(4096);
    let sha = crate::crypto::sha256_hex(&mac);
    std::fs::create_dir_all(dir.join("mac")).unwrap();
    std::fs::write(dir.join("mac").join("TaoS.app.zip"), &mac).unwrap();
    std::fs::write(
        dir.join("mac").join("info.json"),
        json!({"file": "TaoS.app.zip", "version": "1.4", "build": "212", "revision": "abc1234",
               "published_at": "2026-12-07T10:00:00Z", "size": mac.len(), "sha256": sha})
            .to_string(),
    )
    .unwrap();
    std::fs::create_dir_all(dir.join("android")).unwrap();
    std::fs::write(dir.join("android").join("TaoS.apk"), b"apk").unwrap();
    std::fs::write(dir.join("android").join("info.json"), r#"{"file": "TaoS.apk", "version": "1.4"}"#).unwrap();
    // A build whose info.json names a file outside its folder is no build.
    std::fs::write(dir.join("secret.txt"), b"not for anyone").unwrap();
    std::fs::create_dir_all(dir.join("windows")).unwrap();
    std::fs::write(dir.join("windows").join("info.json"), r#"{"file": "../secret.txt", "version": "1"}"#).unwrap();

    let (broker, router) = flow_router(None, Some(&dir));
    let invite = create_invite(&router, json!({"circle": "member", "max_uses": 1})).await;
    let code = invite["code"].as_str().unwrap().to_string();

    // The lookup lists the builds there are, with what the page shows.
    let lookup = call(&router, Request::get(format!("/v1/invites/{code}")).body(Body::empty()).unwrap()).await.1;
    assert_eq!(lookup["valid"], true);
    assert_eq!(lookup["install_url"], "https://chat.example.org/get");
    assert_eq!(lookup["install_url_ios"], "https://apps.example.org/taos-ios");
    assert_eq!(
        lookup["downloads"],
        json!([
            {"platform": "mac", "file": "TaoS.app.zip", "version": "1.4", "build": "212", "size": mac.len(),
             "sha256": sha, "published_at": "2026-12-07T10:00:00Z", "url": format!("/invite/{code}/download/mac")},
            {"platform": "android", "file": "TaoS.apk", "version": "1.4", "size": 3,
             "url": format!("/invite/{code}/download/android")}
        ])
    );

    // The file, streamed whole, and a range of it.
    let path = format!("/invite/{code}/download/mac");
    let (status, headers, body) = raw_get(&router, &path, None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(body, mac);
    assert_eq!(headers["content-type"], "application/zip");
    assert_eq!(headers["content-disposition"], "attachment; filename=\"TaoS.app.zip\"");
    assert_eq!(headers["content-length"], mac.len().to_string());
    assert_eq!(headers["cache-control"], "no-store");
    assert_eq!(headers["referrer-policy"], "no-referrer");
    assert_eq!(headers["x-content-type-options"], "nosniff");
    assert_eq!(headers["content-security-policy"], "sandbox; default-src 'none'");
    let (status, headers, body) = raw_get(&router, &path, Some("bytes=10-19")).await;
    assert_eq!(status, StatusCode::PARTIAL_CONTENT);
    assert_eq!(body, &mac[10..20]);
    assert_eq!(headers["content-range"], format!("bytes 10-19/{}", mac.len()));
    let (status, headers, _) = raw_get(&router, &format!("/invite/{code}/download/android"), None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(headers["content-type"], "application/vnd.android.package-archive");

    // Nothing else is reachable: other platforms, paths that try to leave, a build that does.
    for platform in ["windows", "ios", "linux", "..", "%2E%2E", "..%2Fsecret.txt", "mac%2F..%2F..%2Fsecret.txt", "MAC"] {
        let (status, _, body) = raw_get(&router, &format!("/invite/{code}/download/{platform}"), None).await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{platform}");
        assert!(!String::from_utf8_lossy(&body).contains("not for anyone"));
    }
    for path in [format!("/invite/{code}/download/mac/../../secret.txt"), format!("/invite/{code}/download/")] {
        let (status, _, body) = raw_get(&router, &path, None).await;
        assert_ne!(status, StatusCode::OK, "{path}");
        assert!(!String::from_utf8_lossy(&body).contains("not for anyone"));
    }

    // Used up, neither expired nor revoked: no longer valid, but the builds stay for the person
    // who joined with it.
    let fay = HttpIdentity::new("fay-phone");
    join_with(&router, &fay, &code).await;
    let lookup = call(&router, Request::get(format!("/v1/invites/{code}")).body(Body::empty()).unwrap()).await.1;
    assert_eq!(lookup["valid"], false);
    assert_eq!(lookup["expires_at"], Value::Null);
    assert_eq!(lookup.get("token"), None);
    assert_eq!(lookup["downloads"].as_array().unwrap().len(), 2);
    assert_eq!(raw_get(&router, &path, None).await.0, StatusCode::OK);

    // Expired, revoked or unknown: nothing, the same 404 for all.
    broker.execute_for_test(&format!("UPDATE invites SET expires_at = 1 WHERE code = '{code}'"));
    let revoked = create_invite(&router, json!({"circle": "member"})).await;
    let revoked_code = revoked["code"].as_str().unwrap().to_string();
    assert_eq!(raw_get(&router, &format!("/invite/{revoked_code}/download/mac"), None).await.0, StatusCode::OK);
    call(&router, with_token("DELETE", &format!("/v1/server-admin/invites/{revoked_code}"), SERVER_ADMIN_TOKEN, "")).await;
    for gone in [code.as_str(), revoked_code.as_str(), "NoSuchInvite0000000000", "x"] {
        let (status, _, body) = raw_get(&router, &format!("/invite/{gone}/download/mac"), None).await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{gone}");
        assert_eq!(serde_json::from_slice::<Value>(&body).unwrap(), json!({"error": "not found"}));
        let lookup = call(&router, Request::get(format!("/v1/invites/{gone}")).body(Body::empty()).unwrap()).await.1;
        assert_eq!(lookup["valid"], false);
        assert_eq!(lookup.get("downloads"), None, "{gone}");
    }

    // A directory that went away lists and serves nothing.
    let fresh = create_invite(&router, json!({"circle": "member"})).await;
    let fresh_code = fresh["code"].as_str().unwrap().to_string();
    std::fs::remove_dir_all(&dir).unwrap();
    let lookup = call(&router, Request::get(format!("/v1/invites/{fresh_code}")).body(Body::empty()).unwrap()).await.1;
    assert_eq!(lookup["valid"], true);
    assert_eq!(lookup.get("downloads"), None);
    assert_eq!(raw_get(&router, &format!("/invite/{fresh_code}/download/mac"), None).await.0, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn downloads_are_rate_limited_apart_from_the_lookups() {
    let (_, router) = flow_router(None, None);
    let invite = create_invite(&router, json!({"circle": "member"})).await;
    let code = invite["code"].as_str().unwrap();
    for _ in 0..30 {
        assert_eq!(raw_get(&router, &format!("/invite/{code}/download/mac"), None).await.0, StatusCode::NOT_FOUND);
    }
    let (status, _, body) = raw_get(&router, &format!("/invite/{code}/download/mac"), None).await;
    assert_eq!(status, StatusCode::TOO_MANY_REQUESTS);
    assert_eq!(serde_json::from_slice::<Value>(&body).unwrap(), json!({"error": "too many invite downloads"}));
    // The page's lookups are not crowded out.
    assert_eq!(call(&router, Request::get(format!("/v1/invites/{code}")).body(Body::empty()).unwrap()).await.0, StatusCode::OK);
}

#[tokio::test]
async fn a_broker_with_no_optional_settings_still_invites() {
    let (_, router) = bare_router();
    let invite = create_invite(&router, json!({"circle": "member"})).await;
    assert_eq!(invite["https_link"], Value::Null);
    assert_eq!(invite.get("token"), None);
    let code = invite["code"].as_str().unwrap();
    let lookup = call(&router, Request::get(format!("/v1/invites/{code}")).body(Body::empty()).unwrap()).await.1;
    assert_eq!(lookup, json!({"valid": true, "expires_at": invite["expires_at"]}));
    assert_eq!(raw_get(&router, &format!("/invite/{code}/download/mac"), None).await.0, StatusCode::NOT_FOUND);
    let gus = HttpIdentity::new("gus-phone");
    join_with(&router, &gus, code).await;
}

#[tokio::test]
async fn the_invitation_page_runs_only_its_own_script() {
    let (_, router) = bare_router();
    let (status, headers, body) = raw_get(&router, "/invite/7Gx2kQ9mPz4LwT1vRb8N", None).await;
    assert_eq!(status, StatusCode::OK);
    let html = String::from_utf8(body).unwrap();
    let csp = headers["content-security-policy"].to_str().unwrap().to_string();
    use base64::Engine as _;
    use sha2::Digest as _;
    let scripts: Vec<&str> = super::inline_scripts(&html).collect();
    assert_eq!(scripts.len(), 1);
    let hash = base64::engine::general_purpose::STANDARD.encode(sha2::Sha256::digest(scripts[0].as_bytes()));
    assert!(csp.contains(&format!("script-src 'sha256-{hash}';")), "{csp}");
    for part in ["default-src 'none'", "connect-src 'self'", "img-src data:", "frame-ancestors 'none'", "base-uri 'none'"] {
        assert!(csp.contains(part), "{part}: {csp}");
    }
    assert!(!csp.contains("unsafe-eval") && !csp.contains("https:"), "{csp}");
    assert_eq!(headers["cache-control"], "no-store");
    assert_eq!(headers["referrer-policy"], "no-referrer");
    assert_eq!(headers["x-frame-options"], "DENY");
    // Every string of the page in English, Russian and Ukrainian.
    for key in ["installFor:", "installIos:", "iosNone:", "usedTitle:", "usedText:", "noteAndroid:", "others:"] {
        assert_eq!(html.matches(key).count(), 3, "{key}");
    }
}

#[test]
fn the_server_admin_page_has_the_ready_message_in_three_languages() {
    let html = include_str!("../web/server-admin.html");
    for key in ["messageTitle:", "copyMessage:", "messageNote:", "messageContact:", "messageNoLinkNote:", "messageLanguage:"] {
        assert_eq!(html.matches(key).count(), 3, "{key}");
    }
    // The templates and the Baukode's note name the clients' own button, in each language.
    for button in ["“I Have an Invitation”", "«У меня есть приглашение»", "«У мене є запрошення»"] {
        assert_eq!(html.matches(button).count(), 3, "{button}");
    }
    assert!(!html.contains("testflight"));
    let page = include_str!("../web/invite.html");
    assert!(!page.contains("testflight"));
}

/// What the figures hold is checked by `node --test Server/web/test/*.test.js`.
#[test]
fn the_pages_draw_a_baukode_of_an_invitation_in_three_languages() {
    let encoder = |html: &'static str| {
        let (_, rest) = html.split_once("// <baukode>").expect("the encoder starts");
        rest.split_once("// </baukode>").expect("the encoder ends").0
    };
    let admin = include_str!("../web/server-admin.html");
    let invite = include_str!("../web/invite.html");
    assert_eq!(encoder(admin), encoder(invite));
    for key in ["baukodeLabel:", "baukodeNote:", "qrLabel:", "qrNote:"] {
        assert_eq!(admin.matches(key).count(), 3, "{key}");
    }
    for key in ["carryApp:", "carryAppLabel:", "carryNoApp:", "carryPage:", "carryPageLabel:", "carryHasApp:"] {
        assert_eq!(invite.matches(key).count(), 3, "{key}");
    }
}
