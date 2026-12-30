// Groups (schema 33) over HTTP: docs/protocol.md "Groups", the broker's acceptance tests of
// docs/group-chats.md §5.8. Included into `http::tests`, so it shares that module's helpers (and
// those of http_security_tests.rs).

use crate::protocol::{GroupDocument, GroupLeaveStatement, SignedRequest, WeSendRequest};

/// The server admin; Alice (a phone and a Mac), Bob, Carol and Dave are people who never subscribed
/// to each other; Wika is the end-to-end bot TAO_GROUP_BOT_ACCOUNT_ID names.
struct Groups {
    dir: std::path::PathBuf,
    broker: std::sync::Arc<Broker>,
    router: Router,
    admin: HttpIdentity,
    alice: HttpIdentity,
    alice_mac: HttpIdentity,
    bob: HttpIdentity,
    carol: HttpIdentity,
    dave: HttpIdentity,
    wika: HttpIdentity,
}

impl Groups {
    fn database(&self) -> std::path::PathBuf {
        self.dir.join("broker.sqlite3")
    }

    fn messages(&self) -> i64 {
        count(&self.database(), "SELECT COUNT(*) FROM encrypted_messages", &[])
    }
}

async fn groups_setup(name: &str) -> Groups {
    let dir = security_dir(name);
    let admin = HttpIdentity::new("admin-mac");
    let wika = HttpIdentity::new("wika");
    let broker = std::sync::Arc::new(
        Broker::new_persistent(dir.join("broker.sqlite3"))
            .unwrap()
            .with_admin_account_id(Some(&admin.account_id))
            .with_group_bot_account_id(Some(&wika.account_id)),
    );
    let router = super::router_with_broker(broker.clone());
    register_named(&router, &admin, "Admin").await;
    let alice = HttpIdentity::new("alice-phone");
    register_named(&router, &alice, "Alice").await;
    let alice_mac = add_named_device(&router, &alice, "alice-mac", "Alice's Mac").await;
    let bob = HttpIdentity::new("bob-phone");
    register_named(&router, &bob, "Bob").await;
    let carol = HttpIdentity::new("carol-phone");
    register_named(&router, &carol, "Carol").await;
    let dave = HttpIdentity::new("dave-phone");
    register_named(&router, &dave, "Dave").await;
    register_named(&router, &wika, "Wika").await;
    declare_bot(&router, &wika).await;
    Groups { dir, broker, router, admin, alice, alice_mac, bob, carol, dave, wika }
}

