// We's signed member list (schema 34) over HTTP: docs/protocol.md "We's signed member list". Included
// into `http::tests` after http_groups_tests.rs, whose setup (the server admin, Alice, Bob, Carol,
// Dave and the bot Wika) and signing helpers it shares.

/// An unsigned We document listing `members` (sorted by bytes), by `admin`.
fn we_draft(admin: &HttpIdentity, revision: i64, previous: &str, members: &[&HttpIdentity]) -> GroupDocument {
    let mut members: Vec<String> = members.iter().map(|member| member.account_id.clone()).collect();
    members.sort();
    GroupDocument {
        group_id: "we".to_string(),
        revision,
        previous: previous.to_string(),
        admin_account_id: admin.account_id.clone(),
        title: "We".to_string(),
        archived: false,
        members,
        bot_account_id: None,
        issued_at: 1_792_700_000_000 + revision,
        signature: String::new(),
    }
}

async fn put_we_document(router: &Router, signer: &HttpIdentity, document: &GroupDocument) -> (StatusCode, Value) {
    let body = json!({ "document": document }).to_string();
    call(router, signer.request("PUT", "/v1/we/document", &body)).await
}

async fn we_of(router: &Router, device: &HttpIdentity) -> Value {
    let (status, body) = call(router, device.request("GET", "/v1/we", "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body
}

fn we_member_ids(we: &Value) -> Vec<String> {
    we["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|member| member["account_id"].as_str().unwrap().to_string())
        .collect()
}

fn sorted_ids(people: &[&HttpIdentity]) -> Vec<String> {
    let mut ids: Vec<String> = people.iter().map(|person| person.account_id.clone()).collect();
    ids.sort();
    ids
}

#[tokio::test]
async fn the_admin_signs_wes_members_and_the_broker_checks_the_document() {
    let g = groups_setup("we-signed-document").await;
    join_we(&g.broker, &[&g.alice, &g.bob, &g.carol]);

    // Before the first signed list: no document, We is the admin's list; only the admin is the
    // manager and sees the list it signs.
    let alice_we = we_of(&g.router, &g.alice).await;
    assert_eq!(alice_we["document"], Value::Null);
    assert_eq!(alice_we["manager"], json!(false));
    assert!(alice_we.get("list").is_none(), "{alice_we}");
    assert_eq!(alice_we["admin"]["account_id"], json!(g.admin.account_id));
    let admin_we = we_of(&g.router, &g.admin).await;
    assert_eq!(admin_we["member"], json!(false));
    assert_eq!(admin_we["manager"], json!(true));
    assert_eq!(admin_we["members"], json!([]));
    let mut listed: Vec<String> = admin_we["list"]
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| entry["account_id"].as_str().unwrap().to_string())
        .collect();
    listed.sort();
    assert_eq!(listed, sorted_ids(&[&g.alice, &g.bob, &g.carol]));
    let outsider = we_of(&g.router, &g.dave).await;
    assert_eq!(outsider["admin"], Value::Null, "{outsider}");
    assert_eq!(outsider["document"], Value::Null);

    let first = signed_by(&g.admin, we_draft(&g.admin, 1, "", &[&g.alice, &g.bob]));
    // Only the server admin signs, and only in its own name, under its own key.
    let (status, body) = put_we_document(&g.router, &g.alice, &first).await;
    assert_eq!((status, body), (StatusCode::FORBIDDEN, error("only the server admin signs We's members")));
    let (status, body) = put_we_document(&g.router, &g.admin, &signed_by(&g.alice, we_draft(&g.alice, 1, "", &[&g.alice]))).await;
    assert_eq!(
        (status, body),
        (StatusCode::FORBIDDEN, error("the document's admin_account_id must be the server admin"))
    );
    let forged = signed_by(&g.alice, we_draft(&g.admin, 1, "", &[&g.alice, &g.bob]));
    assert_eq!(put_we_document(&g.router, &g.admin, &forged).await.0, StatusCode::UNAUTHORIZED);
    // The We document's shape.
    for (change, message) in [
        (json!({"group_id": "grp_0000000000000000000000"}), "the We document's group_id is we"),
        (json!({"title": "Family"}), "the We document's title is We"),
        (json!({"archived": true}), "We is never archived"),
        (json!({"bot_account_id": g.wika.account_id}), "We has no bot"),
        (json!({"previous": "abc"}), "previous is empty for revision 1 only"),
    ] {
        let mut value = serde_json::to_value(we_draft(&g.admin, 1, "", &[&g.alice])).unwrap();
        for (key, field) in change.as_object().unwrap() {
            value[key] = field.clone();
        }
        let document: GroupDocument = serde_json::from_value(value).unwrap();
        let (status, body) = put_we_document(&g.router, &g.admin, &signed_by(&g.admin, document)).await;
        assert_eq!((status, body), (StatusCode::BAD_REQUEST, error(message)), "{change}");
    }
    // Members are people of the server who may be in We.
    let (status, body) =
        put_we_document(&g.router, &g.admin, &signed_by(&g.admin, we_draft(&g.admin, 1, "", &[&g.alice, &g.wika]))).await;
    assert_eq!((status, body), (StatusCode::BAD_REQUEST, error("bots cannot join We")));
    // A chain starts at revision 1.
    let (status, body) = put_we_document(
        &g.router,
        &g.admin,
        &signed_by(&g.admin, we_draft(&g.admin, 2, &hash_of(&first), &[&g.alice])),
    )
    .await;
    assert_eq!((status, body), (StatusCode::CONFLICT, error("we revision conflict")));

    let (status, body) = put_we_document(&g.router, &g.admin, &first).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["document"], serde_json::to_value(&first).unwrap());
    assert_eq!(body["manager"], json!(true));
    // A retry is answered as it was; another list under a taken revision lost the race.
    assert_eq!(put_we_document(&g.router, &g.admin, &first).await.0, StatusCode::OK);
    let rival = signed_by(&g.admin, we_draft(&g.admin, 1, "", &[&g.alice]));
    assert_eq!(
        put_we_document(&g.router, &g.admin, &rival).await,
        (StatusCode::CONFLICT, error("we revision conflict"))
    );
    let skipped = signed_by(&g.admin, we_draft(&g.admin, 3, &hash_of(&first), &[&g.alice]));
    assert_eq!(put_we_document(&g.router, &g.admin, &skipped).await.0, StatusCode::CONFLICT);
    let off_chain = signed_by(&g.admin, we_draft(&g.admin, 2, &hash_of(&rival), &[&g.alice]));
    assert_eq!(put_we_document(&g.router, &g.admin, &off_chain).await.0, StatusCode::CONFLICT);

    // Members see the signed list and the admin's keys to check it.
    let alice_we = we_of(&g.router, &g.alice).await;
    assert_eq!(alice_we["document"], serde_json::to_value(&first).unwrap());
    assert!(alice_we["admin"]["signing_public_key"].is_string(), "{alice_we}");
    assert!(alice_we["after_sequence"].is_i64(), "{alice_we}");

    // We may list nobody.
    let empty = signed_by(&g.admin, we_draft(&g.admin, 2, &hash_of(&first), &[]));
    let (status, body) = put_we_document(&g.router, &g.admin, &empty).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(we_of(&g.router, &g.alice).await["member"], json!(false));
    let _ = std::fs::remove_dir_all(&g.dir);
}

#[tokio::test]
async fn we_is_whoever_both_the_admins_list_and_the_signed_list_name() {
    let g = groups_setup("we-signed-delivery").await;
    join_we(&g.broker, &[&g.alice, &g.bob, &g.carol]);
    let first = signed_by(&g.admin, we_draft(&g.admin, 1, "", &[&g.alice, &g.bob]));
    assert_eq!(put_we_document(&g.router, &g.admin, &first).await.0, StatusCode::OK);

    // Carol is on the admin's list, but not yet on a signed one: she is not in We.
    assert_eq!(we_of(&g.router, &g.carol).await["member"], json!(false));
    assert_eq!(we_member_ids(&we_of(&g.router, &g.alice).await), {
        let mut ids = sorted_ids(&[&g.alice, &g.bob]);
        ids.sort_by_key(|id| if *id == g.alice.account_id { "Alice" } else { "Bob" });
        ids
    });
    let (status, body) = send_we(
        &g.router,
        &g.alice,
        vec![
            we_copy(&g.alice, &g.alice, "signed-1-alice"),
            we_copy(&g.alice, &g.bob, "signed-1-bob"),
            we_copy(&g.alice, &g.carol, "signed-1-carol"),
        ],
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["rejected"][0]["recipient_account_id"], json!(g.carol.account_id));
    assert_eq!(body["rejected"][0]["error"], json!("not a member of We"));
    assert_eq!(body["missing_account_ids"], json!([]));
    let (status, body) = send_we(&g.router, &g.carol, vec![we_copy(&g.carol, &g.alice, "signed-1-from-carol")]).await;
    assert_eq!((status, body), (StatusCode::FORBIDDEN, error("only members of We can write to it")));

    // The admin signs her in: she is.
    let second = signed_by(&g.admin, we_draft(&g.admin, 2, &hash_of(&first), &[&g.alice, &g.bob, &g.carol]));
    assert_eq!(put_we_document(&g.router, &g.admin, &second).await.0, StatusCode::OK);
    assert_eq!(we_of(&g.router, &g.carol).await["member"], json!(true));
    let (_, body) = send_we(&g.router, &g.alice, vec![we_copy(&g.alice, &g.alice, "signed-2-alice")]).await;
    let mut missing: Vec<String> =
        serde_json::from_value(body["missing_account_ids"].clone()).unwrap();
    missing.sort();
    assert_eq!(missing, sorted_ids(&[&g.bob, &g.carol]));

    // Off the admin's list, Bob is out at once, though the signed list still names him.
    let path = format!("/v1/server-admin/we/members/{}", g.bob.account_id);
    let (status, body) = call(&g.router, g.admin.request("DELETE", &path, "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(we_of(&g.router, &g.bob).await["member"], json!(false));
    let (_, body) = send_we(&g.router, &g.alice, vec![we_copy(&g.alice, &g.bob, "signed-3-bob")]).await;
    assert_eq!(body["rejected"][0]["error"], json!("not a member of We"));
    let _ = std::fs::remove_dir_all(&g.dir);
}

#[tokio::test]
async fn the_admin_hears_when_its_list_changes_and_members_when_a_list_is_signed() {
    let g = groups_setup("we-signed-signals").await;
    assert_eq!(groups_revision(&g.router, &g.admin).await, Value::Null);
    // Server Admin's list changes: the admin's groups revision goes up, so its client signs.
    let path = format!("/v1/server-admin/we/members/{}", g.alice.account_id);
    let (status, body) = call(&g.router, g.admin.request("PUT", &path, "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(groups_revision(&g.router, &g.admin).await, json!(1));
    let body = json!({ "account_ids": [g.alice.account_id, g.bob.account_id] }).to_string();
    let (status, _) = call(&g.router, g.admin.request("PUT", "/v1/server-admin/we/members", &body)).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(groups_revision(&g.router, &g.admin).await, json!(2));
    assert_eq!(groups_revision(&g.router, &g.alice).await, Value::Null, "members hear only signed lists");

    // A signed list: the admin and everyone it or the one before names.
    let first = signed_by(&g.admin, we_draft(&g.admin, 1, "", &[&g.alice, &g.bob]));
    assert_eq!(put_we_document(&g.router, &g.admin, &first).await.0, StatusCode::OK);
    assert_eq!(groups_revision(&g.router, &g.admin).await, json!(3));
    assert_eq!(groups_revision(&g.router, &g.alice).await, json!(1));
    assert_eq!(groups_revision(&g.router, &g.bob).await, json!(1));
    let second = signed_by(&g.admin, we_draft(&g.admin, 2, &hash_of(&first), &[&g.alice]));
    assert_eq!(put_we_document(&g.router, &g.admin, &second).await.0, StatusCode::OK);
    assert_eq!(groups_revision(&g.router, &g.bob).await, json!(2), "Bob left the signed list");
    assert_eq!(groups_revision(&g.router, &g.carol).await, Value::Null);

    // An outer account cannot be signed in, as it cannot be listed.
    g.broker.set_account_circle(&g.dave.account_id, "outer").unwrap();
    let third = signed_by(&g.admin, we_draft(&g.admin, 3, &hash_of(&second), &[&g.alice, &g.dave]));
    assert_eq!(
        put_we_document(&g.router, &g.admin, &third).await,
        (StatusCode::BAD_REQUEST, error("outer accounts cannot join We"))
    );
    let _ = std::fs::remove_dir_all(&g.dir);
}

#[tokio::test]
async fn a_we_file_is_read_by_we_as_both_lists_name_it() {
    let g = groups_setup("we-signed-files").await;
    join_we(&g.broker, &[&g.alice, &g.bob, &g.carol]);
    let first = signed_by(&g.admin, we_draft(&g.admin, 1, "", &[&g.alice, &g.bob]));
    assert_eq!(put_we_document(&g.router, &g.admin, &first).await.0, StatusCode::OK);
    let upload = json!({ "chat_id": "we", "ciphertext": encode_b64(&[7; 32]) }).to_string();
    let (status, file) = call(&g.router, g.alice.request("POST", "/v1/files", &upload)).await;
    assert_eq!(status, StatusCode::OK, "{file}");
    let file = file["file_id"].as_str().unwrap().to_string();
    assert_eq!(read_file(&g.router, &g.bob, &file).await, StatusCode::OK);
    assert_eq!(read_file(&g.router, &g.carol, &file).await, StatusCode::NOT_FOUND);
    let _ = std::fs::remove_dir_all(&g.dir);
}
