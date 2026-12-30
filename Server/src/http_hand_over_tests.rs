// Handing groups and We over to a new server admin, and We's chain of signed lists, over HTTP:
// docs/protocol.md "Handing over to a new admin" and "We's signed member list". Included into
// `http::tests` after http_we_signed_tests.rs, whose helpers (and http_groups_tests.rs's setup) it
// shares.

/// The same database under a broker whose TAO_ADMIN_ACCOUNT_ID names `admin`: the operator changed
/// the server admin and restarted.
fn with_new_admin(g: &Groups, admin: &HttpIdentity) -> (std::sync::Arc<Broker>, Router) {
    let broker = std::sync::Arc::new(
        Broker::new_persistent(g.database())
            .unwrap()
            .with_admin_account_id(Some(&admin.account_id))
            .with_group_bot_account_id(Some(&g.wika.account_id)),
    );
    let router = super::router_with_broker(broker.clone());
    (broker, router)
}

/// The next revision of `previous`, naming `new_admin`, unsigned: what an earlier admin hands over.
fn hand_over_draft(previous: &GroupDocument, new_admin: &HttpIdentity) -> GroupDocument {
    GroupDocument {
        revision: previous.revision + 1,
        previous: hash_of(previous),
        admin_account_id: new_admin.account_id.clone(),
        issued_at: previous.issued_at + 1,
        signature: String::new(),
        ..previous.clone()
    }
}