async fn declare_bot(router: &Router, identity: &HttpIdentity) {
    let declared = json!({ "kind": "bot" }).to_string();
    let (status, body) =
        call(router, identity.request("PUT", "/v1/accounts/me/profile", &declared)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
}

/// A group id from `tag`: `grp_` and 22 base62 characters.
fn new_group_id(tag: &str) -> String {
    let mut random: String = tag.chars().filter(char::is_ascii_alphanumeric).collect();
    while random.len() < 22 {
        random.push('0');
    }
    random.truncate(22);
    format!("grp_{random}")
}

/// An unsigned revision listing `members` (sorted by bytes) and `bot`, by `admin`.
fn draft(
    admin: &HttpIdentity,
    group_id: &str,
    revision: i64,
    previous: &str,
    members: &[&HttpIdentity],
    bot: Option<&HttpIdentity>,
) -> GroupDocument {
    let mut members: Vec<String> = members.iter().map(|member| member.account_id.clone()).collect();
    members.sort();
    GroupDocument {
        group_id: group_id.to_string(),
        revision,
        previous: previous.to_string(),
        admin_account_id: admin.account_id.clone(),
        title: "Family".to_string(),
        archived: false,
        members,
        bot_account_id: bot.map(|bot| bot.account_id.clone()),
        issued_at: 1_792_600_000_000 + revision,
        signature: String::new(),
    }
}

/// `document` signed by `signer`'s key.
fn signed_by(signer: &HttpIdentity, mut document: GroupDocument) -> GroupDocument {
    document.signature = signer.sign(&crate::protocol::canonical_group_document(&document));
    document
}

/// The `previous` of the revision after `document`.
fn hash_of(document: &GroupDocument) -> String {
    crate::crypto::sha256_hex(crate::protocol::canonical_group_document(document).as_bytes())
}

async fn put_group(
    router: &Router,
    signer: &HttpIdentity,
    document: &GroupDocument,
    readd: &[&HttpIdentity],
) -> (StatusCode, Value) {
    let readd: Vec<&str> = readd.iter().map(|account| account.account_id.as_str()).collect();
    let body = json!({ "document": document, "readd": readd }).to_string();
    let path = format!("/v1/groups/{}", document.group_id);
    call(router, signer.request("PUT", &path, &body)).await
}

/// Makes the group with its first revision and answers that revision.
async fn create_group(
    g: &Groups,
    group_id: &str,
    members: &[&HttpIdentity],
    bot: Option<&HttpIdentity>,
) -> GroupDocument {
    let document = signed_by(&g.admin, draft(&g.admin, group_id, 1, "", members, bot));
    let (status, body) = put_group(&g.router, &g.admin, &document, &[]).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    document
}

/// `member`'s statement that it leaves `group_id` at `revision`, signed by `signer`'s key.
fn leave_statement(
    member: &HttpIdentity,
    signer: &HttpIdentity,
    group_id: &str,
    revision: i64,
) -> Value {
    let mut statement = GroupLeaveStatement {
        group_id: group_id.to_string(),
        account_id: member.account_id.clone(),
        revision,
        issued_at: 1_792_600_100_000,
        signature: String::new(),
    };
    statement.signature = signer.sign(&crate::protocol::canonical_group_leave(&statement));
    json!({ "statement": statement })
}

async fn leave(
    router: &Router,
    device: &HttpIdentity,
    group_id: &str,
    statement: Value,
) -> (StatusCode, Value) {
    let path = format!("/v1/groups/{group_id}/leave");
    call(router, device.request("POST", &path, &statement.to_string())).await
}

/// One sealed copy of a group message: an ordinary envelope whose signed `chat_id` is the group's.
fn group_copy(
    sender: &HttpIdentity,
    recipient: &HttpIdentity,
    message_id: &str,
    group_id: &str,
    push_behavior: Option<PushBehavior>,
) -> Value {
    let mut envelope: MessageEnvelope = serde_json::from_str(&sender.message(
        &recipient.account_id,
        message_id,
        push_behavior,
        None,
    ))
    .unwrap();
    envelope.chat_id = Some(group_id.to_string());
    envelope.envelope_signature = sender.sign(&canonical_message(&envelope));
    serde_json::to_value(envelope).unwrap()
}

async fn send_group(
    router: &Router,
    sender: &HttpIdentity,
    group_id: &str,
    copies: Vec<Value>,
) -> (StatusCode, Value) {
    let body = json!({ "copies": copies }).to_string();
    let path = format!("/v1/groups/{group_id}/messages");
    call(router, sender.request("POST", &path, &body)).await
}

async fn groups_of(router: &Router, device: &HttpIdentity) -> Value {
    let (status, body) = call(router, device.request("GET", "/v1/groups", "")).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body
}

async fn groups_revision(router: &Router, device: &HttpIdentity) -> Value {
    inbox_body(router, device).await.get("groups_revision").cloned().unwrap_or(Value::Null)
}

fn error(message: &str) -> Value {
    json!({ "error": message })
}

fn accepted_recipients(body: &Value) -> Vec<String> {
    body["accepted"]
        .as_array()
        .unwrap()
        .iter()
        .map(|copy| copy["recipient_account_id"].as_str().unwrap().to_string())
        .collect()
}

#[tokio::test]
async fn only_the_server_admin_makes_a_group_and_only_with_the_group_bot() {
    let g = groups_setup("groups-create").await;
    let group_id = new_group_id("family");
    assert!(server_info_capabilities(&g.router).await.contains(&json!("groups")));
    let (_, info) = call(&g.router, Request::get("/v1/server-info").body(Body::empty()).unwrap()).await;
    assert_eq!(
        info["group_bot"],
        json!({ "account_id": g.wika.account_id, "display_name": "Wika" })
    );

    // Not the admin: its own group, or the admin's document sent by someone else.
    let own = signed_by(&g.alice, draft(&g.alice, &group_id, 1, "", &[&g.alice, &g.bob], None));
    assert_eq!(
        put_group(&g.router, &g.alice, &own, &[]).await,
        (StatusCode::FORBIDDEN, error("only the server admin manages groups"))
    );
    let admins = signed_by(&g.admin, draft(&g.admin, &group_id, 1, "", &[&g.alice, &g.bob], None));
    assert_eq!(
        put_group(&g.router, &g.alice, &admins, &[]).await.0,
        StatusCode::FORBIDDEN
    );
    // The admin's route, someone else's signature; another admin named in the document.
    let forged = signed_by(&g.bob, draft(&g.admin, &group_id, 1, "", &[&g.alice, &g.bob], None));
    assert_eq!(
        put_group(&g.router, &g.admin, &forged, &[]).await,
        (StatusCode::UNAUTHORIZED, error("invalid signature"))
    );
    assert_eq!(
        put_group(&g.router, &g.admin, &own, &[]).await,
        (
            StatusCode::FORBIDDEN,
            error("the group's admin_account_id must be the server admin")
        )
    );
    // Who the document may name.
    for (document, expected) in [
        (
            draft(&g.admin, &group_id, 1, "", &[&g.alice, &g.bob], Some(&g.carol)),
            (StatusCode::BAD_REQUEST, error("only the group bot can join groups")),
        ),
        (
            draft(&g.admin, &group_id, 1, "", &[&g.alice, &g.wika], None),
            (StatusCode::BAD_REQUEST, error("bots go in bot_account_id")),
        ),
        (
            GroupDocument {
                members: {
                    let mut members = vec![g.alice.account_id.clone(), "nobody".to_string()];
                    members.sort();
                    members
                },
                ..draft(&g.admin, &group_id, 1, "", &[], None)
            },
            (StatusCode::NOT_FOUND, error("account not found")),
        ),
        (
            GroupDocument {
                title: "  ".to_string(),
                ..draft(&g.admin, &group_id, 1, "", &[&g.alice], None)
            },
            (
                StatusCode::BAD_REQUEST,
                error("title must be 1-120 characters, without control characters or line breaks"),
            ),
        ),
        (
            GroupDocument {
                title: "Family\narchived:true".to_string(),
                ..draft(&g.admin, &group_id, 1, "", &[&g.alice], None)
            },
            (
                StatusCode::BAD_REQUEST,
                error("title must be 1-120 characters, without control characters or line breaks"),
            ),
        ),
        (
            GroupDocument {
                members: {
                    let mut members = draft(&g.admin, &group_id, 1, "", &[&g.alice, &g.bob], None).members;
                    members.reverse();
                    members
                },
                ..draft(&g.admin, &group_id, 1, "", &[], None)
            },
            (
                StatusCode::BAD_REQUEST,
                error("members must be sorted by bytes, without repeats"),
            ),
        ),
        (
            draft(&g.admin, &group_id, 1, "", &[], None),
            (StatusCode::BAD_REQUEST, error("a group that is not archived has members")),
        ),
        (
            draft(&g.admin, &group_id, 2, &"0".repeat(64), &[&g.alice], None),
            (StatusCode::NOT_FOUND, error("group not found")),
        ),
        (
            draft(&g.admin, "grp_short", 1, "", &[&g.alice], None),
            (
                StatusCode::BAD_REQUEST,
                error("a group id is grp_ and 22 base62 characters"),
            ),
        ),
    ] {
        let document = signed_by(&g.admin, document);
        assert_eq!(put_group(&g.router, &g.admin, &document, &[]).await, expected, "{document:?}");
    }
    assert_eq!(count(&g.database(), "SELECT COUNT(*) FROM groups", &[]), 0);

    // The admin's revision 1 makes the group; the admin manages it without being in it.
    let first = signed_by(
        &g.admin,
        draft(&g.admin, &group_id, 1, "", &[&g.alice, &g.bob], Some(&g.wika)),
    );
    let (status, group) = put_group(&g.router, &g.admin, &first, &[]).await;
    assert_eq!(status, StatusCode::OK, "{group}");
    assert_eq!(group["group_id"], group_id);
    assert_eq!((&group["member"], &group["archived"]), (&json!(false), &json!(false)));
    assert_eq!(group["document"], serde_json::to_value(&first).unwrap());
    assert_eq!(group["leaves"], json!([]));
    assert_eq!(group["after_sequence"], 0);
    let named: Vec<&str> = group["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|member| member["account_id"].as_str().unwrap())
        .collect();
    let mut people = first.members.clone();
    people.extend([g.wika.account_id.clone(), g.admin.account_id.clone()]);
    assert_eq!(named, people);
    let wika = &group["members"][2];
    assert_eq!((&wika["kind"], &wika["display_name"]), (&json!("bot"), &json!("Wika")));
    assert_eq!(wika["signing_public_key"], g.wika.public_key());
    assert!(wika["key_bundle"].is_object() || wika["key_bundle"].is_null());

    // The same revision again is a retry; another revision 1 under the id is refused.
    assert_eq!(put_group(&g.router, &g.admin, &first, &[]).await, (StatusCode::OK, group.clone()));
    let other = signed_by(
        &g.admin,
        GroupDocument { title: "Other".to_string(), ..draft(&g.admin, &group_id, 1, "", &[&g.carol], None) },
    );
    assert_eq!(
        put_group(&g.router, &g.admin, &other, &[]).await,
        (StatusCode::CONFLICT, error("group exists"))
    );

    // Members see it; the bot too; nobody else.
    let (status, seen) = call(&g.router, g.bob.request("GET", &format!("/v1/groups/{group_id}"), "")).await;
    assert_eq!(status, StatusCode::OK, "{seen}");
    assert_eq!(seen["member"], true);
    assert_eq!(groups_of(&g.router, &g.wika).await["groups"][0]["member"], true);
    assert_eq!(
        call(&g.router, g.dave.request("GET", &format!("/v1/groups/{group_id}"), "")).await,
        (StatusCode::NOT_FOUND, error("group not found"))
    );
    let daves = groups_of(&g.router, &g.dave).await;
    assert_eq!(daves["groups"], json!([]));
    assert_eq!(daves["manager"], false);
    let admins = groups_of(&g.router, &g.admin).await;
    assert_eq!(admins["manager"], true);
    assert_eq!(admins["admin"]["account_id"], g.admin.account_id);
    assert_eq!(admins["admin"]["signing_public_key"], g.admin.public_key());
    assert_eq!(admins["groups"].as_array().unwrap().len(), 1);
    assert_eq!(daves["admin"]["account_id"], g.admin.account_id);
    std::fs::remove_dir_all(g.dir).unwrap();
}

#[tokio::test]
async fn a_server_trusted_bot_is_never_the_group_bot() {
    // SAFETY: every test that sets it sets the same value.
    unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
    let admin = HttpIdentity::new("admin");
    let alice = HttpIdentity::new("alice");
    let plain = Broker::new();
    let robot = plain.create_bot(Some("Robot".to_string())).unwrap();
    let broker = std::sync::Arc::new(
        plain
            .with_admin_account_id(Some(&admin.account_id))
            .with_group_bot_account_id(Some(&robot.account_id)),
    );
    let router = super::router_with_broker(broker);
    register_named(&router, &admin, "Admin").await;
    register_named(&router, &alice, "Alice").await;
    let (_, info) = call(&router, Request::get("/v1/server-info").body(Body::empty()).unwrap()).await;
    assert!(info.get("group_bot").is_none(), "{info}");
    let group_id = new_group_id("robots");
    let mut document = draft(&admin, &group_id, 1, "", &[&alice], None);
    document.bot_account_id = Some(robot.account_id.clone());
    let document = signed_by(&admin, document);
    assert_eq!(
        put_group(&router, &admin, &document, &[]).await,
        (StatusCode::BAD_REQUEST, error("only the group bot can join groups"))
    );
}

#[tokio::test]
async fn revisions_follow_each_other_and_a_race_has_one_winner() {
    let g = groups_setup("groups-revisions").await;
    let group_id = new_group_id("chain");
    let first = create_group(&g, &group_id, &[&g.alice, &g.bob], None).await;

    let wrong_previous = signed_by(&g.admin, draft(&g.admin, &group_id, 2, &"a".repeat(64), &[&g.alice], None));
    let skipped = signed_by(&g.admin, draft(&g.admin, &group_id, 3, &hash_of(&first), &[&g.alice], None));
    for document in [&wrong_previous, &skipped] {
        assert_eq!(
            put_group(&g.router, &g.admin, document, &[]).await,
            (StatusCode::CONFLICT, error("group revision conflict"))
        );
    }

    // Two edits of revision 1 at once: one becomes revision 2, the other must read it first.
    let rename = |title: &str| {
        signed_by(
            &g.admin,
            GroupDocument {
                title: title.to_string(),
                ..draft(&g.admin, &group_id, 2, &hash_of(&first), &[&g.alice, &g.bob], None)
            },
        )
    };
    let (one, two) = (rename("Family A"), rename("Family B"));
    let (first_answer, second_answer) = tokio::join!(
        put_group(&g.router, &g.admin, &one, &[]),
        put_group(&g.router, &g.admin, &two, &[])
    );
    let mut statuses = [first_answer.0, second_answer.0];
    statuses.sort();
    assert_eq!(statuses, [StatusCode::OK, StatusCode::CONFLICT]);
    let winner = if first_answer.0 == StatusCode::OK { &one } else { &two };
    let loser = if first_answer.0 == StatusCode::OK { &second_answer } else { &first_answer };
    assert_eq!(loser.1, error("group revision conflict"));

    // The chain, as a member sees it.
    let path = format!("/v1/groups/{group_id}/revisions");
    let (status, chain) = call(&g.router, g.bob.request("GET", &path, "")).await;
    assert_eq!(status, StatusCode::OK, "{chain}");
    let mut first_entry = serde_json::to_value(&first).unwrap();
    first_entry["after_sequence"] = json!(0);
    let mut winner_entry = serde_json::to_value(winner).unwrap();
    winner_entry["after_sequence"] = json!(0);
    assert_eq!(chain, json!({ "revisions": [first_entry, winner_entry], "leaves": [] }));
    assert_eq!(
        call(&g.router, g.dave.request("GET", &path, "")).await,
        (StatusCode::NOT_FOUND, error("group not found"))
    );
    std::fs::remove_dir_all(g.dir).unwrap();
}

#[tokio::test]
async fn a_member_leaves_by_its_own_signature_and_only_the_admin_brings_it_back() {
    let g = groups_setup("groups-leave").await;
    let group_id = new_group_id("leaving");
    let first = create_group(&g, &group_id, &[&g.alice, &g.bob, &g.carol], Some(&g.wika)).await;

    // Someone else's key, someone else's statement, a revision that is not the current one.
    assert_eq!(
        leave(&g.router, &g.bob, &group_id, leave_statement(&g.bob, &g.carol, &group_id, 1)).await,
        (StatusCode::UNAUTHORIZED, error("invalid signature"))
    );
    assert_eq!(
        leave(&g.router, &g.bob, &group_id, leave_statement(&g.carol, &g.carol, &group_id, 1)).await,
        (StatusCode::BAD_REQUEST, error("a member signs its own leave statement"))
    );
    assert_eq!(
        leave(&g.router, &g.bob, &group_id, leave_statement(&g.bob, &g.bob, &group_id, 2)).await,
        (StatusCode::CONFLICT, error("group revision conflict"))
    );
    assert_eq!(
        leave(&g.router, &g.dave, &group_id, leave_statement(&g.dave, &g.dave, &group_id, 1)).await,
        (StatusCode::NOT_FOUND, error("group not found"))
    );

    let statement = leave_statement(&g.bob, &g.bob, &group_id, 1);
    let (status, left) = leave(&g.router, &g.bob, &group_id, statement.clone()).await;
    assert_eq!(status, StatusCode::OK, "{left}");
    assert_eq!(left["member"], false);
    assert_eq!(left["leaves"], json!([statement["statement"]]));
    // Again: as it was.
    assert_eq!(leave(&g.router, &g.bob, &group_id, statement.clone()).await, (StatusCode::OK, left.clone()));
    let alices = groups_of(&g.router, &g.alice).await;
    assert_eq!(alices["groups"][0]["leaves"], json!([statement["statement"]]));
    assert_eq!(alices["groups"][0]["member"], true);

    // Bob is out: no copy for him, nothing from him.
    let (status, sent) = send_group(
        &g.router,
        &g.alice,
        &group_id,
        vec![
            group_copy(&g.alice, &g.alice, "to-alice", &group_id, None),
            group_copy(&g.alice, &g.bob, "to-bob", &group_id, None),
            group_copy(&g.alice, &g.carol, "to-carol", &group_id, None),
        ],
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{sent}");
    assert_eq!(
        sent["rejected"],
        json!([{ "message_id": "to-bob", "recipient_account_id": g.bob.account_id,
                 "error": "not a member of this group" }])
    );
    assert_eq!(sent["missing_account_ids"], json!([]));
    let before = g.messages();
    assert_eq!(
        send_group(&g.router, &g.bob, &group_id, vec![group_copy(&g.bob, &g.alice, "from-bob", &group_id, None)]).await,
        (StatusCode::FORBIDDEN, error("only members can write to this group"))
    );
    assert_eq!(g.messages(), before);

    // A revision that still lists Bob undoes his leave only when the admin says so.
    let again = signed_by(
        &g.admin,
        draft(&g.admin, &group_id, 2, &hash_of(&first), &[&g.alice, &g.bob, &g.carol], Some(&g.wika)),
    );
    assert_eq!(
        put_group(&g.router, &g.admin, &again, &[]).await,
        (StatusCode::CONFLICT, error("member left; list it in readd to add back"))
    );
    let (status, back) = put_group(&g.router, &g.admin, &again, &[&g.bob]).await;
    assert_eq!(status, StatusCode::OK, "{back}");
    assert_eq!(back["leaves"], json!([]));
    let (_, bobs) = call(&g.router, g.bob.request("GET", &format!("/v1/groups/{group_id}"), "")).await;
    assert_eq!(bobs["member"], true);
    // The chain keeps the leave, at the position it happened.
    let (_, chain) =
        call(&g.router, g.carol.request("GET", &format!("/v1/groups/{group_id}/revisions"), "")).await;
    assert_eq!(chain["leaves"].as_array().unwrap().len(), 1);
    assert_eq!(chain["leaves"][0]["account_id"], g.bob.account_id);
    assert_eq!(chain["leaves"][0]["after_sequence"], 0);

    // The admin, when in the group, leaves with a revision, not a statement.
    let with_admin = signed_by(
        &g.admin,
        draft(&g.admin, &group_id, 3, &hash_of(&again), &[&g.admin, &g.alice], None),
    );
    assert_eq!(put_group(&g.router, &g.admin, &with_admin, &[]).await.0, StatusCode::OK);
    assert_eq!(
        leave(&g.router, &g.admin, &group_id, leave_statement(&g.admin, &g.admin, &group_id, 3)).await,
        (StatusCode::BAD_REQUEST, error("the admin leaves with a revision without itself"))
    );
    std::fs::remove_dir_all(g.dir).unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_group_message_reaches_every_inbox_without_subscriptions_and_not_the_bot() {
    let g = groups_setup("groups-send").await;
    let group_id = new_group_id("send");
    create_group(&g, &group_id, &[&g.alice, &g.bob, &g.carol], Some(&g.wika)).await;
    let address = serve(&g.router).await;
    let live = open_live_socket(&g.router, address, &g.bob).await;

    // No subscription between any of them: being in the group is what lets them write.
    let copies = vec![
        group_copy(&g.alice, &g.alice, "m-alice", &group_id, None),
        group_copy(&g.alice, &g.bob, "m-bob", &group_id, None),
        group_copy(&g.alice, &g.carol, "m-carol", &group_id, None),
    ];
    let (status, sent) = send_group(&g.router, &g.alice, &group_id, copies.clone()).await;
    assert_eq!(status, StatusCode::OK, "{sent}");
    assert_eq!(
        accepted_recipients(&sent),
        [g.alice.account_id.as_str(), g.bob.account_id.as_str(), g.carol.account_id.as_str()]
    );
    let sequences: Vec<i64> = sent["accepted"]
        .as_array()
        .unwrap()
        .iter()
        .map(|copy| copy["server_sequence"].as_i64().unwrap())
        .collect();
    assert_eq!(sequences, [sequences[0], sequences[0] + 1, sequences[0] + 2]);
    // No copy for the bot, and the bot is never missing: it gets only what is addressed to it.
    assert_eq!((&sent["rejected"], &sent["missing_account_ids"]), (&json!([]), &json!([])));

    let delivered = next_json_frame(live).await;
    assert_eq!((&delivered["message_id"], &delivered["chat_id"]), (&json!("m-bob"), &json!(group_id)));
    for (device, message_id) in [(&g.bob, "m-bob"), (&g.carol, "m-carol"), (&g.alice_mac, "m-alice")] {
        let received = inbox_of(&g.router, device).await;
        assert_eq!(message_ids(&received), [message_id], "{}", device.device_id);
        assert_eq!(received[0]["chat_id"], group_id);
        assert!(received[0]["server_sequence"].as_i64().is_some());
    }
    assert!(inbox_of(&g.router, &g.alice).await.is_empty(), "not the device that wrote it");
    assert!(inbox_of(&g.router, &g.wika).await.is_empty());
    assert!(inbox_of(&g.router, &g.dave).await.is_empty());
    let (_, history) = call(&g.router, g.carol.request("GET", "/v1/history/carol-phone", "")).await;
    assert_eq!(history["messages"][0]["chat_id"], group_id);

    // The same copies again are stored once. People without a copy are named, the bot is not; a
    // copy addressed to the bot is taken, one for an outsider is not.
    let (_, again) = send_group(&g.router, &g.alice, &group_id, copies).await;
    assert_eq!(again["accepted"], sent["accepted"]);
    let (status, partial) = send_group(
        &g.router,
        &g.bob,
        &group_id,
        vec![
            group_copy(&g.bob, &g.wika, "ask-wika", &group_id, None),
            group_copy(&g.bob, &g.dave, "to-dave", &group_id, None),
        ],
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{partial}");
    assert_eq!(accepted_recipients(&partial), [g.wika.account_id.as_str()]);
    assert_eq!(
        partial["rejected"],
        json!([{ "message_id": "to-dave", "recipient_account_id": g.dave.account_id,
                 "error": "not a member of this group" }])
    );
    let mut missing = vec![g.alice.account_id.clone(), g.bob.account_id.clone(), g.carol.account_id.clone()];
    missing.sort();
    assert_eq!(partial["missing_account_ids"], json!(missing));
    assert_eq!(message_ids(&inbox_of(&g.router, &g.wika).await), ["ask-wika"]);

    // The bot writes to the group like anyone in it.
    let (status, answer) = send_group(
        &g.router,
        &g.wika,
        &group_id,
        vec![group_copy(&g.wika, &g.bob, "wika-answer", &group_id, None)],
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{answer}");

    // A copy whose signed chat is not this group, a direct copy, a copy with a broken signature.
    let other_group = group_copy(&g.alice, &g.bob, "other", &new_group_id("other"), None);
    let mut direct: Value = serde_json::from_str(&g.alice.message(&g.bob.account_id, "direct", None, None)).unwrap();
    for copy in [other_group, direct.clone()] {
        assert_eq!(
            send_group(&g.router, &g.alice, &group_id, vec![copy]).await,
            (StatusCode::BAD_REQUEST, error("chat_id_mismatch"))
        );
    }
    direct["chat_id"] = json!(group_id);
    assert_eq!(
        send_group(&g.router, &g.alice, &group_id, vec![direct]).await.0,
        StatusCode::UNAUTHORIZED
    );
    // Nor can a group copy go out as a direct message.
    let replay = group_copy(&g.alice, &g.bob, "replay", &group_id, None);
    assert_eq!(
        call(&g.router, g.alice.request("POST", "/v1/messages", &replay.to_string())).await,
        (StatusCode::BAD_REQUEST, error("chat_id_mismatch"))
    );
    // Shapes: a copy per recipient, the signer's own copies.
    let twice = vec![
        group_copy(&g.alice, &g.bob, "twice-1", &group_id, None),
        group_copy(&g.alice, &g.bob, "twice-2", &group_id, None),
    ];
    assert_eq!(
        send_group(&g.router, &g.alice, &group_id, twice).await,
        (StatusCode::BAD_REQUEST, error("a group takes one copy per recipient"))
    );
    assert_eq!(
        send_group(&g.router, &g.alice, &group_id, vec![group_copy(&g.bob, &g.carol, "not-hers", &group_id, None)]).await,
        (StatusCode::BAD_REQUEST, error("signed sender and every copy's sender must match"))
    );
    std::fs::remove_dir_all(g.dir).unwrap();
}

#[tokio::test]
async fn outsiders_and_archived_groups_write_nothing() {
    let g = groups_setup("groups-refuse").await;
    let group_id = new_group_id("refuse");
    let first = create_group(&g, &group_id, &[&g.alice, &g.bob], None).await;
    let before = g.messages();
    // Never in it: the group does not exist for Dave. The admin manages it, but is not in it.
    assert_eq!(
        send_group(&g.router, &g.dave, &group_id, vec![group_copy(&g.dave, &g.alice, "d", &group_id, None)]).await,
        (StatusCode::NOT_FOUND, error("group not found"))
    );
    assert_eq!(
        send_group(&g.router, &g.admin, &group_id, vec![group_copy(&g.admin, &g.alice, "a", &group_id, None)]).await,
        (StatusCode::FORBIDDEN, error("only members can write to this group"))
    );
    let unknown = new_group_id("unknown");
    assert_eq!(
        send_group(&g.router, &g.alice, &unknown, vec![group_copy(&g.alice, &g.bob, "u", &unknown, None)]).await,
        (StatusCode::NOT_FOUND, error("group not found"))
    );
    assert_eq!(g.messages(), before);

    // Archived, with nobody left in it: the members keep reading it, nobody writes.
    let archived = signed_by(
        &g.admin,
        GroupDocument {
            archived: true,
            ..draft(&g.admin, &group_id, 2, &hash_of(&first), &[&g.alice, &g.bob], None)
        },
    );
    let (status, group) = put_group(&g.router, &g.admin, &archived, &[]).await;
    assert_eq!(status, StatusCode::OK, "{group}");
    assert_eq!(group["archived"], true);
    assert_eq!(
        send_group(&g.router, &g.alice, &group_id, vec![group_copy(&g.alice, &g.bob, "late", &group_id, None)]).await,
        (StatusCode::FORBIDDEN, error("group is archived"))
    );
    assert_eq!(g.messages(), before);
    let emptied = signed_by(
        &g.admin,
        GroupDocument { archived: true, ..draft(&g.admin, &group_id, 3, &hash_of(&archived), &[], None) },
    );
    assert_eq!(put_group(&g.router, &g.admin, &emptied, &[]).await.0, StatusCode::OK);
    let (_, alices) = call(&g.router, g.alice.request("GET", &format!("/v1/groups/{group_id}"), "")).await;
    assert_eq!((&alices["member"], &alices["document"]["revision"]), (&json!(false), &json!(3)));
    std::fs::remove_dir_all(g.dir).unwrap();
}

#[tokio::test]
async fn a_group_file_is_uploaded_once_and_read_by_the_members_now() {
    // SAFETY: every test that sets it sets the same value.
    unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
    let g = groups_setup("groups-files").await;
    let group_id = new_group_id("files");
    create_group(&g, &group_id, &[&g.alice, &g.bob, &g.carol], Some(&g.wika)).await;

    let upload_raw = |device: &HttpIdentity, data: &[u8]| raw_upload(device, &group_id, data);
    let (status, stored) = call(&g.router, upload_raw(&g.alice, &[b'g'; 64])).await;
    assert_eq!(status, StatusCode::OK, "{stored}");
    let file_id = stored["file_id"].as_str().unwrap().to_string();
    assert!(
        g.dir.join("files").join(&g.alice.account_id).join("group").join(format!("{file_id}.enc")).exists()
    );
    let json_upload = json!({ "chat_id": group_id, "ciphertext": encode_b64(&[b'j'; 40]) }).to_string();
    let (status, second) = call(&g.router, g.bob.request("POST", "/v1/files", &json_upload)).await;
    assert_eq!(status, StatusCode::OK, "{second}");
    assert_eq!(
        count(&g.database(), "SELECT COUNT(*) FROM encrypted_files WHERE chat_id = ?1", &[&group_id]),
        2
    );

    let download = |device: &HttpIdentity| device.request("GET", &format!("/v1/files/{file_id}"), "");
    for reader in [&g.alice, &g.bob, &g.carol, &g.wika] {
        let response = g.router.clone().oneshot(download(reader)).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK, "{}", reader.device_id);
    }
    for outsider in [&g.dave, &g.admin] {
        assert_eq!(
            call(&g.router, download(outsider)).await,
            (StatusCode::NOT_FOUND, error("file not found"))
        );
    }
    // Uploading takes a member of a group that is open.
    assert_eq!(call(&g.router, upload_raw(&g.dave, &[1; 40])).await.1, error("group not found"));

    // Bob leaves: what he did not fetch he no longer can, nor upload; Alice still reads her file.
    let (status, _) = leave(&g.router, &g.bob, &group_id, leave_statement(&g.bob, &g.bob, &group_id, 1)).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        call(&g.router, download(&g.bob)).await,
        (StatusCode::NOT_FOUND, error("file not found"))
    );
    assert_eq!(
        call(&g.router, upload_raw(&g.bob, &[1; 40])).await,
        (StatusCode::FORBIDDEN, error("only members can write to this group"))
    );
    let response = g.router.clone().oneshot(download(&g.alice)).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);

    // A server-trusted bot's file routes never take a group.
    let robot = g.broker.create_bot(Some("Robot".to_string())).unwrap();
    let token_upload = Request::post(format!("/v1/bot-api/files/raw/{group_id}"))
        .header("authorization", format!("Bearer {}", robot.token))
        .body(Body::from(vec![1_u8; 40]))
        .unwrap();
    assert_eq!(call(&g.router, token_upload).await.0, StatusCode::BAD_REQUEST);
    std::fs::remove_dir_all(g.dir).unwrap();
}

#[tokio::test]
async fn copy_signatures_are_checked_with_the_database_unlocked() {
    let g = groups_setup("groups-unlocked").await;
    let group_id = new_group_id("unlocked");
    create_group(&g, &group_id, &[&g.alice, &g.bob, &g.carol], None).await;
    let signed = |device: &HttpIdentity| SignedRequest {
        v2_query: None,
        v3: None,
        account_id: device.account_id.clone(),
        device_id: device.device_id.clone(),
        timestamp: 0,
        nonce: String::new(),
        signature: String::new(),
    };
    let copies: Vec<MessageEnvelope> = [&g.alice, &g.bob, &g.carol]
        .iter()
        .map(|recipient| {
            serde_json::from_value(group_copy(&g.alice, recipient, &format!("held-{}", recipient.device_id), &group_id, None))
                .unwrap()
        })
        .collect();

    // Alice's send stops inside its signature checks...
    let (reached, release) = g.broker.copy_check_gate.arm();
    let sender = {
        let broker = g.broker.clone();
        let alice = signed(&g.alice);
        let group_id = group_id.clone();
        std::thread::spawn(move || broker.send_group(&alice, &group_id, WeSendRequest { copies }))
    };
    reached.recv_timeout(Duration::from_secs(10)).expect("the send reaches its checks");

    // ...and meanwhile Bob reads his groups and sends to the group himself: nothing waits for her.
    let (done, finished) = std::sync::mpsc::channel();
    {
        let broker = g.broker.clone();
        let bob = signed(&g.bob);
        let group_id = group_id.clone();
        let copy: MessageEnvelope =
            serde_json::from_value(group_copy(&g.bob, &g.carol, "meanwhile", &group_id, None)).unwrap();
        std::thread::spawn(move || {
            let groups = broker.groups(&bob).map(|groups| groups.groups.len());
            let sent = broker
                .send_group(&bob, &group_id, WeSendRequest { copies: vec![copy] })
                .map(|(response, _)| response.accepted.len());
            let _ = done.send((groups.ok(), sent.ok()));
        });
    }
    let parallel = finished.recv_timeout(Duration::from_secs(10));
    release.send(()).unwrap();
    assert_eq!(parallel, Ok((Some(1), Some(1))), "a parallel request did not wait");
    let (response, deliveries) = sender.join().unwrap().unwrap();
    assert_eq!(response.accepted.len(), 3);
    assert_eq!(deliveries.len(), 3);
    std::fs::remove_dir_all(g.dir).unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_groups_revision_grows_for_everyone_a_change_touches() {
    let g = groups_setup("groups-revision").await;
    let group_id = new_group_id("revision");
    let address = serve(&g.router).await;
    let live = open_live_socket_with(&g.router, address, &g.alice, "groups=1&").await;
    for device in [&g.alice, &g.bob, &g.admin] {
        assert_eq!(groups_revision(&g.router, device).await, Value::Null, "absent before any change");
    }

    let first = create_group(&g, &group_id, &[&g.alice, &g.bob], None).await;
    assert_eq!(next_json_frame(live).await, json!({ "type": "groups", "revision": 1 }));
    for (device, revision) in [(&g.alice, json!(1)), (&g.alice_mac, json!(1)), (&g.bob, json!(1)), (&g.admin, json!(1)), (&g.carol, Value::Null)] {
        assert_eq!(groups_revision(&g.router, device).await, revision, "{}", device.device_id);
    }
    assert_eq!(groups_of(&g.router, &g.alice).await["revision"], 1);

    // Bob out, Carol in.
    let second = signed_by(&g.admin, draft(&g.admin, &group_id, 2, &hash_of(&first), &[&g.alice, &g.carol], None));
    assert_eq!(put_group(&g.router, &g.admin, &second, &[]).await.0, StatusCode::OK);
    for (device, revision) in [(&g.alice, 2), (&g.bob, 2), (&g.carol, 1), (&g.admin, 2)] {
        assert_eq!(groups_revision(&g.router, device).await, json!(revision), "{}", device.device_id);
    }
    // Carol leaves: everyone still in it and the admin hear of it, Bob no longer.
    let (status, _) = leave(&g.router, &g.carol, &group_id, leave_statement(&g.carol, &g.carol, &group_id, 2)).await;
    assert_eq!(status, StatusCode::OK);
    for (device, revision) in [(&g.alice, 3), (&g.bob, 2), (&g.carol, 2), (&g.admin, 3)] {
        assert_eq!(groups_revision(&g.router, device).await, json!(revision), "{}", device.device_id);
    }
    // A socket that asks gets the revision on connect too.
    let live = open_live_socket_with(&g.router, address, &g.alice_mac, "groups=1&").await;
    assert_eq!(next_json_frame(live).await, json!({ "type": "groups", "revision": 3 }));

    // A former member sees the revision that removed it, and the chain up to it, nothing later.
    let third = signed_by(
        &g.admin,
        GroupDocument { title: "Renamed".to_string(), ..draft(&g.admin, &group_id, 3, &hash_of(&second), &[&g.alice], None) },
    );
    assert_eq!(put_group(&g.router, &g.admin, &third, &[]).await.0, StatusCode::OK);
    let bobs = groups_of(&g.router, &g.bob).await;
    assert_eq!(bobs["groups"][0]["member"], false);
    assert_eq!(bobs["groups"][0]["document"], serde_json::to_value(&second).unwrap());
    let (_, chain) = call(&g.router, g.bob.request("GET", &format!("/v1/groups/{group_id}/revisions"), "")).await;
    let revisions: Vec<i64> = chain["revisions"].as_array().unwrap().iter().map(|r| r["revision"].as_i64().unwrap()).collect();
    assert_eq!(revisions, [1, 2]);
    assert_eq!(chain["leaves"], json!([]));
    // Carol left against revision 2, which revision 3 replaced: she sees revision 3 and her leave.
    let (_, carols) = call(&g.router, g.carol.request("GET", &format!("/v1/groups/{group_id}"), "")).await;
    assert_eq!((&carols["member"], &carols["document"]["revision"]), (&json!(false), &json!(3)));
    let (_, chain) = call(&g.router, g.carol.request("GET", &format!("/v1/groups/{group_id}/revisions"), "")).await;
    assert_eq!(chain["leaves"][0]["account_id"], g.carol.account_id);

    // A deleted account leaves its groups at once; those still in them hear of it.
    let before = groups_revision(&g.router, &g.alice).await.as_i64().unwrap();
    let fourth = signed_by(&g.admin, draft(&g.admin, &group_id, 4, &hash_of(&third), &[&g.alice, &g.dave], None));
    assert_eq!(put_group(&g.router, &g.admin, &fourth, &[]).await.0, StatusCode::OK);
    g.broker.delete_account(&g.dave.account_id, crate::store::WipeBy::Admin, None).unwrap();
    assert_eq!(groups_revision(&g.router, &g.alice).await, json!(before + 2));
    let (_, group) = call(&g.router, g.alice.request("GET", &format!("/v1/groups/{group_id}"), "")).await;
    assert!(group["members"].as_array().unwrap().iter().all(|member| member["account_id"] != g.dave.account_id));
    assert!(group["document"]["members"].as_array().unwrap().contains(&json!(g.dave.account_id)));
    std::fs::remove_dir_all(g.dir).unwrap();
}

#[tokio::test]
async fn group_copies_are_announced_by_the_group_and_reactions_are_not() {
    let (_google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
    let admin = HttpIdentity::new("admin");
    let alice = HttpIdentity::new("alice");
    let bob = HttpIdentity::new("bob");
    let broker = std::sync::Arc::new(Broker::new().with_admin_account_id(Some(&admin.account_id)));
    let router = super::router_with_services(broker, None, Some(std::sync::Arc::new(fcm)), None, None, None);
    for (identity, name) in [(&admin, "Admin"), (&alice, "Alice"), (&bob, "Bob")] {
        register_named(&router, identity, name).await;
    }
    fcm_token(&router, &bob).await;
    let group_id = new_group_id("push");
    let first = signed_by(&admin, draft(&admin, &group_id, 1, "", &[&alice, &bob], None));
    assert_eq!(put_group(&router, &admin, &first, &[]).await.0, StatusCode::OK);

    let (status, body) = send_group(
        &router,
        &alice,
        &group_id,
        vec![
            group_copy(&alice, &bob, "hello", &group_id, Some(PushBehavior::Notify)),
            group_copy(&alice, &alice, "mine", &group_id, None),
        ],
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let pushed = tokio::time::timeout(Duration::from_secs(10), sent.recv())
        .await
        .expect("a push within 10 s")
        .expect("push");
    assert_eq!(
        pushed["message"],
        json!({
            "token": "fcm-registration-token",
            "data": {
                "kind": "message",
                "notification_sound": "family",
                "sender_account_id": alice.account_id,
                "message_id": "hello",
                "chat_id": group_id
            },
            "android": {"priority": "HIGH", "ttl": "14400s", "collapse_key": format!("taos-{group_id}")}
        })
    );
    // A reaction says `suppress`: nothing is pushed.
    let (status, _) = send_group(
        &router,
        &alice,
        &group_id,
        vec![group_copy(&alice, &bob, "reaction", &group_id, Some(PushBehavior::Suppress))],
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(
        tokio::time::timeout(Duration::from_millis(300), sent.recv()).await.is_err(),
        "nothing else is pushed"
    );
    assert_eq!(inbox_of(&router, &bob).await.len(), 2, "the reaction is delivered all the same");
}

#[test]
fn a_groups_alerts_are_limited_by_the_group_whoever_writes() {
    let group_id = new_group_id("limit");
    assert_eq!(super::push_limit_key("alice", Some(&group_id)), group_id);
    assert_eq!(super::push_limit_key("bob", Some(&group_id)), group_id);
    assert_eq!(super::push_limit_key("alice", Some("we")), "we/alice");
    assert_eq!(super::push_limit_key("alice", None), "alice");
}

#[tokio::test]
async fn members_and_former_members_keep_a_read_position_and_delete_their_own() {
    let g = groups_setup("groups-read").await;
    let group_id = new_group_id("read");
    create_group(&g, &group_id, &[&g.alice, &g.bob, &g.carol], None).await;
    let read = json!({ "server_sequence": 5 }).to_string();
    let path = format!("/v1/chats/{group_id}/read");
    let (status, row) = call(&g.router, g.alice.request("PUT", &path, &read)).await;
    assert_eq!(status, StatusCode::OK, "{row}");
    assert_eq!((&row["peer_account_id"], &row["server_sequence"]), (&json!(group_id), &json!(5)));
    let (_, state) = call(&g.router, g.alice_mac.request("GET", "/v1/read-state", "")).await;
    assert_eq!(state["chats"][0]["peer_account_id"], group_id);
    assert_eq!(
        call(&g.router, g.dave.request("PUT", &path, &read)).await,
        (StatusCode::NOT_FOUND, error("group not found"))
    );

    // Deleting: the author its own messages, never someone else's.
    let keyed_copy = |sender: &HttpIdentity, recipient: &HttpIdentity, message_id: &str, client_id: &str| {
        let mut copy = group_copy(sender, recipient, message_id, &group_id, None);
        copy["client_message_id"] = json!(client_id);
        copy
    };
    let (status, _) = send_group(
        &g.router,
        &g.alice,
        &group_id,
        vec![
            keyed_copy(&g.alice, &g.alice, "a-1", "alice-says"),
            keyed_copy(&g.alice, &g.bob, "a-2", "alice-says"),
            keyed_copy(&g.alice, &g.carol, "a-3", "alice-says"),
        ],
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let request = json!({ "chat_id": group_id, "client_message_ids": ["alice-says"] });
    assert_eq!(
        delete_messages(&g.router, &g.bob, request.clone()).await,
        (StatusCode::OK, deleted(&[], &[], &["alice-says"]))
    );
    assert_eq!(
        delete_messages(&g.router, &g.dave, request.clone()).await,
        (StatusCode::NOT_FOUND, error("group not found"))
    );
    assert_eq!(
        delete_messages(&g.router, &g.alice, request).await,
        (StatusCode::OK, deleted(&["a-1", "a-2", "a-3"], &[], &[]))
    );

    // Bob leaves: his read position stays his.
    let (status, _) = leave(&g.router, &g.bob, &group_id, leave_statement(&g.bob, &g.bob, &group_id, 1)).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(call(&g.router, g.bob.request("PUT", &path, &read)).await.0, StatusCode::OK);
    std::fs::remove_dir_all(g.dir).unwrap();
}

#[test]
fn an_older_database_gains_the_group_tables() {
    let dir = security_dir("groups-migration");
    let path = dir.join("broker.sqlite3");
    drop(Broker::new_persistent(&path).unwrap());
    // As a database before schema 33 was: no group tables, and a message that must stay.
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch(
        "DROP VIEW group_participants;
         DROP TABLE account_group_state; DROP TABLE group_leaves; DROP TABLE group_members;
         DROP TABLE group_revisions; DROP TABLE groups;
         INSERT INTO accounts (account_id, signing_public_key, encryption_public_key, created_at)
             VALUES ('a', 'sign', 'encrypt', 1), ('b', 'sign', 'encrypt', 1);
         INSERT INTO encrypted_messages (message_id, sender_account_id, sender_device_id,
             recipient_account_id, sent_at, server_sequence, nonce, ciphertext,
             envelope_signature, accepted_at)
             VALUES ('old', 'b', 'd', 'a', 1, 1, 'n', 'c', 's', 1);
         PRAGMA user_version = 31;",
    )
    .unwrap();
    drop(db);
    for _ in 0..2 {
        drop(Broker::new_persistent(&path).unwrap());
        let objects: Vec<(String, String)> = rusqlite::Connection::open(&path)
            .unwrap()
            .prepare(
                "SELECT type, name FROM sqlite_master
                 WHERE name IN ('groups', 'group_revisions', 'group_members', 'group_leaves',
                                'account_group_state', 'group_participants',
                                'idx_group_members_account')
                 ORDER BY name",
            )
            .unwrap()
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap();
        let expected: Vec<(String, String)> = [
            ("table", "account_group_state"),
            ("table", "group_leaves"),
            ("table", "group_members"),
            ("view", "group_participants"),
            ("table", "group_revisions"),
            ("table", "groups"),
            ("index", "idx_group_members_account"),
        ]
        .iter()
        .map(|(kind, name)| (kind.to_string(), name.to_string()))
        .collect();
        assert_eq!(objects, expected);
        assert_eq!(count(&path, "PRAGMA user_version", &[]), 49);
        assert_eq!(count(&path, "SELECT COUNT(*) FROM encrypted_messages", &[]), 1);
    }
    std::fs::remove_dir_all(dir).unwrap();
}
