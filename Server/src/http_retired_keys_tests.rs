// docs/protocol.md "Retired keys" (December 2026, S-14) over HTTP: the broker takes an envelope under
// a retired key for 24 hours after it stored the rotation, by its own clock; a client that took the
// new keys sends the same envelope signed again, and the broker answers it as a retry. Included into
// `http::tests` after `http_rotation_tests.rs`, so it shares their helpers.

/// alice (on `alice-mac`) and bob, contacts; alice reissues her keys once from `alice-mac` at
/// `issued_at`. Answers the router, the directory, alice's old and new identities and bob.
async fn rotated_alice(name: &str, issued_at: i64) -> (Router, std::path::PathBuf, HttpIdentity, HttpIdentity, HttpIdentity) {
    let dir = rotation_dir(name);
    let router = rotation_router(&dir);
    let old = HttpIdentity::new("alice-mac");
    register(&router, &old).await;
    let bob = HttpIdentity::new("bob-phone");
    register(&router, &bob).await;
    accept_each_other(&router, &old, &bob).await;
    let new = rekeyed(&old.account_id, "alice-mac");
    let body = rotation_body(&old.account_id, 1, &old, &new, issued_at, json!([]));
    let (status, answer) = call(&router, old.request("POST", "/v1/accounts/me/keys/rotate", &body)).await;
    assert_eq!(status, StatusCode::OK, "{answer}");
    (router, dir, old, new, bob)
}

/// Moves the broker's record of alice's rotation `hours` into the past (`created_at` is the
/// broker's clock).
fn age_rotation(dir: &std::path::Path, account_id: &str, hours: i64) {
    let connection = rusqlite::Connection::open(dir.join("broker.sqlite3")).unwrap();
    let changed = connection
        .execute(
            "UPDATE account_key_rotations SET created_at = created_at - ?2 WHERE account_id = ?1",
            rusqlite::params![account_id, hours * 3_600_000],
        )
        .unwrap();
    assert_eq!(changed, 1);
}

/// `envelope` (JSON) signed again by `signer`: the same fields, a new signature.
fn signed_again(envelope: &str, signer: &HttpIdentity) -> String {
    let mut envelope: MessageEnvelope = serde_json::from_str(envelope).unwrap();
    envelope.envelope_signature = signer.sign(&canonical_message(&envelope));
    serde_json::to_string(&envelope).unwrap()
}

#[tokio::test]
async fn a_retired_key_signs_envelopes_for_a_day_after_the_rotation_by_the_brokers_clock() {
    let now = crate::clock::unix_millis();
    let (router, dir, old, new, bob) = rotated_alice("window", now).await;
    // The old key's envelopes are dated before the rotation (sent_at 1000): taken while the broker
    // stored the rotation less than 24 hours ago.
    let early = old.message(&bob.account_id, "retired-early", None, None);
    let (status, body) = call(&router, new.request("POST", "/v1/messages", &early)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let saved_early = old.message(&old.account_id, "retired-saved-early", None, None);
    let (status, body) = call(&router, new.request("POST", "/v1/saved-messages", &saved_early)).await;
    assert_eq!(status, StatusCode::OK, "{body}");

    // 23 hours on: still taken.
    age_rotation(&dir, &old.account_id, 23);
    let (status, body) = call(&router, new.request("POST", "/v1/messages", &old.message(&bob.account_id, "retired-23h", None, None))).await;
    assert_eq!(status, StatusCode::OK, "{body}");

    // 25 hours on: whatever sent_at says, the old key signs nothing the broker takes.
    age_rotation(&dir, &old.account_id, 2);
    for (route, envelope) in [
        ("/v1/messages", old.message(&bob.account_id, "retired-late", None, None)),
        ("/v1/saved-messages", old.message(&old.account_id, "retired-saved-late", None, None)),
    ] {
        let (status, body) = call(&router, new.request("POST", route, &envelope)).await;
        assert_eq!((status, body["error"].clone()), (StatusCode::UNAUTHORIZED, json!("invalid signature")), "{route}");
    }
    // The current key is taken as ever.
    let (status, body) = call(&router, new.request("POST", "/v1/messages", &new.message(&bob.account_id, "current-late", None, None))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn an_envelope_signed_again_under_the_new_key_is_a_retry() {
    let now = crate::clock::unix_millis();
    let (router, dir, old, new, bob) = rotated_alice("resigned", now).await;
    // The first attempt, under the old key, landed within the day.
    let first = old.message(&bob.account_id, "outbox-1", None, None);
    let (status, landed) = call(&router, new.request("POST", "/v1/messages", &first)).await;
    assert_eq!(status, StatusCode::OK, "{landed}");
    age_rotation(&dir, &old.account_id, 25);

    // The device took the new keys and signs the same envelope again: the broker answers as it did,
    // and keeps the envelope it stored.
    let again = signed_again(&first, &new);
    assert_ne!(again, first);
    let (status, body) = call(&router, new.request("POST", "/v1/messages", &again)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["server_sequence"], landed["server_sequence"]);
    assert_eq!(body["accepted_at_ms"], landed["accepted_at_ms"]);
    let (status, inbox) = call(&router, bob.request("GET", "/v1/inbox/bob-phone", "")).await;
    assert_eq!(status, StatusCode::OK, "{inbox}");
    let delivered: Vec<&Value> = inbox["messages"].as_array().unwrap().iter().filter(|m| m["envelope"]["message_id"] == "outbox-1").collect();
    assert_eq!(delivered.len(), 1, "{inbox}");
    let stored: MessageEnvelope = serde_json::from_str(&first).unwrap();
    assert_eq!(delivered[0]["envelope"]["envelope_signature"], json!(stored.envelope_signature));

    // One that never landed under the old key is taken new under the new one.
    let never = signed_again(&old.message(&bob.account_id, "outbox-2", None, None), &new);
    let (status, body) = call(&router, new.request("POST", "/v1/messages", &never)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert!(body["server_sequence"].as_i64() > landed["server_sequence"].as_i64());

    // Signed again it is the same message; anything else under that id is still a conflict.
    let mut changed: MessageEnvelope = serde_json::from_str(&first).unwrap();
    changed.ciphertext = "ciphertext-other".to_string();
    changed.envelope_signature = new.sign(&canonical_message(&changed));
    let (status, _) = call(&router, new.request("POST", "/v1/messages", &serde_json::to_string(&changed).unwrap())).await;
    assert_eq!(status, StatusCode::CONFLICT);
    std::fs::remove_dir_all(dir).unwrap();
}