#[tokio::test]
async fn we_revisions_are_the_signed_lists_an_account_may_see() {
    let g = groups_setup("we-revisions").await;
    join_we(&g.broker, &[&g.alice, &g.bob, &g.carol]);
    let first = signed_by(&g.admin, we_draft(&g.admin, 1, "", &[&g.alice, &g.bob, &g.carol]));
    assert_eq!(put_we_document(&g.router, &g.admin, &first).await.0, StatusCode::OK);
    let second = signed_by(&g.admin, we_draft(&g.admin, 2, &hash_of(&first), &[&g.alice, &g.bob]));
    assert_eq!(put_we_document(&g.router, &g.admin, &second).await.0, StatusCode::OK);
    let third = signed_by(&g.admin, we_draft(&g.admin, 3, &hash_of(&second), &[&g.alice, &g.bob, &g.dave]));
    join_we(&g.broker, &[&g.dave]);
    assert_eq!(put_we_document(&g.router, &g.admin, &third).await.0, StatusCode::OK);

    let revisions = |body: &Value| -> Vec<i64> {
        body["revisions"]
            .as_array()
            .unwrap()
            .iter()
            .map(|entry| entry["revision"].as_i64().unwrap())
            .collect()
    };
    // A member and the admin see the whole chain, each list with its after_sequence.
    let (status, alice) = call(&g.router, g.alice.request("GET", "/v1/we/revisions", "")).await;
    assert_eq!(status, StatusCode::OK, "{alice}");
    assert_eq!(revisions(&alice), vec![1, 2, 3]);
    assert!(alice["revisions"][0]["after_sequence"].is_i64(), "{alice}");
    assert_eq!(alice["revisions"][1]["signature"], json!(second.signature));
    let (_, admin) = call(&g.router, g.admin.request("GET", "/v1/we/revisions", "")).await;
    assert_eq!(revisions(&admin), vec![1, 2, 3]);
    // Carol, taken off by revision 2, sees up to it; Wika, never listed, sees nothing.
    let (_, carol) = call(&g.router, g.carol.request("GET", "/v1/we/revisions", "")).await;
    assert_eq!(revisions(&carol), vec![1, 2]);
    let (status, wika) = call(&g.router, g.wika.request("GET", "/v1/we/revisions", "")).await;
    assert_eq!((status, revisions(&wika)), (StatusCode::OK, vec![]));
    // Unsigned, it is refused like any signed route.
    let unsigned = Request::get("/v1/we/revisions").body(Body::empty()).unwrap();
    assert_eq!(call(&g.router, unsigned).await.0, StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn an_earlier_admin_hands_its_groups_and_we_over_to_the_new_one() {
    let g = groups_setup("hand-over").await;
    let group_id = new_group_id("handover");
    // The admin manages a group it is not in, and signed We.
    let first = create_group(&g, &group_id, &[&g.alice, &g.bob, &g.carol], Some(&g.wika)).await;
    join_we(&g.broker, &[&g.alice, &g.bob, &g.carol]);
    let we_first = signed_by(&g.admin, we_draft(&g.admin, 1, "", &[&g.alice, &g.bob, &g.carol]));
    assert_eq!(put_we_document(&g.router, &g.admin, &we_first).await.0, StatusCode::OK);
    // Carol leaves against revision 1.
    let (status, body) = leave(&g.router, &g.carol, &group_id, leave_statement(&g.carol, &g.carol, &group_id, 1)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert!(g.broker.pending_hand_overs().unwrap().groups.is_empty());

    // The operator makes Alice the server admin.
    let (broker, router) = with_new_admin(&g, &g.alice);
    let admin_revision = groups_revision(&router, &g.admin).await;
    let alice_revision = groups_revision(&router, &g.alice).await;
    assert!(!broker.note_pending_hand_overs().unwrap().is_empty());
    assert!(groups_revision(&router, &g.admin).await.as_i64() > admin_revision.as_i64());
    assert!(groups_revision(&router, &g.alice).await.as_i64() > alice_revision.as_i64());

    // Server Admin shows what waits for the previous admin.
    let pending = broker.pending_hand_overs().unwrap();
    assert_eq!(pending.groups.len(), 1);
    assert_eq!(pending.groups[0].chat_id, group_id);
    assert_eq!(pending.groups[0].admin_account_id, g.admin.account_id);
    assert_eq!(pending.groups[0].admin_display_name.as_deref(), Some("Admin"));
    assert_eq!(pending.groups[0].revision, 1);
    assert!(!pending.groups[0].admin_deleted);
    let pending_we = pending.we.clone().expect("We waits too");
    assert_eq!((pending_we.chat_id.as_str(), pending_we.revision), ("we", 1));

    // The previous admin is told, and still sees the group it is not in.
    let old = groups_of(&router, &g.admin).await;
    assert_eq!(old["manager"], json!(false));
    assert_eq!(old["hand_over"], json!([group_id]));
    assert_eq!(old["admin"]["account_id"], json!(g.alice.account_id));
    assert_eq!(old["groups"][0]["document"], serde_json::to_value(&first).unwrap());
    let new = groups_of(&router, &g.alice).await;
    assert_eq!(new["manager"], json!(true));
    assert!(new.get("hand_over").is_none(), "{new}");
    let old_we = we_of(&router, &g.admin).await;
    assert_eq!(old_we["hand_over"], json!(true));
    assert_eq!(old_we["manager"], json!(false));
    assert_eq!(old_we["document"], serde_json::to_value(&we_first).unwrap());
    assert_eq!(old_we["admin"]["account_id"], json!(g.alice.account_id));
    assert!(we_of(&router, &g.alice).await.get("hand_over").is_none());

    // Frozen: the new admin cannot change either before the hand-over.
    let frozen = signed_by(&g.alice, draft(&g.alice, &group_id, 2, &hash_of(&first), &[&g.alice, &g.bob], None));
    assert_eq!(
        put_group(&router, &g.alice, &frozen, &[]).await,
        (StatusCode::FORBIDDEN, error("another admin manages this group"))
    );
    let frozen_we = signed_by(&g.alice, we_draft(&g.alice, 2, &hash_of(&we_first), &[&g.alice]));
    assert_eq!(
        put_we_document(&router, &g.alice, &frozen_we).await,
        (StatusCode::FORBIDDEN, error("another admin signed We's members"))
    );

    // A hand-over changes only the admin and moves nobody in.
    let mut moves_in = hand_over_draft(&first, &g.alice);
    moves_in.members.push(g.dave.account_id.clone());
    moves_in.members.sort();
    let mut renamed = hand_over_draft(&first, &g.alice);
    renamed.title = "Ours now".to_string();
    let mut another_bot = hand_over_draft(&first, &g.alice);
    another_bot.bot_account_id = Some(g.dave.account_id.clone());
    for document in [moves_in, renamed, another_bot] {
        assert_eq!(
            put_group(&router, &g.admin, &signed_by(&g.admin, document), &[]).await,
            (StatusCode::BAD_REQUEST, error("a hand-over changes only the admin and moves nobody in"))
        );
    }
    let handed = signed_by(&g.admin, {
        let mut document = hand_over_draft(&first, &g.alice);
        document.members.retain(|member| *member != g.carol.account_id);
        document
    });
    assert_eq!(
        put_group(&router, &g.admin, &handed, &[&g.carol]).await,
        (StatusCode::BAD_REQUEST, error("a hand-over changes only the admin and moves nobody in"))
    );
    // Carol left against revision 1: listing her again is refused as for any revision.
    let with_carol = signed_by(&g.admin, hand_over_draft(&first, &g.alice));
    assert_eq!(
        put_group(&router, &g.admin, &with_carol, &[]).await,
        (StatusCode::CONFLICT, error("member left; list it in readd to add back"))
    );
    // Only the previous admin's key signs it; nobody else hands over.
    let by_alice = signed_by(&g.alice, {
        let mut document = hand_over_draft(&first, &g.alice);
        document.members.retain(|member| *member != g.carol.account_id);
        document
    });
    assert_eq!(put_group(&router, &g.admin, &by_alice, &[]).await.0, StatusCode::UNAUTHORIZED);
    assert_eq!(
        put_group(&router, &g.bob, &handed, &[]).await,
        (StatusCode::FORBIDDEN, error("only the server admin manages groups"))
    );
    // To another admin than the server's: refused.
    let to_bob = signed_by(&g.admin, {
        let mut document = hand_over_draft(&first, &g.bob);
        document.members.retain(|member| *member != g.carol.account_id);
        document
    });
    assert_eq!(
        put_group(&router, &g.admin, &to_bob, &[]).await,
        (StatusCode::FORBIDDEN, error("the group's admin_account_id must be the server admin"))
    );

    let (status, body) = put_group(&router, &g.admin, &handed, &[]).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["document"], serde_json::to_value(&handed).unwrap());
    // A retry is answered as it was.
    assert_eq!(put_group(&router, &g.admin, &handed, &[]).await.0, StatusCode::OK);
    // The group is Alice's now: she changes it, the previous admin no longer does.
    let next = signed_by(&g.alice, {
        let mut document = draft(&g.alice, &group_id, 3, &hash_of(&handed), &[&g.alice, &g.bob, &g.dave], Some(&g.wika));
        document.issued_at = handed.issued_at + 1;
        document
    });
    let (status, body) = put_group(&router, &g.alice, &next, &[]).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert!(groups_of(&router, &g.admin).await.get("hand_over").is_none());
    let chain = {
        let path = format!("/v1/groups/{group_id}/revisions");
        let (status, body) = call(&router, g.bob.request("GET", &path, "")).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        body
    };
    assert_eq!(chain["revisions"][1]["admin_account_id"], json!(g.alice.account_id));

    // We likewise: only the previous admin's hand-over, then the new admin's lists.
    let mut we_moves_in = hand_over_draft(&we_first, &g.alice);
    we_moves_in.members.push(g.dave.account_id.clone());
    we_moves_in.members.sort();
    assert_eq!(
        put_we_document(&router, &g.admin, &signed_by(&g.admin, we_moves_in)).await,
        (StatusCode::BAD_REQUEST, error("a hand-over changes only the admin and moves nobody in"))
    );
    let we_handed = signed_by(&g.admin, hand_over_draft(&we_first, &g.alice));
    let (status, body) = put_we_document(&router, &g.admin, &we_handed).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["hand_over"], Value::Null, "{body}");
    assert_eq!(put_we_document(&router, &g.admin, &we_handed).await.0, StatusCode::OK);
    let we_next = signed_by(&g.alice, we_draft(&g.alice, 3, &hash_of(&we_handed), &[&g.alice, &g.bob]));
    let (status, body) = put_we_document(&router, &g.alice, &we_next).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert!(we_of(&router, &g.admin).await.get("hand_over").is_none());

    // Nothing waits any more.
    let pending = broker.pending_hand_overs().unwrap();
    assert!(pending.groups.is_empty() && pending.we.is_none(), "{pending:?}");
    assert!(broker.note_pending_hand_overs().unwrap().is_empty());
}

#[tokio::test]
async fn a_deleted_previous_admin_leaves_its_groups_frozen() {
    let g = groups_setup("hand-over-deleted").await;
    let group_id = new_group_id("orphan");
    create_group(&g, &group_id, &[&g.alice, &g.bob], None).await;
    let (broker, router) = with_new_admin(&g, &g.alice);
    // The new admin deletes the previous one's account: nobody can hand the group over now.
    let path = format!("/v1/server-admin/accounts/{}", g.admin.account_id);
    let (status, body) = call(&router, g.alice.request("DELETE", &path, "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let pending = broker.pending_hand_overs().unwrap();
    assert_eq!(pending.groups.len(), 1);
    assert!(pending.groups[0].admin_deleted);
    assert_eq!(pending.groups[0].admin_display_name, None);
    assert!(broker.note_pending_hand_overs().unwrap().is_empty());
}
