// The security block (schema 27) in the store: docs/protocol.md "History", "Orphan files", the
// migration. Included into `store::tests`, so it shares that module's helpers.

#[test]
fn history_is_unbounded_by_default() {
    let (broker, alice, bob) = accepted_pair();
    assert_eq!(broker.history_limit(), 0);
    for n in 0..5 {
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, &format!("m{n}"), 1_000 + n);
    }
    broker
        .ack_inbox(
            &alice.account_id,
            "alice-mac",
            (0..5).map(|n| format!("m{n}")).collect(),
        )
        .expect("ack");
    send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m5", 1_005);
    assert_eq!(
        broker
            .history(&alice.account_id, "alice-mac", 50, None)
            .expect("history")
            .messages
            .len(),
        6,
        "nothing is pruned without TAO_HISTORY_LIMIT"
    );
}

#[test]
fn history_limit_still_prunes_when_set() {
    let (mut broker, alice, bob) = accepted_pair();
    broker.set_history_limit(2);
    for n in 0..3 {
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, &format!("m{n}"), 1_000 + n);
    }
    broker
        .ack_inbox(
            &alice.account_id,
            "alice-mac",
            (0..3).map(|n| format!("m{n}")).collect(),
        )
        .expect("ack");
    send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m3", 1_003);
    let kept: Vec<String> = broker
        .history(&alice.account_id, "alice-mac", 50, None)
        .expect("history")
        .messages
        .into_iter()
        .map(|envelope| envelope.message_id)
        .collect();
    assert_eq!(kept, ["m3", "m2"]);
}

#[test]
fn migration_27_clears_stored_previews() {
    let path = std::env::temp_dir().join(format!(
        "tao-migration27-{}.sqlite3",
        SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
    ));
    Connection::open(&path).unwrap().execute_batch(SCHEMA_24_FIXTURE).unwrap();
    // The fixture is schema 24; 25 and 26 run on the way, and the previews it stored are cleared.
    let db = Connection::open(&path).unwrap();
    let previews = count(&db, "SELECT COUNT(*) FROM encrypted_messages WHERE push_preview IS NOT NULL");
    db.execute(
        "UPDATE encrypted_messages SET push_preview = 'the card is 4111 1111 1111 1111'",
        [],
    )
    .unwrap();
    let messages = count(&db, "SELECT COUNT(*) FROM encrypted_messages");
    let files = count(&db, "SELECT COUNT(*) FROM encrypted_files");
    assert!(messages > 0, "the fixture has messages to clear ({previews} had previews)");
    drop(db);
    for _ in 0..2 {
        drop(Broker::new_persistent(&path).unwrap());
        let db = Connection::open(&path).unwrap();
        assert_eq!(count(&db, "PRAGMA user_version"), 49);
        assert_eq!(
            count(&db, "SELECT COUNT(*) FROM encrypted_messages WHERE push_preview IS NOT NULL"),
            0
        );
        assert_eq!(count(&db, "SELECT COUNT(*) FROM encrypted_messages"), messages);
        assert_eq!(count(&db, "SELECT COUNT(*) FROM encrypted_files"), files);
        assert_eq!(
            count(&db, "SELECT COUNT(*) FROM encrypted_files WHERE refs_tracked <> 0"),
            0,
            "files from before schema 27 are untracked"
        );
        assert_eq!(
            table_columns(&db, "account_blocks"),
            ["blocker_account_id", "blocked_account_id", "blocked_at"]
        );
        assert_eq!(
            table_columns(&db, "device_wipes"),
            [
                "account_id", "device_id", "label", "ordered_at", "ordered_by",
                "ordered_by_account_id", "last_signal_at", "acknowledged_at", "signed_order"
            ]
        );
        assert_eq!(table_columns(&db, "encrypted_file_refs"), ["file_id", "message_id"]);
        assert_eq!(
            table_columns(&db, "report_messages"),
            [
                "report_id", "position", "message_id", "sender_account_id", "sent_at", "verified",
                "text", "attachments_json"
            ]
        );
        assert_eq!(table_columns(&db, "reports")[0], "report_id");
        assert_eq!(count(&db, "SELECT COUNT(*) FROM pragma_foreign_key_check"), 0);
    }
    let _ = std::fs::remove_file(path);
}

#[test]
fn a_new_database_is_schema_27_with_every_table() {
    let path = std::env::temp_dir().join(format!(
        "tao-schema27-{}.sqlite3",
        SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
    ));
    drop(Broker::new_persistent(&path).unwrap());
    let db = Connection::open(&path).unwrap();
    assert_eq!(count(&db, "PRAGMA user_version"), 49);
    for table in ["account_blocks", "reports", "report_messages", "device_wipes", "encrypted_file_refs"] {
        assert!(!table_columns(&db, table).is_empty(), "{table}");
    }
    assert!(table_columns(&db, "encrypted_files").contains(&"refs_tracked".to_string()));
    let _ = std::fs::remove_file(path);
}
