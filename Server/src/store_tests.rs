#[cfg(test)]
mod tests {
    use ring::rand::SystemRandom;
    use ring::signature::{Ed25519KeyPair, KeyPair};
    use std::collections::HashSet;
    use std::time::{SystemTime, UNIX_EPOCH};

    use super::*;
    use crate::crypto::encode_b64;
    use crate::protocol::{RosterRemoval, canonical_key_bundle, canonical_message, canonical_request};

    struct TestIdentity {
        pair: Ed25519KeyPair,
        public_key: String,
        account_id: String,
    }

    impl TestIdentity {
        fn new() -> Self {
            let rng = SystemRandom::new();
            let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng).expect("pkcs8");
            let pair = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).expect("key pair");
            let public_key = encode_b64(pair.public_key().as_ref());
            let account_id = account_id_from_signing_key(&public_key).expect("account id");
            Self {
                pair,
                public_key,
                account_id,
            }
        }

        fn sign(&self, message: &str) -> String {
            encode_b64(self.pair.sign(message.as_bytes()).as_ref())
        }

        fn registration(&self, display_name: &str) -> AccountRegistration {
            let mut registration = AccountRegistration {
                display_name: Some(display_name.to_string()),
                signing_public_key: self.public_key.clone(),
                encryption_public_key: self.public_key.clone(),
                key_bundle_signature: String::new(),
                key_bundle: None,
                invite_code: None,
            };
            registration.key_bundle_signature = self.sign(&canonical_key_bundle(&registration));
            registration
        }

        fn signed_request(
            &self,
            device_id: &str,
            method: &str,
            path: &str,
            body: &[u8],
            nonce: &str,
        ) -> SignedRequest {
            let timestamp = crate::clock::unix_seconds();
            let canonical = canonical_request(
                method,
                path,
                timestamp,
                nonce,
                body,
                &self.account_id,
                device_id,
            );
            SignedRequest {
                v2_query: None,
                v3: None,
                account_id: self.account_id.clone(),
                device_id: device_id.to_string(),
                timestamp,
                nonce: nonce.to_string(),
                signature: self.sign(&canonical),
            }
        }
    }

    fn test_avatar() -> AccountAvatar {
        AccountAvatar {
            kind: "image".to_string(),
            filename: "avatar.png".to_string(),
            mime_type: "image/png".to_string(),
            data: encode_b64(b"avatar-bytes"),
        }
    }

    #[test]
    fn migration_15_normalizes_all_broker_clocks_not_signed_values() {
        let columns: std::collections::BTreeMap<String, Vec<String>> = serde_json::from_str(include_str!("../tests/fixtures/timestamp_columns.json")).unwrap();
        let db = Connection::open_in_memory().unwrap();
        let seconds = 1_782_730_113_i64;
        let millis = 1_788_517_898_667_i64;
        for (table, names) in &columns {
            let definitions = names.iter().map(|n| format!("{n} INTEGER")).collect::<Vec<_>>().join(",");
            db.execute_batch(&format!("CREATE TABLE {table} ({definitions})")).unwrap();
            for value in [Some(seconds), Some(millis), None, Some(0)] {
                let slots = vec!["?1"; names.len()].join(",");
                db.execute(&format!("INSERT INTO {table} VALUES ({slots})"), [value]).unwrap();
            }
        }
        for table in ["encrypted_messages", "chat_banners"] {
            db.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN sent_at INTEGER; UPDATE {table} SET sent_at = {seconds}")).unwrap();
        }
        db.execute_batch(&format!("ALTER TABLE encrypted_messages ADD COLUMN recipient_account_id TEXT; ALTER TABLE encrypted_messages ADD COLUMN server_sequence INTEGER; CREATE TABLE request_nonces(timestamp INTEGER); INSERT INTO request_nonces VALUES ({seconds})")).unwrap();
        db.execute_batch(include_str!("../sql/migrations/0015_message_timestamps_ms.sql")).unwrap();
        for (table, names) in &columns {
            for column in names {
                let mut statement = db.prepare(&format!("SELECT {column} FROM {table}")).unwrap();
                let actual = statement.query_map([], |row| row.get::<_, Option<i64>>(0)).unwrap().collect::<Result<Vec<_>, _>>().unwrap();
                assert_eq!(actual, vec![Some(seconds * 1000), Some(millis), None, Some(0)], "{table}.{column}");
            }
        }
        for table in ["encrypted_messages", "chat_banners"] {
            assert_eq!(db.query_row(&format!("SELECT sent_at FROM {table}"), [], |r| r.get::<_, i64>(0)).unwrap(), seconds);
        }
        assert_eq!(db.query_row("SELECT timestamp FROM request_nonces", [], |r| r.get::<_, i64>(0)).unwrap(), seconds);
        assert_eq!(db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 15);
    }

    #[test]
    fn mixed_signed_history_uses_ms_metadata_and_preserves_signatures() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        broker.register_account(alice.registration("Alice")).unwrap();
        for id in ["writer", "reader"] {
            broker.add_device(&alice.account_id, DeviceRegistration { device_key: None, device_id: id.into(), label: id.into() }).unwrap();
        }
        let mut originals = Vec::new();
        for (index, sent_at) in [1_782_730_113_i64, 1_782_730_113_123].into_iter().enumerate() {
            let mut envelope = test_envelope(&alice, "writer", &alice.account_id, &format!("time-{index}"), sent_at);
            envelope.accepted_at_ms = Some(1); // Must not become broker-attested metadata.
            let signed = alice.signed_request("writer", "POST", "/v1/messages", b"{}", &format!("time-{index}"));
            let response = broker.send_message(&signed, envelope.clone()).unwrap();
            assert!(response.accepted_at_ms > 100_000_000_000);
            assert_eq!(broker.send_message(&signed, envelope.clone()).unwrap(), response);
            originals.push(envelope);
        }
        let history = broker.history_page(&alice.account_id, "reader", 10, None, None).unwrap();
        assert_eq!(history.messages.iter().map(|m| m.sent_at).collect::<Vec<_>>(), vec![1_782_730_113_123, 1_782_730_113]);
        for (index, envelope) in broker.pending_inbox(&alice.account_id, "reader").unwrap().messages.iter().enumerate() {
            assert_eq!(envelope.envelope.sent_at, originals[index].sent_at);
            assert_eq!(envelope.envelope.envelope_signature, originals[index].envelope_signature);
            assert!(envelope.envelope.accepted_at_ms.unwrap() > 100_000_000_000);
            crate::crypto::verify_ed25519(&alice.public_key, canonical_message(&envelope.envelope).as_bytes(), &envelope.envelope.envelope_signature).unwrap();
        }
        let older = broker.history_page(&alice.account_id, "reader", 10, Some(1_782_730_113_123), None).unwrap();
        assert_eq!(older.messages.len(), 1);
        assert_eq!(older.messages[0].sent_at, 1_782_730_113);
    }

    #[test]
    fn saved_own_only_siblings_and_retention_excludes_regular_selfsync() {
        let mut broker = Broker::new();
        broker.set_history_limit(1);
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        for identity in [&alice, &bob] {
            broker
                .register_account(identity.registration("Account"))
                .unwrap();
            broker
                .add_device(
                    &identity.account_id,
                    DeviceRegistration { device_key: None,
                        device_id: "writer".into(),
                        label: "Writer".into(),
                    },
                )
                .unwrap();
        }
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "reader".into(),
                    label: "Sibling".into(),
                },
            )
            .unwrap();
        let signed = alice.signed_request("writer", "POST", "/v1/saved-messages", b"{}", "saved");
        let saved = test_envelope(
            &alice,
            "writer",
            &alice.account_id,
            "saved",
            1_788_517_898_667,
        );
        let foreign = test_envelope(
            &alice,
            "writer",
            &bob.account_id,
            "foreign",
            1_788_517_898_667,
        );
        assert!(matches!(
            broker.send_saved_message(&signed, foreign),
            Err(BrokerError::InvalidInput(_))
        ));
        let other_signed = bob.signed_request("writer", "POST", "/v1/saved-messages", b"{}", "foreign");
        assert!(matches!(
            broker.send_saved_message(&other_signed, saved.clone()),
            Err(BrokerError::InvalidInput(_))
        ));
        let wrong_device = alice.signed_request("reader", "POST", "/v1/saved-messages", b"{}", "wrong");
        assert!(matches!(
            broker.send_saved_message(&wrong_device, saved.clone()),
            Err(BrokerError::InvalidInput(_))
        ));
        let response = broker.send_saved_message(&signed, saved.clone()).unwrap();
        assert_eq!(response.delivered_device_ids, vec!["reader"]);
        assert_eq!(
            broker.send_saved_message(&signed, saved.clone()).unwrap(),
            response
        );
        assert!(matches!(
            broker.send_message(&signed, saved.clone()),
            Err(BrokerError::MessageConflict)
        ));
        assert!(!saved.should_send_push_notification());
        let inbox = broker.pending_inbox(&alice.account_id, "reader").unwrap();
        assert_eq!(
            inbox.messages[0].envelope.envelope_signature,
            saved.envelope_signature
        );
        assert!(
            broker
                .pending_inbox(&alice.account_id, "writer")
                .unwrap()
                .messages
                .is_empty()
        );
        broker
            .ack_inbox(&alice.account_id, "reader", vec!["saved".into()])
            .unwrap();
        let second_saved = test_envelope(
            &alice,
            "writer",
            &alice.account_id,
            "saved-2",
            1_788_517_898_667,
        );
        broker.send_saved_message(&signed, second_saved).unwrap();
        broker
            .ack_inbox(&alice.account_id, "reader", vec!["saved-2".into()])
            .unwrap();
        for id in ["regular-1", "regular-2", "regular-3"] {
            let envelope = test_envelope(&alice, "writer", &alice.account_id, id, 1_788_517_898_667);
            broker.send_message(&signed, envelope).unwrap();
            broker
                .ack_inbox(&alice.account_id, "reader", vec![id.into()])
                .unwrap();
        }
        let ids: HashSet<_> = broker
            .history_page(&alice.account_id, "reader", 10, None, None)
            .unwrap()
            .messages
            .into_iter()
            .map(|m| m.message_id)
            .collect();
        assert_eq!(
            ids,
            HashSet::from(["saved".into(), "saved-2".into(), "regular-3".into()])
        );
        assert!(
            broker
                .history_page(&bob.account_id, "writer", 10, None, None)
                .unwrap()
                .messages
                .is_empty()
        );
    }

    #[test]
    fn a_database_from_a_newer_broker_is_refused_and_left_alone() {
        let path = std::env::temp_dir().join(format!("tao-newer-schema-{}-{}.sqlite3", std::process::id(), crate::clock::unix_nanos()));
        drop(Broker::new_persistent(&path).unwrap());
        let version = |path: &std::path::Path| -> i64 {
            rusqlite::Connection::open(path).unwrap().query_row("PRAGMA user_version", [], |row| row.get(0)).unwrap()
        };
        let newer = version(&path) + 1;
        rusqlite::Connection::open(&path).unwrap().pragma_update(None, "user_version", newer).unwrap();

        let refused = format!("{:?}", Broker::new_persistent(&path).expect_err("a newer database is refused"));

        assert!(refused.contains(&format!("schema {newer}")), "{refused}");
        assert_eq!(version(&path), newer);
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
    }

    #[test]
    fn migration16_from15_preserves_signed_history_and_is_idempotent() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration16-{}.sqlite3",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let alice = TestIdentity::new();
        let saved = test_envelope(
            &alice,
            "writer",
            &alice.account_id,
            "old-selfsync",
            1_788_517_898_667,
        );
        {
            let broker = Broker::new_persistent(&path).unwrap();
            broker
                .register_account(alice.registration("Alice"))
                .unwrap();
            broker
                .add_device(
                    &alice.account_id,
                    DeviceRegistration { device_key: None,
                        device_id: "writer".into(),
                        label: "Writer".into(),
                    },
                )
                .unwrap();
            broker
                .send_message(
                    &alice.signed_request("writer", "POST", "/v1/messages", b"{}", "old"),
                    saved.clone(),
                )
                .unwrap();
        }
        {
            let db = Connection::open(&path).unwrap();
            db.execute_batch("DROP TABLE encrypted_files; ALTER TABLE encrypted_messages DROP COLUMN is_saved; PRAGMA user_version = 15;").unwrap();
        }
        for _ in 0..2 {
            let broker = Broker::new_persistent(&path).unwrap();
            let history = broker
                .history_page(&alice.account_id, "writer", 10, None, None)
                .unwrap();
            assert_eq!(
                history.messages[0].envelope_signature,
                saved.envelope_signature
            );
            assert_eq!(history.messages[0].sent_at, saved.sent_at);
            let db = Connection::open(&path).unwrap();
            assert_eq!(
                db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                49
            );
            assert!(
                !db.query_row("SELECT is_saved FROM encrypted_messages", [], |r| r
                    .get::<_, bool>(0))
                    .unwrap()
            );
            assert_eq!(
                db.query_row("SELECT COUNT(*) FROM encrypted_files", [], |r| r
                    .get::<_, i64>(0))
                    .unwrap(),
                0
            );
        }
        std::fs::remove_file(&path).unwrap();
    }

    /// A `push_image_url` is fetched by the phone's notification extension, so the broker lets
    /// through only an https URL with a host and no credentials (docs/protocol.md "Messages").
    #[test]
    fn push_image_url_must_be_https() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        for (identity, name, device_id) in [(&alice, "Alice", "alice-mac"), (&bob, "Bob", "bob-bot")] {
            broker
                .register_account(identity.registration(name))
                .expect("account");
            broker
                .add_device(
                    &identity.account_id,
                    DeviceRegistration { device_key: None,
                        device_id: device_id.to_string(),
                        label: device_id.to_string(),
                    },
                )
                .expect("device");
        }
        broker
            .request_subscription(
                &bob.account_id,
                SubscriptionRequest {
                    target_account_id: alice.account_id.clone(),
                    bundle_code: None,
                },
            )
            .expect("request");
        broker
            .accept_subscription(
                &alice.account_id,
                SubscriptionAccept {
                    requester_account_id: bob.account_id.clone(),
                },
            )
            .expect("accept");
        let send = |message_id: &str, url: &str| {
            let mut envelope = test_envelope(&bob, "bob-bot", &alice.account_id, message_id, 1_000);
            envelope.push_image_url = Some(url.to_string());
            envelope.envelope_signature = bob.sign(&canonical_message(&envelope));
            let signed = bob.signed_request("bob-bot", "POST", "/v1/messages", b"{}", message_id);
            broker.send_message(&signed, envelope)
        };
        for (message_id, bad) in [
            ("http", "http://example.test/image.png"),
            ("file", "file:///etc/passwd"),
            ("creds", "https://user:pw@example.test/image.png"),
            ("scheme", "javascript:alert(1)"),
            ("space", "https://example.test/a b.png"),
            ("nohost", "https:///image.png"),
        ] {
            let result = send(message_id, bad);
            assert!(
                matches!(&result, Err(BrokerError::InvalidInput(message)) if message == "push image URL must be an https:// URL"),
                "{bad} was answered {result:?}"
            );
        }
        send("good", "HTTPS://Example.test/image.png?size=2#x").expect("an https URL is accepted");
        // Accepted, but only a server-trusted bot's picture reaches a phone: anybody else's is
        // dropped, so no contact can make the recipient's phone fetch a URL of their choosing.
        let stored = broker
            .history(&alice.account_id, "alice-mac", 10, None)
            .unwrap()
            .messages;
        assert_eq!(stored.len(), 1);
        assert_eq!(stored[0].push_image_url, None);
    }

    /// `history/around` reads a bounded window by broker sequence: the target, the ones just
    /// before it and just after it, and whether there are more on either side.
    #[test]
    fn history_around_is_a_bounded_window_with_its_edges_marked() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        for (identity, name, device_id) in [(&alice, "Alice", "alice-mac"), (&bob, "Bob", "bob-bot")] {
            broker
                .register_account(identity.registration(name))
                .expect("account");
            broker
                .add_device(
                    &identity.account_id,
                    DeviceRegistration { device_key: None,
                        device_id: device_id.to_string(),
                        label: device_id.to_string(),
                    },
                )
                .expect("device");
        }
        broker
            .request_subscription(
                &bob.account_id,
                SubscriptionRequest {
                    target_account_id: alice.account_id.clone(),
                    bundle_code: None,
                },
            )
            .expect("request");
        broker
            .accept_subscription(
                &alice.account_id,
                SubscriptionAccept {
                    requester_account_id: bob.account_id.clone(),
                },
            )
            .expect("accept");
        for index in 1..=5 {
            let message_id = format!("m{index}");
            let mut envelope = test_envelope(&bob, "bob-bot", &alice.account_id, &message_id, 1_000 + index);
            envelope.envelope_signature = bob.sign(&canonical_message(&envelope));
            let signed = bob.signed_request("bob-bot", "POST", "/v1/messages", b"{}", &message_id);
            broker.send_message(&signed, envelope).expect("send");
        }
        let ids = |response: &crate::protocol::HistoryAroundResponse| {
            response
                .messages
                .iter()
                .map(|envelope| envelope.message_id.clone())
                .collect::<Vec<_>>()
        };

        let middle = broker
            .history_around(&alice.account_id, "alice-mac", "m3", 3)
            .expect("around m3");
        assert_eq!(ids(&middle), vec!["m2", "m3", "m4"]);
        assert!(middle.has_more_before && middle.has_more_after);
        assert_eq!(middle.server_sequences.len(), 3);
        assert!(middle.server_sequences["m2"] < middle.server_sequences["m3"]);

        let first = broker
            .history_around(&alice.account_id, "alice-mac", "m1", 3)
            .expect("around m1");
        assert_eq!(ids(&first), vec!["m1", "m2"]);
        assert!(!first.has_more_before && first.has_more_after);

        let last = broker
            .history_around(&alice.account_id, "alice-mac", "m5", 4)
            .expect("around m5");
        assert_eq!(ids(&last), vec!["m4", "m5"]);
        assert!(last.has_more_before && !last.has_more_after);

        let all = broker
            .history_around(&alice.account_id, "alice-mac", "m3", 50)
            .expect("around m3, wide");
        assert_eq!(ids(&all), vec!["m1", "m2", "m3", "m4", "m5"]);
        assert!(!all.has_more_before && !all.has_more_after);

        // Not the account's own: it is not there.
        assert!(matches!(
            broker.history_around(&bob.account_id, "bob-bot", "m3", 3),
            Err(BrokerError::MessageNotFound)
        ));
    }

    #[test]
    fn verifies_request_signatures_and_rejects_replay() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "macbook".to_string(),
                    label: "MacBook".to_string(),
                },
            )
            .expect("device");

        let body = br#"{"hello":"world"}"#;
        let signed = alice.signed_request("macbook", "POST", "/v1/messages", body, "nonce-1");

        broker
            .verify_signed_request(&signed, "POST", "/v1/messages", body, true)
            .expect("first request accepted");

        let replay = broker.verify_signed_request(&signed, "POST", "/v1/messages", body, true);
        assert!(matches!(replay, Err(BrokerError::ReplayDetected)));

        let tampered = alice.signed_request("macbook", "POST", "/v1/messages", body, "nonce-2");
        let bad_body = br#"{"hello":"mallory"}"#;
        let result =
            broker.verify_signed_request(&tampered, "POST", "/v1/messages", bad_body, true);
        assert!(matches!(
            result,
            Err(BrokerError::Crypto(CryptoError::InvalidSignature))
        ));
    }

    /// The skew window is measured when the request's head arrived: a body that takes longer than
    /// the window (a large upload on a slow link) is still accepted, for up to an hour, and its
    /// nonce is kept for as long as a replay of it could still be accepted.
    #[test]
    fn skew_is_measured_from_arrival_and_nonces_outlive_slow_bodies() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "macbook".to_string(),
                    label: "MacBook".to_string(),
                },
            )
            .expect("device");
        let body = b"ciphertext";
        let signed_at = |timestamp: i64, nonce: &str| SignedRequest {
            v2_query: None,
            v3: None,
            account_id: alice.account_id.clone(),
            device_id: "macbook".to_string(),
            timestamp,
            nonce: nonce.to_string(),
            signature: alice.sign(&canonical_request(
                "POST",
                "/v1/files/raw/x",
                timestamp,
                nonce,
                body,
                &alice.account_id,
                "macbook",
            )),
        };
        let verify = |signed: &SignedRequest, received_at: i64| {
            broker.verify_signed_request_received(signed, "POST", "/v1/files/raw/x", body, true, received_at)
        };
        let now = crate::clock::unix_seconds();

        // Signed and sent 50 minutes ago, the body only now complete: accepted.
        let slow = signed_at(now - 3_000, "slow");
        verify(&slow, now - 3_000).expect("a slow body is accepted");
        // Judged by now, as before, it would have been outside the window.
        let stale = signed_at(now - 3_000, "stale");
        assert!(matches!(
            broker.verify_signed_request(&stale, "POST", "/v1/files/raw/x", body, true),
            Err(BrokerError::ClockSkew(_))
        ));
        // The head must still arrive within the window of its timestamp.
        let late_head = signed_at(now - 3_000, "late-head");
        assert!(matches!(verify(&late_head, now - 2_600), Err(BrokerError::ClockSkew(_))));
        // A body may take an hour, not longer.
        let endless = signed_at(now - 3_700, "endless");
        assert!(matches!(verify(&endless, now - 3_700), Err(BrokerError::InvalidInput(_))));
        // A later request prunes old nonces, but not the slow one's: replaying it is refused.
        verify(&signed_at(now, "fresh"), now).expect("fresh request");
        assert!(matches!(verify(&slow, now - 3_000), Err(BrokerError::ReplayDetected)));
        // An arrival time in the future counts as now.
        let early = signed_at(now - 1_000, "future-arrival");
        assert!(matches!(verify(&early, now + 1_000), Err(BrokerError::ClockSkew(_))));
    }

    #[test]
    fn reciprocal_subscription_requests_accept_the_subscription() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .register_account(bob.registration("Bob"))
            .expect("register bob");

        let first = broker
            .request_subscription(
                &alice.account_id,
                SubscriptionRequest {
                    target_account_id: bob.account_id.clone(),
                    bundle_code: None,
                },
            )
            .expect("first request");
        assert_eq!(first.state, SubscriptionState::Requested);

        let reciprocal = broker
            .request_subscription(
                &bob.account_id,
                SubscriptionRequest {
                    target_account_id: alice.account_id.clone(),
                    bundle_code: None,
                },
            )
            .expect("reciprocal request");
        assert_eq!(reciprocal.state, SubscriptionState::Accepted);
        assert!(
            broker
                .pending_subscriptions(&alice.account_id)
                .expect("alice pending")
                .requests
                .is_empty()
        );
        assert!(
            broker
                .pending_subscriptions(&bob.account_id)
                .expect("bob pending")
                .requests
                .is_empty()
        );
    }

    #[test]
    fn bot_lifecycle_send_receive_ack_and_consent() {
        // SAFETY: single-threaded test setup; the value is the same across all bot tests.
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let broker = Broker::new();

        let bot = broker
            .create_bot(Some("Echo".to_string()))
            .expect("create bot");
        assert!(broker.account_public(&bot.account_id).is_ok());
        assert_eq!(
            broker.bot_account_for_token(&bot.token).as_deref(),
            Some(bot.account_id.as_str())
        );

        let alice = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "mac".to_string(),
                    label: "mac".to_string(),
                },
            )
            .expect("device");

        // Open consent, part 1: without the human adding the bot, the bot cannot send.
        let blocked = broker.bot_send_message(
            &bot.account_id,
            BotSendRequest {
                recipient_account_id: alice.account_id.clone(),
                plaintext_b64: encode_b64(b"early"),
                push_behavior: None,
                push_preview: None,
                push_image_url: None,
            },
        );
        assert!(matches!(blocked, Err(BrokerError::SubscriptionRequired)));

        // Open consent, part 2: adding a bot auto-accepts (no bot-side accept step).
        let subscription = broker
            .request_subscription(
                &alice.account_id,
                SubscriptionRequest {
                    target_account_id: bot.account_id.clone(),
                    bundle_code: None,
                },
            )
            .expect("subscribe to bot");
        assert_eq!(subscription.state, SubscriptionState::Accepted);

        // Bot sends: the envelope is signed by the bot's key and delivered to the human's device.
        let (response, envelope) = broker
            .bot_send_message(
                &bot.account_id,
                BotSendRequest {
                    recipient_account_id: alice.account_id.clone(),
                    plaintext_b64: encode_b64(b"hello alice"),
                    push_behavior: None,
                    push_preview: Some("hello alice".to_string()),
                    push_image_url: Some("https://example.test/image.png".to_string()),
                },
            )
            .expect("bot send");
        assert_eq!(
            envelope.push_image_url.as_deref(),
            Some("https://example.test/image.png")
        );
        assert_eq!(response.delivered_device_ids, vec!["mac".to_string()]);
        verify_ed25519(
            &bot.signing_public_key,
            canonical_message(&envelope).as_bytes(),
            &envelope.envelope_signature,
        )
        .expect("bot envelope signature verifies");

        // Human -> bot: encrypt for the bot, sign as the human, send; the bot decrypts via updates.
        let rng = SystemRandom::new();
        let mut inbound = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: "h-1".to_string(),
            accepted_at_ms: None,
            chat_id: None,
            client_message_id: None,
            target_client_message_id: None,
            thread_root_id: None,
            file_ids: None,
            supersede: None,
            sender_account_id: alice.account_id.clone(),
            sender_device_id: "mac".to_string(),
            recipient_account_id: bot.account_id.clone(),
            sent_at: 1_700_000_000_000,
            nonce: crate::crypto::encode_b64(&[3u8; 12]),
            ciphertext: String::new(),
            envelope_signature: String::new(),
            push_behavior: None,
            push_preview: None,
            push_image_url: None,
            server_sequence: None,
            delegated_by: None,
        };
        inbound.ciphertext = bot_crypto::seal_envelope_ciphertext(
            &inbound,
            &bot.encryption_public_key,
            b"ping bot",
            &rng,
        )
        .unwrap();
        inbound.envelope_signature = alice.sign(&canonical_message(&inbound));
        let signed = SignedRequest {
            v2_query: None,
            v3: None,
            account_id: alice.account_id.clone(),
            device_id: "mac".to_string(),
            timestamp: 0,
            nonce: "n".to_string(),
            signature: String::new(),
        };
        broker.send_message(&signed, inbound).expect("human -> bot");

        let updates = broker
            .bot_pending_updates(&bot.account_id)
            .expect("updates");
        assert_eq!(updates.updates.len(), 1);
        assert_eq!(
            decode_b64(&updates.updates[0].plaintext_b64).unwrap(),
            b"ping bot"
        );
        assert_eq!(updates.updates[0].sender_account_id, alice.account_id);

        // Ack drains the bot's inbox (at-least-once until acked).
        broker
            .bot_ack(&bot.account_id, vec![updates.updates[0].message_id.clone()])
            .expect("ack");
        assert!(
            broker
                .bot_pending_updates(&bot.account_id)
                .unwrap()
                .updates
                .is_empty()
        );

        // Token revocation: the token stops authenticating.
        broker
            .revoke_bot_token(&bot.account_id, &sha256_hex(bot.token.as_bytes()))
            .expect("revoke");
        assert!(broker.bot_account_for_token(&bot.token).is_none());
    }

    #[test]
    fn bot_broadcast_reaches_only_subscribers() {
        // SAFETY: single-threaded test setup.
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let broker = Broker::new();
        let bot = broker
            .create_bot(Some("News".to_string()))
            .expect("create bot");

        // Two subscribers add the bot (auto-accepted); one bystander does not.
        let mut subscribers = Vec::new();
        for name in ["Alice", "Bob"] {
            let person = TestIdentity::new();
            broker
                .register_account(person.registration(name))
                .expect("register");
            broker
                .add_device(
                    &person.account_id,
                    DeviceRegistration { device_key: None,
                        device_id: "mac".to_string(),
                        label: "mac".to_string(),
                    },
                )
                .expect("device");
            broker
                .request_subscription(
                    &person.account_id,
                    SubscriptionRequest {
                        target_account_id: bot.account_id.clone(),
                        bundle_code: None,
                    },
                )
                .expect("subscribe");
            subscribers.push(person);
        }
        let bystander = TestIdentity::new();
        broker
            .register_account(bystander.registration("Carol"))
            .expect("register");
        broker
            .add_device(
                &bystander.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "mac".to_string(),
                    label: "mac".to_string(),
                },
            )
            .expect("device");

        let sent = broker
            .bot_broadcast(
                &bot.account_id,
                BotBroadcastRequest {
                    plaintext_b64: encode_b64(b"announcement"),
                    push_behavior: None,
                    push_preview: Some("announcement".to_string()),
                    push_image_url: None,
                },
            )
            .expect("broadcast")
            .0;

        assert_eq!(sent.len(), 2);
        let recipients: std::collections::HashSet<String> = sent
            .iter()
            .map(|(_, envelope)| envelope.recipient_account_id.clone())
            .collect();
        assert!(recipients.contains(&subscribers[0].account_id));
        assert!(recipients.contains(&subscribers[1].account_id));
        assert!(!recipients.contains(&bystander.account_id));

        // Every broadcast copy is a distinct, bot-signed envelope.
        for (_, envelope) in &sent {
            verify_ed25519(
                &bot.signing_public_key,
                canonical_message(envelope).as_bytes(),
                &envelope.envelope_signature,
            )
            .expect("bot broadcast signature verifies");
        }
    }

    #[test]
    fn bot_add_does_not_reaccept_a_revoked_subscription() {
        // SAFETY: single-threaded test setup.
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let broker = Broker::new();
        let bot = broker
            .create_bot(Some("Echo".to_string()))
            .expect("create bot");
        let alice = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");

        broker
            .request_subscription(
                &alice.account_id,
                SubscriptionRequest {
                    target_account_id: bot.account_id.clone(),
                    bundle_code: None,
                },
            )
            .expect("subscribe");
        // The human mutes the bot.
        broker
            .revoke_subscription(
                &alice.account_id,
                SubscriptionRevoke {
                    other_account_id: bot.account_id.clone(),
                },
            )
            .expect("revoke");

        // Re-requesting toward a bot re-accepts (an explicit user re-add), but a muted bot cannot
        // send until then: prove the revoke blocks sends.
        let blocked = broker.bot_send_message(
            &bot.account_id,
            BotSendRequest {
                recipient_account_id: alice.account_id.clone(),
                plaintext_b64: encode_b64(b"nope"),
                push_behavior: None,
                push_preview: None,
                push_image_url: None,
            },
        );
        assert!(matches!(blocked, Err(BrokerError::SubscriptionRequired)));
    }

    #[test]
    fn fans_out_one_account_message_to_all_recipient_devices() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();

        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .register_account(bob.registration("Bob"))
            .expect("register bob");

        for (account_id, device_id) in [
            (&alice.account_id, "alice-mac"),
            (&alice.account_id, "alice-phone"),
            (&bob.account_id, "bob-bot"),
        ] {
            broker
                .add_device(
                    account_id,
                    DeviceRegistration { device_key: None,
                        device_id: device_id.to_string(),
                        label: device_id.to_string(),
                    },
                )
                .expect("device");
        }

        broker
            .request_subscription(
                &bob.account_id,
                SubscriptionRequest {
                    target_account_id: alice.account_id.clone(),
                    bundle_code: None,
                },
            )
            .expect("request subscription");

        let lookup = broker
            .account_public(&alice.account_id)
            .expect("lookup alice");
        assert_eq!(lookup.account_id, alice.account_id);
        assert_eq!(
            lookup.active_device_ids,
            vec!["alice-mac".to_string(), "alice-phone".to_string()]
        );

        let pending = broker
            .pending_subscriptions(&alice.account_id)
            .expect("pending subscriptions");
        assert_eq!(pending.requests.len(), 1);
        assert_eq!(pending.requests[0].requester_account_id, bob.account_id);

        broker
            .accept_subscription(
                &alice.account_id,
                SubscriptionAccept {
                    requester_account_id: bob.account_id.clone(),
                },
            )
            .expect("accept subscription");

        assert!(
            broker
                .pending_subscriptions(&alice.account_id)
                .expect("pending after accept")
                .requests
                .is_empty()
        );

        let mut envelope = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: "msg-1".to_string(),
            accepted_at_ms: None,
            chat_id: None,
            client_message_id: None,
            target_client_message_id: None,
            thread_root_id: None,
            file_ids: None,
            supersede: None,
            sender_account_id: bob.account_id.clone(),
            sender_device_id: "bob-bot".to_string(),
            recipient_account_id: alice.account_id.clone(),
            sent_at: crate::clock::unix_seconds(),
            nonce: "message-nonce".to_string(),
            ciphertext: "encrypted-for-alice".to_string(),
            envelope_signature: String::new(),
            push_behavior: None,
            push_preview: None,
            push_image_url: None,
            server_sequence: None,
            delegated_by: None,
        };
        envelope.envelope_signature = bob.sign(&canonical_message(&envelope));

        let signed = bob.signed_request("bob-bot", "POST", "/v1/messages", b"{}", "send-1");
        let response = broker
            .send_message(&signed, envelope)
            .expect("message sent");

        assert_eq!(response.message_id, "msg-1");
        assert_eq!(response.server_sequence, 1);
        assert_eq!(
            response.delivered_device_ids,
            vec!["alice-mac".to_string(), "alice-phone".to_string()]
        );

        let mac_inbox = broker
            .pending_inbox(&alice.account_id, "alice-mac")
            .expect("mac inbox");
        let phone_inbox = broker
            .pending_inbox(&alice.account_id, "alice-phone")
            .expect("phone inbox");
        assert_eq!(mac_inbox.messages.len(), 1);
        assert_eq!(phone_inbox.messages.len(), 1);
        assert_eq!(mac_inbox.messages[0].envelope.server_sequence, Some(1));
        assert_eq!(phone_inbox.messages[0].envelope.server_sequence, Some(1));

        broker
            .ack_inbox(&alice.account_id, "alice-mac", vec!["msg-1".to_string()])
            .expect("ack mac");

        assert!(
            broker
                .pending_inbox(&alice.account_id, "alice-mac")
                .expect("mac inbox after ack")
                .messages
                .is_empty()
        );
        assert_eq!(
            broker
                .pending_inbox(&alice.account_id, "alice-phone")
                .expect("phone inbox after mac ack")
                .messages
                .len(),
            1
        );
    }

    #[test]
    fn self_sync_message_fans_out_to_other_devices_without_subscription() {
        let broker = Broker::new();
        let alice = TestIdentity::new();

        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");

        for device_id in ["alice-mac", "alice-phone"] {
            broker
                .add_device(
                    &alice.account_id,
                    DeviceRegistration { device_key: None,
                        device_id: device_id.to_string(),
                        label: device_id.to_string(),
                    },
                )
                .expect("device");
        }

        let mut envelope = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: "self-sync-1".to_string(),
            accepted_at_ms: None,
            chat_id: None,
            client_message_id: None,
            target_client_message_id: None,
            thread_root_id: None,
            file_ids: None,
            supersede: None,
            sender_account_id: alice.account_id.clone(),
            sender_device_id: "alice-mac".to_string(),
            recipient_account_id: alice.account_id.clone(),
            sent_at: crate::clock::unix_seconds(),
            nonce: "self-sync-nonce".to_string(),
            ciphertext: "encrypted-for-alice".to_string(),
            envelope_signature: String::new(),
            push_behavior: None,
            push_preview: None,
            push_image_url: None,
            server_sequence: None,
            delegated_by: None,
        };
        envelope.envelope_signature = alice.sign(&canonical_message(&envelope));

        let signed =
            alice.signed_request("alice-mac", "POST", "/v1/messages", b"{}", "send-self-1");
        let response = broker
            .send_message(&signed, envelope)
            .expect("self sync sent");

        assert_eq!(response.message_id, "self-sync-1");
        assert_eq!(
            response.delivered_device_ids,
            vec!["alice-phone".to_string()]
        );
        assert!(
            broker
                .pending_inbox(&alice.account_id, "alice-mac")
                .expect("mac inbox")
                .messages
                .is_empty()
        );
        assert_eq!(
            broker
                .pending_inbox(&alice.account_id, "alice-phone")
                .expect("phone inbox")
                .messages
                .len(),
            1
        );
    }

    #[test]
    fn accepted_subscription_request_is_idempotent() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();

        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .register_account(bob.registration("Bob"))
            .expect("register bob");

        broker
            .request_subscription(
                &alice.account_id,
                SubscriptionRequest {
                    target_account_id: bob.account_id.clone(),
                    bundle_code: None,
                },
            )
            .expect("request subscription");
        broker
            .accept_subscription(
                &bob.account_id,
                SubscriptionAccept {
                    requester_account_id: alice.account_id.clone(),
                },
            )
            .expect("accept subscription");

        let repeated = broker
            .request_subscription(
                &alice.account_id,
                SubscriptionRequest {
                    target_account_id: bob.account_id.clone(),
                    bundle_code: None,
                },
            )
            .expect("repeat request");

        assert_eq!(repeated.state, SubscriptionState::Accepted);
        assert!(
            broker
                .pending_subscriptions(&bob.account_id)
                .expect("pending after repeat")
                .requests
                .is_empty()
        );
    }

    #[test]
    fn stores_roster_entries_with_public_contact_details() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();

        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .register_account(bob.registration("Bob"))
            .expect("register bob");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "alice-mac".to_string(),
                    label: "Alice Mac".to_string(),
                },
            )
            .expect("alice device");
        broker
            .add_device(
                &bob.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "bob-bot".to_string(),
                    label: "Bob Bot".to_string(),
                },
            )
            .expect("bob device");

        let upserted = broker
            .upsert_roster_entry(
                &alice.account_id,
                "alice-mac",
                &bob.account_id,
                RosterEntryUpsert {
                    display_name: Some("Echo".to_string()),
                    kind: Some("bot".to_string()),
                },
            )
            .expect("upsert roster");
        assert_eq!(upserted.account_id, bob.account_id);
        assert_eq!(upserted.display_name.as_deref(), Some("Echo"));
        assert_eq!(upserted.profile_display_name.as_deref(), Some("Bob"));
        assert_eq!(upserted.roster_display_name.as_deref(), Some("Echo"));
        assert_eq!(upserted.kind, "bot");
        // A roster entry alone is no relationship: no subscription, no device ids (S-45).
        assert_eq!(upserted.active_device_ids, Vec::<String>::new());

        let roster = broker
            .roster(&alice.account_id, "alice-mac")
            .expect("read roster");
        assert_eq!(roster.contacts.len(), 1);
        assert_eq!(roster.contacts[0], upserted);

        let removed = broker
            .remove_roster_entry(&alice.account_id, "alice-mac", &bob.account_id)
            .expect("remove roster");
        assert!(removed.removed);
        assert!(
            broker
                .roster(&alice.account_id, "alice-mac")
                .expect("read empty roster")
                .contacts
                .is_empty()
        );
    }

    #[test]
    fn a_roster_removal_is_a_tombstone_every_device_sees_until_the_contact_is_added_again() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        broker.register_account(alice.registration("Alice")).expect("register alice");
        broker.register_account(bob.registration("Bob")).expect("register bob");
        for device in ["alice-mac", "alice-phone"] {
            broker
                .add_device(
                    &alice.account_id,
                    DeviceRegistration { device_key: None,
                        device_id: device.to_string(),
                        label: device.to_string(),
                    },
                )
                .expect("alice device");
        }
        let add = |device: &str, name: &str| {
            broker.upsert_roster_entry(
                &alice.account_id,
                device,
                &bob.account_id,
                RosterEntryUpsert {
                    display_name: Some(name.to_string()),
                    kind: Some("person".to_string()),
                },
            )
        };
        add("alice-mac", "Bob").expect("add bob");

        let removed = broker
            .remove_roster_entry(&alice.account_id, "alice-mac", &bob.account_id)
            .expect("remove bob");
        assert!(removed.removed);
        assert!(removed.removed_at > 0);
        // The sibling device sees the removal, so it drops its copy instead of uploading it again.
        let roster = broker.roster(&alice.account_id, "alice-phone").expect("sibling roster");
        assert!(roster.contacts.is_empty());
        assert_eq!(
            roster.removed,
            vec![RosterRemoval {
                account_id: bob.account_id.clone(),
                removed_at: removed.removed_at,
            }]
        );
        // Removing again is idempotent and keeps the first removal time.
        let again = broker
            .remove_roster_entry(&alice.account_id, "alice-mac", &bob.account_id)
            .expect("remove again");
        assert!(!again.removed);
        assert_eq!(
            broker.roster(&alice.account_id, "alice-mac").expect("roster").removed[0].removed_at,
            removed.removed_at
        );

        // Re-adding — from any device — clears the tombstone everywhere.
        let readded = add("alice-phone", "Bob again").expect("re-add bob");
        assert_eq!(readded.display_name.as_deref(), Some("Bob again"));
        let roster = broker.roster(&alice.account_id, "alice-mac").expect("roster");
        assert_eq!(roster.contacts.len(), 1);
        assert!(roster.removed.is_empty());

        // Self is never a contact; an account the broker does not know removes as a no-op.
        assert!(matches!(
            broker.remove_roster_entry(&alice.account_id, "alice-mac", &alice.account_id),
            Err(BrokerError::InvalidInput(_))
        ));
        let unknown = broker
            .remove_roster_entry(&alice.account_id, "alice-mac", "unknown-account")
            .expect("unknown contact");
        assert!(!unknown.removed);
        assert!(
            broker
                .roster(&alice.account_id, "alice-mac")
                .expect("roster")
                .removed
                .is_empty()
        );
    }

    #[test]
    fn a_server_trusted_bot_added_without_a_kind_is_a_bot() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        broker.register_account(alice.registration("Alice")).expect("register alice");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "alice-mac".to_string(),
                    label: "Alice Mac".to_string(),
                },
            )
            .expect("alice device");
        // SAFETY: single-threaded test setup; the value is the same across all bot tests.
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let bot = broker.create_bot(Some("Apps".to_string())).expect("create bot");
        let contact = broker
            .upsert_roster_entry(
                &alice.account_id,
                "alice-mac",
                &bot.account_id,
                RosterEntryUpsert {
                    display_name: None,
                    kind: None,
                },
            )
            .expect("add bot");
        assert_eq!(contact.kind, "bot");
        // Its messages are read on the server, and everyone who has it is told so; a person's are their own.
        assert_eq!(contact.trust, "server");
        assert_eq!(broker.account_public(&bot.account_id).expect("bot").trust, "server");
        assert_eq!(broker.account_public(&alice.account_id).expect("alice").trust, "e2e");
        let roster = broker.roster(&alice.account_id, "alice-mac").expect("roster");
        assert_eq!(roster.contacts[0].trust, "server");
    }

    #[test]
    fn an_account_that_declares_itself_a_bot_is_one_in_every_roster() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let wika = TestIdentity::new();

        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .register_account(wika.registration("Wika"))
            .expect("register wika");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "alice-mac".to_string(),
                    label: "Alice Mac".to_string(),
                },
            )
            .expect("alice device");
        broker
            .upsert_roster_entry(
                &alice.account_id,
                "alice-mac",
                &wika.account_id,
                RosterEntryUpsert {
                    display_name: None,
                    kind: Some("person".to_string()),
                },
            )
            .expect("alice's guess");

        let seen_by_alice = |broker: &Broker| {
            let roster = broker
                .roster(&alice.account_id, "alice-mac")
                .expect("read roster");
            let public = broker
                .account_public(&wika.account_id)
                .expect("public account");
            (roster.contacts[0].kind.clone(), public.kind)
        };
        let profile = |kind: Option<&str>| AccountProfileUpdate {
            display_name: None,
            avatar: AccountAvatarUpdate::Unchanged,
            kind: kind.map(str::to_string),
            accepts_calls: None,
            notification_sound: None,
        };
        assert_eq!(seen_by_alice(&broker), ("person".into(), "person".into()));

        let declared = broker
            .update_account_profile(&wika.account_id, profile(Some("bot")))
            .expect("declare bot");
        assert_eq!(declared.kind, "bot");
        assert_eq!(declared.display_name.as_deref(), Some("Wika"));
        assert_eq!(seen_by_alice(&broker), ("bot".into(), "bot".into()));

        // An update without a kind keeps the declaration; declaring "person" withdraws it.
        broker
            .update_account_profile(&wika.account_id, profile(None))
            .expect("plain update");
        assert_eq!(seen_by_alice(&broker), ("bot".into(), "bot".into()));
        broker
            .update_account_profile(&wika.account_id, profile(Some("person")))
            .expect("withdraw");
        assert_eq!(seen_by_alice(&broker), ("person".into(), "person".into()));

        let refused = broker.update_account_profile(&wika.account_id, profile(Some("robot")));
        assert!(matches!(refused, Err(BrokerError::InvalidInput(_))));
    }

    #[test]
    fn a_bot_says_it_takes_calls_and_every_roster_shows_it() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let wika = TestIdentity::new();
        broker.register_account(alice.registration("Alice")).expect("register alice");
        broker.register_account(wika.registration("Wika")).expect("register wika");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None, device_id: "alice-mac".to_string(), label: "Alice Mac".to_string() },
            )
            .expect("alice device");
        broker
            .upsert_roster_entry(
                &alice.account_id,
                "alice-mac",
                &wika.account_id,
                RosterEntryUpsert { display_name: None, kind: None },
            )
            .expect("alice adds wika");
        let seen_by_alice = |broker: &Broker| {
            let roster = broker.roster(&alice.account_id, "alice-mac").expect("read roster");
            let public = broker.account_public(&wika.account_id).expect("public account");
            (roster.contacts[0].accepts_calls, public.accepts_calls)
        };
        let profile = |accepts_calls: Option<bool>| AccountProfileUpdate {
            display_name: None,
            avatar: AccountAvatarUpdate::Unchanged,
            kind: Some("bot".to_string()),
            accepts_calls,
            notification_sound: None,
        };
        assert_eq!(seen_by_alice(&broker), (false, false));

        let declared = broker
            .update_account_profile(&wika.account_id, profile(Some(true)))
            .expect("takes calls");
        assert!(declared.accepts_calls);
        assert_eq!(seen_by_alice(&broker), (true, true));
        let json = serde_json::to_value(&declared).unwrap();
        assert_eq!(json["accepts_calls"], true);

        // An update without the field keeps it; false withdraws it, and the field is then left out.
        broker.update_account_profile(&wika.account_id, profile(None)).expect("plain update");
        assert_eq!(seen_by_alice(&broker), (true, true));
        let withdrawn = broker
            .update_account_profile(&wika.account_id, profile(Some(false)))
            .expect("withdraw");
        assert_eq!(seen_by_alice(&broker), (false, false));
        let json = serde_json::to_value(&withdrawn).unwrap();
        assert!(json.get("accepts_calls").is_none(), "{json}");
        let roster = serde_json::to_value(broker.roster(&alice.account_id, "alice-mac").unwrap()).unwrap();
        assert!(roster["contacts"][0].get("accepts_calls").is_none(), "{roster}");
    }

    #[test]
    fn a_message_knocks_with_the_bots_sound_or_the_persons_circle() {
        // docs/protocol.md "Notification sounds".
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let wika = TestIdentity::new();
        let petya = TestIdentity::new();
        broker.register_account(alice.registration("Alice")).expect("register alice");
        broker.register_account(wika.registration("Wika")).expect("register wika");
        broker.register_account(petya.registration("Petya")).expect("register petya");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None, device_id: "alice-mac".to_string(), label: "Alice Mac".to_string() },
            )
            .expect("alice device");
        for contact in [&wika.account_id, &petya.account_id] {
            broker
                .upsert_roster_entry(
                    &alice.account_id,
                    "alice-mac",
                    contact,
                    RosterEntryUpsert { display_name: None, kind: None },
                )
                .expect("alice adds a contact");
        }
        let sound_of = |broker: &Broker, account_id: &str| {
            let roster = broker.roster(&alice.account_id, "alice-mac").expect("read roster");
            let in_roster = roster
                .contacts
                .iter()
                .find(|contact| contact.account_id == account_id)
                .expect("in the roster")
                .notification_sound
                .clone();
            let public = broker.account_public(account_id).expect("public account").notification_sound;
            assert_eq!(in_roster, public);
            public
        };
        let profile = |kind: Option<&str>, sound: Option<Option<&str>>| AccountProfileUpdate {
            display_name: None,
            avatar: AccountAvatarUpdate::Unchanged,
            kind: kind.map(str::to_string),
            accepts_calls: None,
            notification_sound: sound.map(|sound| sound.map(str::to_string)),
        };
        // People knock by circle: a member is family, an outer account friends.
        assert_eq!(sound_of(&broker, &petya.account_id), "family");
        broker.set_account_circle(&petya.account_id, "outer").expect("petya is outer");
        assert_eq!(sound_of(&broker, &petya.account_id), "friends");
        // A person's chosen sound is kept but not used.
        broker
            .update_account_profile(&petya.account_id, profile(None, Some(Some("ladder"))))
            .expect("a person may choose");
        assert_eq!(sound_of(&broker, &petya.account_id), "friends");

        // A bot: rise until it chooses, then its own; omitted keeps it, "" or null clears it.
        broker.update_account_profile(&wika.account_id, profile(Some("bot"), None)).expect("bot");
        assert_eq!(sound_of(&broker, &wika.account_id), "rise");
        let chose = broker
            .update_account_profile(&wika.account_id, profile(None, Some(Some("high-ladder"))))
            .expect("choose");
        assert_eq!(chose.notification_sound, "high-ladder");
        assert_eq!(sound_of(&broker, &wika.account_id), "high-ladder");
        broker.update_account_profile(&wika.account_id, profile(None, None)).expect("keep");
        assert_eq!(sound_of(&broker, &wika.account_id), "high-ladder");
        broker.update_account_profile(&wika.account_id, profile(None, Some(Some(" ")))).expect("clear");
        assert_eq!(sound_of(&broker, &wika.account_id), "rise");
        broker.update_account_profile(&wika.account_id, profile(None, Some(Some("woodpecker")))).expect("choose");
        broker.update_account_profile(&wika.account_id, profile(None, Some(None))).expect("null clears");
        assert_eq!(sound_of(&broker, &wika.account_id), "rise");
        // A people sound or an unknown one is refused.
        for refused in ["family", "friends", "tao", "Rise"] {
            let result = broker.update_account_profile(&wika.account_id, profile(None, Some(Some(refused))));
            assert!(matches!(result, Err(BrokerError::InvalidInput(_))), "{refused}");
        }
        // The JSON always carries it.
        let json = serde_json::to_value(broker.account_public(&wika.account_id).unwrap()).unwrap();
        assert_eq!(json["notification_sound"], "rise");
        // Absent, null and a value deserialize apart.
        let parsed = |body: &str| serde_json::from_str::<AccountProfileUpdate>(body).unwrap().notification_sound;
        assert_eq!(parsed("{}"), None);
        assert_eq!(parsed(r#"{"notification_sound": null}"#), Some(None));
        assert_eq!(parsed(r#"{"notification_sound": "run"}"#), Some(Some("run".to_string())));
    }

    #[test]
    fn the_bot_sounds_are_the_catalogs() {
        // docs/notification-sounds.json is the catalog the clients ship.
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../docs/notification-sounds.json");
        let Ok(text) = std::fs::read_to_string(&path) else {
            return; // a snapshot of the broker alone has no docs
        };
        let catalog: serde_json::Value = serde_json::from_str(&text).expect("catalog JSON");
        let ids = |kind: &str| -> Vec<String> {
            catalog["sounds"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|sound| sound["for"] == kind)
                .map(|sound| sound["id"].as_str().unwrap().to_string())
                .collect()
        };
        assert_eq!(ids("bot"), crate::protocol::BOT_NOTIFICATION_SOUNDS);
        assert_eq!(ids("people"), crate::protocol::PEOPLE_NOTIFICATION_SOUNDS);
        assert_eq!(catalog["bot_default"], "rise");
        assert_eq!(catalog["circles"]["member"], "family");
        assert_eq!(catalog["circles"]["outer"], "friends");
    }

    #[test]
    fn schema_28_adds_accepts_calls_off_for_every_account() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration28-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        drop(Broker::new_persistent(&path).unwrap());
        let db = Connection::open(&path).unwrap();
        db.execute(
            "INSERT INTO accounts (account_id, signing_public_key, encryption_public_key, created_at)
             VALUES ('old-account', 'sign', 'encrypt', 1782730113000)",
            [],
        )
        .unwrap();
        db.execute_batch("ALTER TABLE accounts DROP COLUMN accepts_calls; PRAGMA user_version = 27;")
            .unwrap();
        drop(db);
        drop(Broker::new_persistent(&path).unwrap());
        let db = Connection::open(&path).unwrap();
        assert_eq!(db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 49);
        assert_eq!(
            db.query_row(
                "SELECT accepts_calls FROM accounts WHERE account_id = 'old-account'",
                [],
                |r| r.get::<_, i64>(0),
            )
            .unwrap(),
            0
        );
        drop(db);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn schema_29_adds_the_freeze_columns_with_nobody_frozen() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration29-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        drop(Broker::new_persistent(&path).unwrap());
        let db = Connection::open(&path).unwrap();
        db.execute(
            "INSERT INTO accounts (account_id, signing_public_key, encryption_public_key, created_at)
             VALUES ('old-account', 'sign', 'encrypt', 1782730113000)",
            [],
        )
        .unwrap();
        db.execute_batch(
            "ALTER TABLE accounts DROP COLUMN frozen_by; ALTER TABLE accounts DROP COLUMN frozen_at;
             ALTER TABLE reports DROP COLUMN resolution_action; PRAGMA user_version = 28;",
        )
        .unwrap();
        drop(db);
        for _ in 0..2 {
            let broker = Broker::new_persistent(&path).unwrap();
            assert!(!broker.is_frozen("old-account").unwrap());
            drop(broker);
            let db = Connection::open(&path).unwrap();
            assert_eq!(db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 49);
            let frozen: (Option<i64>, Option<String>) = db
                .query_row(
                    "SELECT frozen_at, frozen_by FROM accounts WHERE account_id = 'old-account'",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            assert_eq!(frozen, (None, None));
            let refused = db.execute(
                "INSERT INTO reports (report_id, reporter_account_id, reported_account_id, reason,
                    request_sha256, created_at, resolution_action)
                 VALUES ('r', 'a', 'b', 'spam', 'x', 1, 'banned')",
                [],
            );
            assert!(refused.is_err(), "only 'frozen' or NULL");
        }
        let _ = std::fs::remove_file(path);
    }

    /// Schema 30 (docs/protocol.md "Envelope v2", "Thread Summaries"): a schema 29 database keeps
    /// its envelopes as v1 (`envelope_version` NULL, banners too) and loses its thread summaries
    /// with their plain text; running it again changes nothing.
    #[test]
    fn schema_30_keeps_stored_envelopes_as_v1_and_drops_thread_summaries() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration30-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        drop(Broker::new_persistent(&path).unwrap());
        let db = Connection::open(&path).unwrap();
        db.execute_batch(
            "ALTER TABLE encrypted_messages DROP COLUMN envelope_version;
             ALTER TABLE chat_banners DROP COLUMN envelope_version;
             CREATE TABLE thread_summaries (owner_account_id TEXT, peer_account_id TEXT,
                 thread_root_id TEXT, summary TEXT, updated_by_account_id TEXT,
                 updated_by_device_id TEXT, updated_at INTEGER);
             INSERT INTO thread_summaries VALUES ('a', 'b', 'root', 'the plain text', 'b', 'd', 1);
             INSERT INTO accounts (account_id, signing_public_key, encryption_public_key, created_at)
                 VALUES ('a', 'sign', 'encrypt', 1), ('b', 'sign', 'encrypt', 1);
             INSERT INTO encrypted_messages (message_id, sender_account_id, sender_device_id,
                 recipient_account_id, sent_at, server_sequence, nonce, ciphertext,
                 envelope_signature, accepted_at)
                 VALUES ('old', 'b', 'd', 'a', 1, 1, 'n', 'c', 's', 1);
             INSERT INTO chat_banners (bot_account_id, viewer_account_id, message_id,
                 sender_device_id, sent_at, nonce, ciphertext, envelope_signature, updated_at)
                 VALUES ('b', 'a', 'banner', 'd', 1, 'n', 'c', 's', 1);
             PRAGMA user_version = 29;",
        )
        .unwrap();
        drop(db);
        for _ in 0..2 {
            drop(Broker::new_persistent(&path).unwrap());
            let db = Connection::open(&path).unwrap();
            assert_eq!(db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 49);
            let tables: i64 = db
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE name = 'thread_summaries'",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(tables, 0);
            let versions: (Option<String>, Option<String>) = db
                .query_row(
                    "SELECT (SELECT envelope_version FROM encrypted_messages WHERE message_id = 'old'),
                            (SELECT envelope_version FROM chat_banners WHERE message_id = 'banner')",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            assert_eq!(versions, (None, None));
        }
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn rejects_invalid_roster_entries() {
        let broker = Broker::new();
        let alice = TestIdentity::new();

        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "alice-mac".to_string(),
                    label: "Alice Mac".to_string(),
                },
            )
            .expect("alice device");

        let missing = broker.upsert_roster_entry(
            &alice.account_id,
            "alice-mac",
            "missing-account",
            RosterEntryUpsert {
                display_name: None,
                kind: Some("person".to_string()),
            },
        );
        assert!(matches!(missing, Err(BrokerError::AccountNotFound)));

        let self_add = broker.upsert_roster_entry(
            &alice.account_id,
            "alice-mac",
            &alice.account_id,
            RosterEntryUpsert {
                display_name: None,
                kind: Some("person".to_string()),
            },
        );
        assert!(matches!(self_add, Err(BrokerError::InvalidInput(_))));

        let bad_kind = broker.upsert_roster_entry(
            &alice.account_id,
            "alice-mac",
            &alice.account_id,
            RosterEntryUpsert {
                display_name: None,
                kind: Some("team".to_string()),
            },
        );
        assert!(matches!(bad_kind, Err(BrokerError::InvalidInput(_))));
    }

    #[test]
    fn updates_account_profile_for_public_lookup_and_contact_bundles() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();

        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .register_account(bob.registration("Bob"))
            .expect("register bob");

        let avatar = test_avatar();
        let public = broker
            .update_account_profile(
                &bob.account_id,
                AccountProfileUpdate {
                    display_name: Some("Echo Bot".to_string()),
                    avatar: AccountAvatarUpdate::Set(avatar.clone()),
                    kind: None,
                    accepts_calls: None,
                    notification_sound: None,
                },
            )
            .expect("update profile");

        assert_eq!(public.display_name.as_deref(), Some("Echo Bot"));
        assert_eq!(public.avatar, Some(avatar.clone()));

        let response = broker
            .create_contact_bundle(
                &alice.account_id,
                ContactBundleCreateRequest {
                    title: Some("Bots".to_string()),
                    account_ids: vec![bob.account_id.clone()],
                    expires_at: None,
                },
            )
            .expect("create bundle");
        assert_eq!(
            response.contacts[0].display_name.as_deref(),
            Some("Echo Bot")
        );
        assert_eq!(response.contacts[0].avatar, Some(avatar));
    }

    #[test]
    fn profile_update_preserves_or_clears_avatar_explicitly() {
        let broker = Broker::new();
        let alice = TestIdentity::new();

        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");

        let avatar = test_avatar();
        broker
            .update_account_profile(
                &alice.account_id,
                AccountProfileUpdate {
                    display_name: Some("Alice".to_string()),
                    avatar: AccountAvatarUpdate::Set(avatar.clone()),
                    kind: None,
                    accepts_calls: None,
                    notification_sound: None,
                },
            )
            .expect("set avatar");

        let renamed = broker
            .update_account_profile(
                &alice.account_id,
                AccountProfileUpdate {
                    display_name: Some("Alice Mobile".to_string()),
                    avatar: AccountAvatarUpdate::Unchanged,
                    kind: None,
                    accepts_calls: None,
                    notification_sound: None,
                },
            )
            .expect("rename without avatar");
        assert_eq!(renamed.display_name.as_deref(), Some("Alice Mobile"));
        assert_eq!(renamed.avatar, Some(avatar));

        let cleared = broker
            .update_account_profile(
                &alice.account_id,
                AccountProfileUpdate {
                    display_name: Some("".to_string()),
                    avatar: AccountAvatarUpdate::Clear,
                    kind: None,
                    accepts_calls: None,
                    notification_sound: None,
                },
            )
            .expect("clear profile");
        assert_eq!(cleared.display_name, None);
        assert_eq!(cleared.avatar, None);
    }

    fn test_avatar_video(size: usize) -> Vec<u8> {
        let mut video = b"\x00\x00\x00\x18ftypisom\x00\x00\x02\x00isomiso2".to_vec();
        video.resize(size, 7);
        video
    }

    fn avatar_video_upload(video: &[u8]) -> AccountAvatarVideoUpload {
        AccountAvatarVideoUpload {
            mime_type: "video/mp4".to_string(),
            data: encode_b64(video),
        }
    }

    #[test]
    fn video_avatar_is_stored_listed_as_metadata_and_dropped_with_its_still() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .register_account(bob.registration("Bob"))
            .expect("register bob");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "alice-mac".to_string(),
                    label: "Alice Mac".to_string(),
                },
            )
            .expect("alice device");
        let still = |avatar| AccountProfileUpdate {
            display_name: None,
            avatar,
            kind: None,
            accepts_calls: None,
            notification_sound: None,
        };
        broker
            .update_account_profile(
                &bob.account_id,
                still(AccountAvatarUpdate::Set(test_avatar())),
            )
            .expect("set still");
        assert!(broker.avatar_video(&bob.account_id).unwrap().is_none());

        let video = test_avatar_video(4096);
        let metadata = AccountAvatarVideo {
            mime_type: "video/mp4".to_string(),
            sha256: sha256_hex(&video),
            size_bytes: 4096,
        };
        let public = broker
            .set_avatar_video(&bob.account_id, avatar_video_upload(&video))
            .expect("set video");
        assert_eq!(public.avatar, Some(test_avatar()));
        assert_eq!(public.avatar_video, Some(metadata.clone()));
        let stored = broker
            .avatar_video(&bob.account_id)
            .unwrap()
            .expect("stored");
        assert_eq!(
            (
                stored.mime_type.as_str(),
                stored.data.as_slice(),
                stored.sha256.as_str()
            ),
            ("video/mp4", video.as_slice(), metadata.sha256.as_str())
        );
        assert_eq!(
            broker.account_public(&bob.account_id).unwrap().avatar_video,
            Some(metadata.clone())
        );
        let roster = broker
            .upsert_roster_entry(
                &alice.account_id,
                "alice-mac",
                &bob.account_id,
                RosterEntryUpsert {
                    display_name: None,
                    kind: Some("person".to_string()),
                },
            )
            .expect("upsert roster");
        assert_eq!(roster.avatar_video, Some(metadata.clone()));
        assert_eq!(
            broker
                .roster(&alice.account_id, "alice-mac")
                .unwrap()
                .contacts[0]
                .avatar_video,
            Some(metadata.clone())
        );
        let bundle = broker
            .create_contact_bundle(
                &bob.account_id,
                ContactBundleCreateRequest {
                    title: None,
                    account_ids: vec![bob.account_id.clone()],
                    expires_at: None,
                },
            )
            .expect("create bundle");
        assert_eq!(bundle.contacts[0].avatar_video, Some(metadata.clone()));
        // Account JSON names the video; its bytes are only at the video's own route.
        let json = serde_json::to_string(&roster).unwrap();
        assert!(json.contains(&metadata.sha256) && !json.contains(&encode_b64(&video)));

        // A profile update that leaves the still alone, or re-sends the stored one, keeps the video;
        // a different still or none drops it.
        let renamed = broker
            .update_account_profile(
                &bob.account_id,
                AccountProfileUpdate {
                    display_name: Some("Bobby".to_string()),
                    avatar: AccountAvatarUpdate::Unchanged,
                    kind: None,
                    accepts_calls: None,
                    notification_sound: None,
                },
            )
            .expect("rename");
        assert_eq!(renamed.avatar_video, Some(metadata.clone()));
        let resent = broker
            .update_account_profile(
                &bob.account_id,
                still(AccountAvatarUpdate::Set(test_avatar())),
            )
            .expect("same still");
        assert_eq!(resent.avatar_video, Some(metadata));
        let replaced = broker
            .update_account_profile(
                &bob.account_id,
                still(AccountAvatarUpdate::Set(AccountAvatar {
                    data: encode_b64(b"another still"),
                    ..test_avatar()
                })),
            )
            .expect("new still");
        assert_eq!(replaced.avatar_video, None);
        assert!(broker.avatar_video(&bob.account_id).unwrap().is_none());
        assert!(
            !serde_json::to_string(&replaced)
                .unwrap()
                .contains("avatar_video")
        );
        broker
            .set_avatar_video(&bob.account_id, avatar_video_upload(&video))
            .expect("set video again");
        let cleared = broker
            .update_account_profile(&bob.account_id, still(AccountAvatarUpdate::Clear))
            .expect("clear still");
        assert_eq!(cleared.avatar_video, None);

        broker
            .set_avatar_video(&bob.account_id, avatar_video_upload(&video))
            .expect("set video once more");
        assert_eq!(
            broker
                .delete_avatar_video(&bob.account_id)
                .unwrap()
                .avatar_video,
            None
        );
        assert!(broker.avatar_video(&bob.account_id).unwrap().is_none());
        broker
            .delete_avatar_video(&bob.account_id)
            .expect("deleting again is fine");
        assert!(matches!(
            broker.delete_avatar_video("nobody"),
            Err(BrokerError::AccountNotFound)
        ));
    }

    #[test]
    fn video_avatar_must_be_an_mp4_of_at_most_four_mib() {
        let broker = Broker::new();
        let bob = TestIdentity::new();
        broker
            .register_account(bob.registration("Bob"))
            .expect("register bob");
        let max = 4 * 1024 * 1024;
        let invalid = |mime_type: &str, data: String| match broker.set_avatar_video(
            &bob.account_id,
            AccountAvatarVideoUpload {
                mime_type: mime_type.to_string(),
                data,
            },
        ) {
            Err(BrokerError::InvalidInput(message)) => message,
            other => panic!("{mime_type}: {other:?}"),
        };
        let wrong_size = format!("avatar video must be 1-{max} bytes");
        let not_mp4 = "avatar video must be an MP4 file starting with an ftyp box";
        assert_eq!(
            invalid("video/quicktime", encode_b64(&test_avatar_video(64))),
            "avatar video must be video/mp4"
        );
        assert_eq!(
            invalid("video/mp4", "not base64!".to_string()),
            "avatar video data must be base64url"
        );
        assert_eq!(invalid("video/mp4", String::new()), wrong_size);
        assert_eq!(
            invalid("video/mp4", encode_b64(&test_avatar_video(max + 1))),
            wrong_size
        );
        let mut moov = test_avatar_video(64);
        moov[4..8].copy_from_slice(b"moov");
        assert_eq!(invalid("video/mp4", encode_b64(&moov)), not_mp4);
        assert_eq!(invalid("video/mp4", encode_b64(b"ftyp")), not_mp4);
        let largest = broker
            .set_avatar_video(
                &bob.account_id,
                avatar_video_upload(&test_avatar_video(max)),
            )
            .expect("largest video");
        assert_eq!(largest.avatar_video.unwrap().size_bytes, max as i64);
    }

    #[test]
    fn creates_contact_bundle_with_short_qr_payload() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        let echo = TestIdentity::new();

        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .register_account(bob.registration("Bob"))
            .expect("register bob");
        broker
            .register_account(echo.registration("Echo"))
            .expect("register echo");

        let response = broker
            .create_contact_bundle(
                &alice.account_id,
                ContactBundleCreateRequest {
                    title: Some("Family".to_string()),
                    account_ids: vec![
                        bob.account_id.clone(),
                        echo.account_id.clone(),
                        bob.account_id.clone(),
                    ],
                    expires_at: None,
                },
            )
            .expect("create bundle");

        assert_eq!(response.title.as_deref(), Some("Family"));
        assert_eq!(response.issuer_account_id, alice.account_id);
        assert_eq!(
            response
                .contacts
                .iter()
                .map(|contact| contact.account_id.clone())
                .collect::<Vec<_>>(),
            vec![bob.account_id.clone(), echo.account_id.clone()]
        );
        assert_eq!(
            response.short_path,
            format!("/v1/contact-bundles/{}", response.code)
        );
        assert_eq!(response.bundle_url, response.short_path);
        assert_eq!(
            response.qr_payload,
            format!("taos://contact-bundle/{}", response.code)
        );

        let lookup = broker
            .contact_bundle(&response.code)
            .expect("lookup contact bundle");
        assert_eq!(lookup, response);
    }

    #[test]
    fn rejects_expired_contact_bundle_creation() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();

        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .register_account(bob.registration("Bob"))
            .expect("register bob");

        let result = broker.create_contact_bundle(
            &alice.account_id,
            ContactBundleCreateRequest {
                title: None,
                account_ids: vec![bob.account_id],
                expires_at: Some(crate::clock::unix_seconds() - 1),
            },
        );

        assert!(matches!(result, Err(BrokerError::InvalidInput(_))));
    }

    /// docs/protocol.md "Contact Bundle Invites": the target's own bundle accepts a request at once
    /// only while it stands; once it has expired the request waits for the target as any other.
    #[test]
    fn an_expired_own_bundle_does_not_accept_a_subscription() {
        let path = std::env::temp_dir().join(format!(
            "tao-silence-store-test-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).expect("clock").as_nanos()
        ));
        let broker = Broker::new_persistent(&path).expect("persistent broker");
        let (alice, bob) = (TestIdentity::new(), TestIdentity::new());
        broker.register_account(alice.registration("Alice")).expect("register alice");
        broker.register_account(bob.registration("Bob")).expect("register bob");
        let bundle = broker
            .create_contact_bundle(
                &bob.account_id,
                ContactBundleCreateRequest {
                    title: None,
                    account_ids: vec![bob.account_id.clone()],
                    expires_at: Some(crate::clock::unix_seconds() + 3600),
                },
            )
            .expect("bob's bundle");
        Connection::open(&path)
            .unwrap()
            .execute("UPDATE contact_bundles SET expires_at = 1 WHERE code = ?1", [&bundle.code])
            .unwrap();

        let request = broker
            .request_subscription(
                &alice.account_id,
                SubscriptionRequest {
                    target_account_id: bob.account_id.clone(),
                    bundle_code: Some(bundle.code.clone()),
                },
            )
            .expect("request");
        assert_eq!(request.state, SubscriptionState::Requested);
        drop(broker);
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
    }

    #[test]
    fn persistent_broker_restores_accounts_devices_and_messages() {
        let path = std::env::temp_dir().join(format!(
            "tao-silence-store-test-{}.sqlite3",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .expect("clock")
                .as_nanos()
        ));
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();

        {
            let broker = Broker::new_persistent(&path).expect("persistent broker");
            broker
                .register_account(alice.registration("Alice"))
                .expect("register alice");
            broker
                .register_account(bob.registration("Bob"))
                .expect("register bob");
            broker
                .update_account_profile(
                    &alice.account_id,
                    AccountProfileUpdate {
                        display_name: Some("Alice Prime".to_string()),
                        avatar: AccountAvatarUpdate::Set(test_avatar()),
                        kind: None,
                        accepts_calls: None,
                        notification_sound: None,
                    },
                )
                .expect("update alice profile");

            for (account_id, device_id) in [
                (&alice.account_id, "alice-mac"),
                (&bob.account_id, "bob-bot"),
            ] {
                broker
                    .add_device(
                        account_id,
                        DeviceRegistration { device_key: None,
                            device_id: device_id.to_string(),
                            label: device_id.to_string(),
                        },
                    )
                    .expect("device");
            }

            broker
                .request_subscription(
                    &bob.account_id,
                    SubscriptionRequest {
                        target_account_id: alice.account_id.clone(),
                        bundle_code: None,
                    },
                )
                .expect("request subscription");
            broker
                .accept_subscription(
                    &alice.account_id,
                    SubscriptionAccept {
                        requester_account_id: bob.account_id.clone(),
                    },
                )
                .expect("accept subscription");

            let mut envelope = MessageEnvelope {
                version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
                message_id: "persisted-msg".to_string(),
                accepted_at_ms: None,
                chat_id: None,
                client_message_id: None,
                target_client_message_id: None,
                thread_root_id: None,
                file_ids: None,
                supersede: None,
                sender_account_id: bob.account_id.clone(),
                sender_device_id: "bob-bot".to_string(),
                recipient_account_id: alice.account_id.clone(),
                sent_at: crate::clock::unix_seconds(),
                nonce: "persisted-nonce".to_string(),
                ciphertext: "persisted-ciphertext".to_string(),
                envelope_signature: String::new(),
                push_behavior: None,
                push_preview: None,
                push_image_url: None,
                server_sequence: None,
                delegated_by: None,
            };
            envelope.envelope_signature = bob.sign(&canonical_message(&envelope));
            let signed = bob.signed_request("bob-bot", "POST", "/v1/messages", b"{}", "send-1");
            broker
                .send_message(&signed, envelope)
                .expect("message sent");
            broker
                .register_push_token(
                    &alice.account_id,
                    "alice-mac",
                    PushTokenRegistration {
                        push_tag: None,
                        accepts: Vec::new(),
                        platform: "apns".to_string(),
                        environment: Some("development".to_string()),
                        token: "abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890".to_string(),
                        bundle_id: Some("org.example.TaoS".to_string()),
                    },
                )
                .expect("register push token");
            broker
                .upsert_roster_entry(
                    &alice.account_id,
                    "alice-mac",
                    &bob.account_id,
                    RosterEntryUpsert {
                        display_name: Some("Echo".to_string()),
                        kind: Some("bot".to_string()),
                    },
                )
                .expect("add roster entry");
            broker
                .create_contact_bundle(
                    &bob.account_id,
                    ContactBundleCreateRequest {
                        title: Some("Bots".to_string()),
                        account_ids: vec![alice.account_id.clone()],
                        expires_at: None,
                    },
                )
                .expect("create contact bundle");

            let signed_alice =
                alice.signed_request("alice-mac", "POST", "/v1/chats/bob/pins", b"{}", "pin-1");
            broker
                .pin_message(
                    &signed_alice,
                    &bob.account_id,
                    PinMessageRequest {
                        message_ref: ChatMessageRef {
                            client_message_id: Some("client-persisted-msg".to_string()),
                            transport_message_id: Some("persisted-msg".to_string()),
                        },
                    },
                )
                .expect("pin persisted message");

            let signed_bob = bob.signed_request(
                "bob-bot",
                "PUT",
                "/v1/bot/chats/alice/banner",
                b"{}",
                "banner-1",
            );
            broker
                .set_chat_banner(
                    &signed_bob,
                    &alice.account_id,
                    test_envelope(
                        &bob,
                        "bob-bot",
                        &alice.account_id,
                        "persisted-banner",
                        1_600,
                    ),
                )
                .expect("set persisted banner");
        }

        let broker = Broker::new_persistent(&path).expect("reopened broker");
        let alice_public = broker
            .account_public(&alice.account_id)
            .expect("alice public");
        assert_eq!(
            alice_public.active_device_ids,
            vec!["alice-mac".to_string()]
        );
        assert_eq!(alice_public.display_name.as_deref(), Some("Alice Prime"));
        assert_eq!(alice_public.avatar, Some(test_avatar()));
        assert_eq!(
            broker
                .pending_inbox(&alice.account_id, "alice-mac")
                .expect("restored inbox")
                .messages
                .len(),
            1
        );
        let push_token = broker
            .push_token_for_device(&alice.account_id, "alice-mac")
            .expect("restored push token");
        assert_eq!(push_token.platform, "apns");
        assert_eq!(push_token.environment, "development");
        assert_eq!(push_token.token, "abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890");
        assert_eq!(push_token.bundle_id, "org.example.TaoS");
        let roster = broker
            .roster(&alice.account_id, "alice-mac")
            .expect("restored roster");
        assert_eq!(roster.contacts.len(), 1);
        assert_eq!(roster.contacts[0].account_id, bob.account_id);
        assert_eq!(roster.contacts[0].display_name.as_deref(), Some("Echo"));
        assert_eq!(roster.contacts[0].kind, "bot");
        let restored_code = broker
            .first_contact_bundle_code()
            .expect("contact bundle code");
        let restored_bundle = broker
            .contact_bundle(&restored_code)
            .expect("restored contact bundle");
        assert_eq!(restored_bundle.title.as_deref(), Some("Bots"));
        assert_eq!(restored_bundle.contacts.len(), 1);
        assert_eq!(restored_bundle.contacts[0].account_id, alice.account_id);
        let restored_pins = broker
            .chat_pins(&alice.account_id, "alice-mac", &bob.account_id)
            .expect("restored pins");
        assert_eq!(restored_pins.pins.len(), 1);
        assert_eq!(
            restored_pins.pins[0]
                .message_ref
                .transport_message_id
                .as_deref(),
            Some("persisted-msg")
        );
        let restored_banner = broker
            .chat_banner(&alice.account_id, "alice-mac", &bob.account_id)
            .expect("restored banner")
            .banner
            .expect("banner");
        assert_eq!(restored_banner.envelope.message_id, "persisted-banner");
        assert_eq!(restored_banner.envelope.version.as_deref(), Some("v2"));

        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn message_sequence_migration_backfills_existing_rows() {
        let connection = Connection::open_in_memory().expect("sqlite");
        connection
            .execute_batch(
                "
                CREATE TABLE encrypted_messages (
                    message_id TEXT PRIMARY KEY,
                    sender_account_id TEXT NOT NULL,
                    sender_device_id TEXT NOT NULL,
                    recipient_account_id TEXT NOT NULL,
                    sent_at INTEGER NOT NULL,
                    nonce TEXT NOT NULL,
                    ciphertext TEXT NOT NULL,
                    envelope_signature TEXT NOT NULL
                );
                INSERT INTO encrypted_messages
                    (message_id, sender_account_id, sender_device_id, recipient_account_id, sent_at, nonce, ciphertext, envelope_signature)
                VALUES
                    ('m1', 'alice', 'alice-mac', 'alice', 1000, 'n1', 'c1', 's1'),
                    ('m2', 'bot', 'bot-device', 'alice', 1000, 'n2', 'c2', 's2');
                ",
            )
            .expect("old schema");

        ensure_message_sequence_column(&connection).expect("migration");

        let mut statement = connection
            .prepare("SELECT message_id, server_sequence FROM encrypted_messages ORDER BY rowid")
            .expect("select");
        let rows = statement
            .query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
            })
            .expect("rows")
            .collect::<Result<Vec<_>, _>>()
            .expect("row values");
        assert_eq!(rows, vec![("m1".to_string(), 1), ("m2".to_string(), 2)]);
    }

    fn test_envelope(
        sender: &TestIdentity,
        sender_device: &str,
        recipient_account_id: &str,
        message_id: &str,
        sent_at: i64,
    ) -> MessageEnvelope {
        let mut envelope = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: message_id.to_string(),
            sender_account_id: sender.account_id.clone(),
            accepted_at_ms: None,
            chat_id: None,
            client_message_id: None,
            target_client_message_id: None,
            thread_root_id: None,
            file_ids: None,
            supersede: None,
            sender_device_id: sender_device.to_string(),
            recipient_account_id: recipient_account_id.to_string(),
            sent_at,
            nonce: format!("nonce-{message_id}"),
            ciphertext: format!("ciphertext-{message_id}"),
            envelope_signature: String::new(),
            push_behavior: None,
            push_preview: None,
            push_image_url: None,
            server_sequence: None,
            delegated_by: None,
        };
        envelope.envelope_signature = sender.sign(&canonical_message(&envelope));
        envelope
    }

    #[test]
    fn a_device_nobody_uses_sleeps_and_catches_up_when_it_returns() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        for device in ["mac", "phone"] {
            broker
                .add_device(
                    &alice.account_id,
                    DeviceRegistration { device_key: None,
                        device_id: device.to_string(),
                        label: device.to_string(),
                    },
                )
                .expect("device");
        }
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
        let send = |message_id: &str| {
            let envelope = test_envelope(&alice, "mac", &alice.account_id, message_id, now);
            let signed = alice.signed_request(
                "mac",
                "POST",
                "/v1/messages",
                b"{}",
                &format!("send-{message_id}"),
            );
            broker
                .send_message(&signed, envelope)
                .expect("send")
                .delivered_device_ids
        };
        assert_eq!(send("before"), vec!["phone".to_string()]);

        // Everyone unseen "for -1 s" sleeps, but a device on a live socket is awake by definition.
        let awake = HashSet::from([(alice.account_id.clone(), "mac".to_string())]);
        let slept = broker.sleep_idle_devices(-1, &awake).expect("sleep");
        assert_eq!(slept, vec![(alice.account_id.clone(), "phone".to_string())]);
        assert_eq!(broker.stats().dormant_device_count, 1);
        assert!(send("while-asleep").is_empty()); // no copies pile up for the sleeping phone

        // The phone comes back: its first signed request wakes it, and it gets what it missed.
        let signed = alice.signed_request("phone", "GET", "/v1/inbox/phone", b"", "wake");
        broker
            .verify_signed_request(&signed, "GET", "/v1/inbox/phone", b"", true)
            .expect("wake");
        let mut missed: Vec<String> = broker
            .pending_inbox(&alice.account_id, "phone")
            .expect("inbox")
            .messages
            .into_iter()
            .map(|item| item.envelope.message_id)
            .collect();
        missed.sort();
        assert_eq!(missed, vec!["before".to_string(), "while-asleep".to_string()]);
        assert_eq!(send("after"), vec!["phone".to_string()]);
        assert_eq!(broker.stats().dormant_device_count, 0);
    }

    fn send_test_message(
        broker: &Broker,
        sender: &TestIdentity,
        sender_device: &str,
        recipient_account_id: &str,
        message_id: &str,
        sent_at: i64,
    ) {
        let envelope = test_envelope(
            sender,
            sender_device,
            recipient_account_id,
            message_id,
            sent_at,
        );
        let signed = sender.signed_request(
            sender_device,
            "POST",
            "/v1/messages",
            b"{}",
            &format!("send-{message_id}"),
        );
        broker
            .send_message(&signed, envelope)
            .expect("send message");
    }

    fn accepted_pair() -> (Broker, TestIdentity, TestIdentity) {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .register_account(bob.registration("Bob"))
            .expect("register bob");
        for (account_id, device_id) in [
            (&alice.account_id, "alice-mac"),
            (&bob.account_id, "bob-bot"),
        ] {
            broker
                .add_device(
                    account_id,
                    DeviceRegistration { device_key: None,
                        device_id: device_id.to_string(),
                        label: device_id.to_string(),
                    },
                )
                .expect("device");
        }
        broker
            .request_subscription(
                &bob.account_id,
                SubscriptionRequest {
                    target_account_id: alice.account_id.clone(),
                    bundle_code: None,
                },
            )
            .expect("request subscription");
        broker
            .accept_subscription(
                &alice.account_id,
                SubscriptionAccept {
                    requester_account_id: bob.account_id.clone(),
                },
            )
            .expect("accept subscription");
        (broker, alice, bob)
    }

    #[test]
    fn stores_pins_and_returns_history_window_around_transport_message() {
        let (broker, alice, bob) = accepted_pair();

        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m1", 1_000);
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m2", 1_001);
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m3", 1_002);

        let signed =
            alice.signed_request("alice-mac", "POST", "/v1/chats/bob/pins", b"{}", "pin-1");
        let pin = broker
            .pin_message(
                &signed,
                &bob.account_id,
                PinMessageRequest {
                    message_ref: ChatMessageRef {
                        client_message_id: Some("client-m2".to_string()),
                        transport_message_id: Some("m2".to_string()),
                    },
                },
            )
            .expect("pin message");
        assert_eq!(
            pin.message_ref.client_message_id.as_deref(),
            Some("client-m2")
        );
        assert_eq!(pin.message_ref.transport_message_id.as_deref(), Some("m2"));

        let duplicate =
            alice.signed_request("alice-mac", "POST", "/v1/chats/bob/pins", b"{}", "pin-2");
        broker
            .pin_message(
                &duplicate,
                &bob.account_id,
                PinMessageRequest {
                    message_ref: ChatMessageRef {
                        client_message_id: None,
                        transport_message_id: Some("m2".to_string()),
                    },
                },
            )
            .expect("replace duplicate pin");

        let pins = broker
            .chat_pins(&alice.account_id, "alice-mac", &bob.account_id)
            .expect("pins");
        assert_eq!(pins.pins.len(), 1);
        assert_eq!(
            pins.pins[0].message_ref.transport_message_id.as_deref(),
            Some("m2")
        );

        let around = broker
            .history_around(&alice.account_id, "alice-mac", "m2", 3)
            .expect("history around");
        assert_eq!(
            around
                .messages
                .iter()
                .map(|envelope| envelope.message_id.clone())
                .collect::<Vec<_>>(),
            vec!["m1".to_string(), "m2".to_string(), "m3".to_string()]
        );

        let removed = broker
            .unpin_message(
                &alice.account_id,
                "alice-mac",
                &bob.account_id,
                &pins.pins[0].pin_id,
            )
            .expect("unpin");
        assert_eq!(
            removed.message_ref.transport_message_id.as_deref(),
            Some("m2")
        );
        assert!(
            broker
                .chat_pins(&alice.account_id, "alice-mac", &bob.account_id)
                .expect("pins after unpin")
                .pins
                .is_empty()
        );
    }

    #[test]
    fn bot_stores_banner_for_viewer_chat() {
        let (broker, alice, bob) = accepted_pair();
        let signed = bob.signed_request(
            "bob-bot",
            "PUT",
            "/v1/bot/chats/alice/banner",
            b"{}",
            "banner-1",
        );
        let banner_envelope =
            test_envelope(&bob, "bob-bot", &alice.account_id, "banner-msg", 1_100);

        let banner = broker
            .set_chat_banner(&signed, &alice.account_id, banner_envelope.clone())
            .expect("set banner");
        assert_eq!(banner.bot_account_id, bob.account_id);
        assert_eq!(banner.viewer_account_id, alice.account_id);
        assert_eq!(banner.envelope.message_id, "banner-msg");

        let viewer_banner = broker
            .chat_banner(&alice.account_id, "alice-mac", &bob.account_id)
            .expect("viewer banner")
            .banner
            .expect("banner visible to viewer");
        assert_eq!(viewer_banner.envelope.message_id, "banner-msg");

        let bot_banner = broker
            .bot_chat_banner(&bob.account_id, "bob-bot", &alice.account_id)
            .expect("bot banner")
            .banner
            .expect("banner visible to bot");
        assert_eq!(bot_banner.envelope.message_id, "banner-msg");
        assert_eq!(bot_banner.envelope, viewer_banner.envelope);
        assert_eq!(viewer_banner.envelope.version.as_deref(), Some("v2"));
    }

    #[test]
    fn retains_history_after_ack_and_serves_account_scoped_history() {
        let (broker, alice, bob) = accepted_pair();

        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m1", 1_000);
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m2", 1_001);

        broker
            .ack_inbox(&alice.account_id, "alice-mac", vec!["m1".to_string()])
            .expect("ack m1");

        // Acking removes a message from the pending inbox but not from durable history.
        let inbox = broker
            .pending_inbox(&alice.account_id, "alice-mac")
            .expect("pending inbox");
        assert_eq!(
            inbox
                .messages
                .iter()
                .map(|message| message.envelope.message_id.clone())
                .collect::<Vec<_>>(),
            vec!["m2".to_string()]
        );

        let history = broker
            .history(&alice.account_id, "alice-mac", 50, None)
            .expect("history");
        assert_eq!(
            history
                .messages
                .iter()
                .map(|envelope| envelope.message_id.clone())
                .collect::<Vec<_>>(),
            vec!["m2".to_string(), "m1".to_string()]
        );
        assert!(!history.has_more);

        // A page smaller than the backlog flags that more is available, newest first.
        let page = broker
            .history(&alice.account_id, "alice-mac", 1, None)
            .expect("history page");
        assert_eq!(page.messages.len(), 1);
        assert_eq!(page.messages[0].message_id, "m2");
        assert!(page.has_more);

        // The `before` cursor pages backwards by sent_at.
        let older = broker
            .history(&alice.account_id, "alice-mac", 50, Some(1_001))
            .expect("older history");
        assert_eq!(
            older
                .messages
                .iter()
                .map(|envelope| envelope.message_id.clone())
                .collect::<Vec<_>>(),
            vec!["m1".to_string()]
        );
    }

    #[test]
    fn self_sync_sent_messages_appear_in_sender_history() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "alice-mac".to_string(),
                    label: "alice-mac".to_string(),
                },
            )
            .expect("device");

        // A single-device account sending a self-sync copy has no sibling delivery, yet the
        // envelope must still be retained so a future device can rebuild sent history.
        send_test_message(
            &broker,
            &alice,
            "alice-mac",
            &alice.account_id,
            "self-1",
            2_000,
        );

        let history = broker
            .history(&alice.account_id, "alice-mac", 50, None)
            .expect("history");
        assert_eq!(history.messages.len(), 1);
        assert_eq!(history.messages[0].message_id, "self-1");
    }

    #[test]
    fn history_orders_same_second_messages_by_server_acceptance() {
        let (broker, alice, bob) = accepted_pair();

        send_test_message(
            &broker,
            &alice,
            "alice-mac",
            &alice.account_id,
            "z-question",
            2_000,
        );
        send_test_message(
            &broker,
            &bob,
            "bob-bot",
            &alice.account_id,
            "a-answer",
            2_000,
        );

        let history = broker
            .history(&alice.account_id, "alice-mac", 50, None)
            .expect("history");
        assert_eq!(
            history
                .messages
                .iter()
                .map(|envelope| envelope.message_id.clone())
                .collect::<Vec<_>>(),
            vec!["a-answer".to_string(), "z-question".to_string()]
        );
    }

    #[test]
    fn history_exposes_acceptance_sequence_for_clock_skewed_replay() {
        let (broker, alice, bob) = accepted_pair();

        send_test_message(
            &broker,
            &alice,
            "alice-mac",
            &alice.account_id,
            "question",
            2_000,
        );
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "answer", 1_999);

        let history = broker
            .history(&alice.account_id, "alice-mac", 50, None)
            .expect("history");
        assert_eq!(
            history
                .messages
                .iter()
                .map(|envelope| envelope.message_id.clone())
                .collect::<Vec<_>>(),
            vec!["question".to_string(), "answer".to_string()]
        );
        assert!(
            history.server_sequences["question"] < history.server_sequences["answer"],
            "clients should replay clock-skewed history by broker acceptance order"
        );
    }

    #[test]
    fn pending_inbox_orders_clock_skewed_messages_by_server_acceptance() {
        let (broker, alice, bob) = accepted_pair();

        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m1", 2_000);
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m2", 1_999);

        let inbox = broker
            .pending_inbox(&alice.account_id, "alice-mac")
            .expect("pending inbox");
        assert_eq!(
            inbox
                .messages
                .iter()
                .map(|message| message.envelope.message_id.clone())
                .collect::<Vec<_>>(),
            vec!["m1".to_string(), "m2".to_string()]
        );
    }

    #[test]
    fn admin_lists_accounts_chats_and_messages() {
        let (broker, alice, bob) = accepted_pair();

        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m1", 1_000);
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m2", 1_001);

        let accounts = broker.admin_accounts();
        let alice_summary = accounts
            .accounts
            .iter()
            .find(|account| account.account_id == alice.account_id)
            .expect("alice account");
        assert_eq!(alice_summary.display_name.as_deref(), Some("Alice"));
        assert_eq!(alice_summary.devices.len(), 1);
        assert_eq!(alice_summary.devices[0].device_id, "alice-mac");
        assert_eq!(alice_summary.sent_message_count, 0);
        assert_eq!(alice_summary.received_message_count, 2);
        assert_eq!(alice_summary.pending_delivery_count, 2);

        let chats = broker.admin_chats();
        assert_eq!(chats.chats.len(), 1);
        let expected_chat_key = subscription_key(&alice.account_id, &bob.account_id);
        assert_eq!(chats.chats[0].account_a, expected_chat_key.0);
        assert_eq!(chats.chats[0].account_b, expected_chat_key.1);
        assert_eq!(chats.chats[0].message_count, 2);
        assert_eq!(chats.chats[0].pending_delivery_count, 2);
        assert_eq!(chats.chats[0].first_sent_at, 1_000_000);
        assert_eq!(chats.chats[0].last_sent_at, 1_001_000);

        let messages = broker
            .admin_messages(
                Some(&bob.account_id),
                Some(&alice.account_id),
                None,
                None,
                1,
                None,
            )
            .expect("admin messages");
        assert_eq!(messages.messages.len(), 1);
        assert!(messages.has_more);
        assert_eq!(messages.messages[0].envelope.message_id, "m2");
        assert_eq!(messages.messages[0].deliveries.len(), 1);
        assert_eq!(messages.messages[0].deliveries[0].state, "pending");

        let chat_messages = broker
            .admin_messages(
                None,
                None,
                Some(&alice.account_id),
                Some(&bob.account_id),
                50,
                None,
            )
            .expect("admin chat messages");
        assert_eq!(
            chat_messages
                .messages
                .iter()
                .map(|message| message.envelope.message_id.clone())
                .collect::<Vec<_>>(),
            vec!["m2".to_string(), "m1".to_string()]
        );
    }

    #[test]
    fn admin_send_message_delivers_valid_envelopes_without_subscription() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();

        broker
            .register_account(alice.registration("Alice"))
            .expect("register alice");
        broker
            .register_account(bob.registration("Bob"))
            .expect("register bob");
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "alice-mac".to_string(),
                    label: "alice-mac".to_string(),
                },
            )
            .expect("alice device");
        broker
            .add_device(
                &bob.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "bob-bot".to_string(),
                    label: "bob-bot".to_string(),
                },
            )
            .expect("bob device");

        let mut envelope = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: "admin-post-1".to_string(),
            accepted_at_ms: None,
            chat_id: None,
            client_message_id: None,
            target_client_message_id: None,
            thread_root_id: None,
            file_ids: None,
            supersede: None,
            sender_account_id: bob.account_id.clone(),
            sender_device_id: "bob-bot".to_string(),
            recipient_account_id: alice.account_id.clone(),
            sent_at: 1_500,
            nonce: "admin-post-nonce".to_string(),
            ciphertext: "admin-post-ciphertext".to_string(),
            envelope_signature: String::new(),
            push_behavior: None,
            push_preview: None,
            push_image_url: None,
            server_sequence: None,
            delegated_by: None,
        };
        envelope.envelope_signature = bob.sign(&canonical_message(&envelope));

        let response = broker
            .admin_send_message(envelope)
            .expect("admin send message");
        assert_eq!(response.message_id, "admin-post-1");
        assert_eq!(response.delivered_device_ids, vec!["alice-mac".to_string()]);

        let inbox = broker
            .pending_inbox(&alice.account_id, "alice-mac")
            .expect("pending inbox");
        assert_eq!(inbox.messages[0].envelope.message_id, "admin-post-1");
    }

    #[test]
    fn admin_delete_message_removes_history_and_pending_delivery() {
        let (broker, alice, bob) = accepted_pair();

        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m1", 1_000);
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m2", 1_001);

        let deleted = broker.admin_delete_message("m1").expect("delete m1");
        assert!(deleted.removed);
        assert_eq!(deleted.message_id, "m1");

        let history = broker
            .history(&alice.account_id, "alice-mac", 50, None)
            .expect("history");
        assert_eq!(
            history
                .messages
                .iter()
                .map(|envelope| envelope.message_id.clone())
                .collect::<Vec<_>>(),
            vec!["m2".to_string()]
        );

        let inbox = broker
            .pending_inbox(&alice.account_id, "alice-mac")
            .expect("pending inbox");
        assert_eq!(
            inbox
                .messages
                .iter()
                .map(|message| message.envelope.message_id.clone())
                .collect::<Vec<_>>(),
            vec!["m2".to_string()]
        );

        let repeated = broker
            .admin_delete_message("m1")
            .expect("delete missing m1");
        assert!(!repeated.removed);
    }

    #[test]
    fn admin_delete_chat_messages_removes_bidirectional_history() {
        let (broker, alice, bob) = accepted_pair();

        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m1", 1_000);
        send_test_message(&broker, &alice, "alice-mac", &bob.account_id, "m2", 1_001);

        let deleted = broker
            .admin_delete_chat_messages(&alice.account_id, &bob.account_id)
            .expect("delete chat messages");
        assert_eq!(deleted.account_a, alice.account_id);
        assert_eq!(deleted.account_b, bob.account_id);
        assert_eq!(
            deleted.removed_message_ids,
            vec!["m1".to_string(), "m2".to_string()]
        );

        assert!(
            broker
                .history(&alice.account_id, "alice-mac", 50, None)
                .expect("alice history")
                .messages
                .is_empty()
        );
        assert!(
            broker
                .history(&bob.account_id, "bob-bot", 50, None)
                .expect("bob history")
                .messages
                .is_empty()
        );
        assert!(broker.admin_chats().chats.is_empty());
    }

    #[test]
    fn prunes_oldest_delivered_history_beyond_limit() {
        let (mut broker, alice, bob) = accepted_pair();
        broker.set_history_limit(2);

        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m0", 1_000);
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m1", 1_001);
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m2", 1_002);

        // Three pending messages stay even past the limit, because pending deliveries are never
        // pruned.
        assert_eq!(
            broker
                .history(&alice.account_id, "alice-mac", 50, None)
                .expect("history")
                .messages
                .len(),
            3
        );

        broker
            .ack_inbox(
                &alice.account_id,
                "alice-mac",
                vec!["m0".to_string(), "m1".to_string()],
            )
            .expect("ack");

        // Once m0 and m1 are delivered, the next send prunes the two oldest delivered messages.
        send_test_message(&broker, &bob, "bob-bot", &alice.account_id, "m3", 1_003);

        let history = broker
            .history(&alice.account_id, "alice-mac", 50, None)
            .expect("history");
        assert_eq!(
            history
                .messages
                .iter()
                .map(|envelope| envelope.message_id.clone())
                .collect::<Vec<_>>(),
            vec!["m3".to_string(), "m2".to_string()]
        );
    }

    #[test]
    fn exact_message_retry_is_idempotent_and_conflicting_id_is_rejected() {
        let (broker, alice, bob) = accepted_pair();
        let envelope = test_envelope(
            &bob,
            "bob-bot",
            &alice.account_id,
            "stable-message-id",
            1_000,
        );
        let first = bob.signed_request(
            "bob-bot",
            "POST",
            "/v1/messages",
            b"{}",
            "duplicate-first",
        );
        let first_response = broker
            .send_message(&first, envelope.clone())
            .expect("first send");

        broker
            .revoke_subscription(
                &bob.account_id,
                SubscriptionRevoke {
                    other_account_id: alice.account_id.clone(),
                },
            )
            .expect("revoke after accepted send");
        let retry = bob.signed_request(
            "bob-bot",
            "POST",
            "/v1/messages",
            b"{}",
            "duplicate-retry",
        );
        let retried = broker
            .send_message(&retry, envelope.clone())
            .expect("exact retry remains accepted");
        assert_eq!(retried.delivered_device_ids, vec!["alice-mac"]);
        assert_eq!(retried.server_sequence, first_response.server_sequence);

        let mut conflict = envelope;
        conflict.ciphertext = "different-ciphertext".to_string();
        conflict.envelope_signature = bob.sign(&canonical_message(&conflict));
        let conflicting_request = bob.signed_request(
            "bob-bot",
            "POST",
            "/v1/messages",
            b"{}",
            "duplicate-conflict",
        );
        assert!(matches!(
            broker.send_message(&conflicting_request, conflict),
            Err(BrokerError::MessageConflict)
        ));
        assert_eq!(
            broker
                .pending_inbox(&alice.account_id, "alice-mac")
                .expect("inbox")
                .messages
                .len(),
            1
        );
    }

    #[test]
    fn request_nonce_replay_protection_survives_restart() {
        let path = std::env::temp_dir().join(format!(
            "tao-silence-nonce-test-{}.sqlite3",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .expect("clock")
                .as_nanos()
        ));
        let alice = TestIdentity::new();
        let signed = {
            let broker = Broker::new_persistent(&path).expect("persistent broker");
            broker
                .register_account(alice.registration("Alice"))
                .expect("account");
            broker
                .add_device(
                    &alice.account_id,
                    DeviceRegistration { device_key: None,
                        device_id: "alice-mac".to_string(),
                        label: "Mac".to_string(),
                    },
                )
                .expect("device");
            let signed = alice.signed_request(
                "alice-mac",
                "GET",
                "/v1/roster",
                b"",
                "restart-safe-nonce",
            );
            broker
                .verify_signed_request(&signed, "GET", "/v1/roster", b"", true)
                .expect("first request");
            signed
        };

        let reopened = Broker::new_persistent(&path).expect("reopened broker");
        assert!(matches!(
            reopened.verify_signed_request(&signed, "GET", "/v1/roster", b"", true),
            Err(BrokerError::ReplayDetected)
        ));
        drop(reopened);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn push_metadata_survives_restart() {
        let path = std::env::temp_dir().join(format!(
            "tao-silence-push-test-{}.sqlite3",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .expect("clock")
                .as_nanos()
        ));
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        {
            let broker = Broker::new_persistent(&path).expect("persistent broker");
            for (identity, name, device_id) in [
                (&alice, "Alice", "alice-mac"),
                (&bob, "Bob", "bob-bot"),
            ] {
                broker
                    .register_account(identity.registration(name))
                    .expect("account");
                broker
                    .add_device(
                        &identity.account_id,
                        DeviceRegistration { device_key: None,
                            device_id: device_id.to_string(),
                            label: device_id.to_string(),
                        },
                    )
                    .expect("device");
            }
            broker
                .request_subscription(
                    &bob.account_id,
                    SubscriptionRequest {
                        target_account_id: alice.account_id.clone(),
                        bundle_code: None,
                    },
                )
                .expect("request");
            broker
                .accept_subscription(
                    &alice.account_id,
                    SubscriptionAccept {
                        requester_account_id: bob.account_id.clone(),
                    },
                )
                .expect("accept");
            let mut envelope = test_envelope(
                &bob,
                "bob-bot",
                &alice.account_id,
                "push-persisted",
                1_000,
            );
            envelope.push_behavior = Some(PushBehavior::Suppress);
            envelope.push_preview = Some("preview".to_string());
            envelope.push_image_url = Some("https://example.invalid/image.png".to_string());
            envelope.envelope_signature = bob.sign(&canonical_message(&envelope));
            let signed = bob.signed_request(
                "bob-bot",
                "POST",
                "/v1/messages",
                b"{}",
                "push-send",
            );
            broker
                .send_message(&signed, envelope)
                .expect("send with push metadata");
        }

        let reopened = Broker::new_persistent(&path).expect("reopened broker");
        let envelope = reopened
            .history(&alice.account_id, "alice-mac", 10, None)
            .expect("history")
            .messages
            .into_iter()
            .next()
            .expect("message");
        assert_eq!(envelope.push_behavior, Some(PushBehavior::Suppress));
        // Schema 27: push_preview is retired and never stored; a push picture comes only from a
        // server-trusted bot (bot_send_message keeps its own).
        assert_eq!(envelope.push_preview, None);
        assert_eq!(envelope.push_image_url, None);
        drop(reopened);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn sequence_cursor_pages_same_timestamp_without_skips() {
        let (broker, alice, bob) = accepted_pair();
        for index in 0..5 {
            send_test_message(
                &broker,
                &bob,
                "bob-bot",
                &alice.account_id,
                &format!("cursor-{index}"),
                1_000,
            );
        }
        let mut before_sequence = Some(i64::MAX);
        let mut message_ids = Vec::new();
        loop {
            let page = broker
                .history_page(
                    &alice.account_id,
                    "alice-mac",
                    2,
                    None,
                    before_sequence,
                )
                .expect("history page");
            message_ids.extend(
                page.messages
                    .iter()
                    .map(|message| message.message_id.clone()),
            );
            if !page.has_more {
                break;
            }
            before_sequence = page.next_before_sequence;
        }
        message_ids.sort();
        message_ids.dedup();
        assert_eq!(message_ids.len(), 5);
    }

    #[test]
    fn legacy_timestamp_cursor_pages_clock_skewed_messages_without_skips() {
        let (broker, alice, bob) = accepted_pair();
        for (index, sent_at) in [5_000, 1_000, 4_000, 2_000, 3_000].into_iter().enumerate() {
            send_test_message(
                &broker,
                &bob,
                "bob-bot",
                &alice.account_id,
                &format!("legacy-{index}"),
                sent_at,
            );
        }

        let mut before_sent_at = None;
        let mut message_ids = Vec::new();
        loop {
            let page = broker
                .history_page(
                    &alice.account_id,
                    "alice-mac",
                    2,
                    before_sent_at,
                    None,
                )
                .expect("legacy history page");
            message_ids.extend(
                page.messages
                    .iter()
                    .map(|message| message.message_id.clone()),
            );
            if !page.has_more {
                break;
            }
            before_sent_at = page.messages.iter().map(|message| message.sent_at).min();
        }

        message_ids.sort();
        message_ids.dedup();
        assert_eq!(message_ids.len(), 5);
    }

    #[test]
    fn sqlite_foreign_keys_are_enabled() {
        assert!(Broker::new().foreign_keys_enabled());
    }

    fn self_sync_grant() -> DelegationGrant {
        DelegationGrant {
            scope: "self-sync".to_string(),
        }
    }

    /// Alice (two devices) and Bob, a bot on `bob-bot`, with an accepted subscription.
    fn delegation_pair() -> (Broker, TestIdentity, TestIdentity) {
        let (broker, alice, bob) = accepted_pair();
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "alice-phone".to_string(),
                    label: "alice-phone".to_string(),
                },
            )
            .expect("alice phone");
        (broker, alice, bob)
    }

    /// Alice's own self-sync copy, written and signed by `delegate` on `delegate_device`.
    fn delegated_envelope(
        owner: &TestIdentity,
        delegate: &TestIdentity,
        delegate_device: &str,
        message_id: &str,
    ) -> MessageEnvelope {
        let mut envelope = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: message_id.to_string(),
            sender_account_id: owner.account_id.clone(),
            sender_device_id: delegate_device.to_string(),
            accepted_at_ms: None,
            chat_id: None,
            client_message_id: None,
            target_client_message_id: None,
            thread_root_id: None,
            file_ids: None,
            supersede: None,
            recipient_account_id: owner.account_id.clone(),
            sent_at: 1_000,
            nonce: format!("nonce-{message_id}"),
            ciphertext: format!("ciphertext-{message_id}"),
            envelope_signature: String::new(),
            push_behavior: None,
            push_preview: None,
            push_image_url: None,
            server_sequence: None,
            delegated_by: None,
        };
        envelope.envelope_signature = delegate.sign(&canonical_message(&envelope));
        envelope
    }

    fn send_delegated(
        broker: &Broker,
        delegate: &TestIdentity,
        delegate_device: &str,
        envelope: MessageEnvelope,
    ) -> Result<SendMessageResponse, BrokerError> {
        let signed = delegate.signed_request(
            delegate_device,
            "POST",
            "/v1/delegated-messages",
            b"{}",
            &format!("delegated-{}", envelope.message_id),
        );
        broker.send_delegated_message(&signed, envelope)
    }

    #[test]
    fn delegation_grant_is_idempotent_listed_and_revoked() {
        let (broker, alice, bob) = delegation_pair();

        let granted = broker
            .grant_delegation(&alice.account_id, &bob.account_id, self_sync_grant())
            .expect("grant");
        assert_eq!(granted.delegate_account_id, bob.account_id);
        assert_eq!(granted.scope, "self-sync");
        let regranted = broker
            .grant_delegation(&alice.account_id, &bob.account_id, self_sync_grant())
            .expect("repeated grant");
        assert_eq!(regranted, granted);
        assert_eq!(
            broker
                .delegations(&alice.account_id)
                .expect("list")
                .delegations,
            vec![granted]
        );
        assert!(
            broker
                .delegations(&bob.account_id)
                .expect("delegate list")
                .delegations
                .is_empty()
        );

        broker
            .revoke_delegation(&alice.account_id, &bob.account_id)
            .expect("revoke");
        broker
            .revoke_delegation(&alice.account_id, &bob.account_id)
            .expect("repeated revoke");
        assert!(
            broker
                .delegations(&alice.account_id)
                .expect("list after revoke")
                .delegations
                .is_empty()
        );
    }

    #[test]
    fn delegation_grant_requires_accepted_subscription_and_self_sync_scope() {
        let (broker, alice, bob) = delegation_pair();
        let carol = TestIdentity::new();
        broker
            .register_account(carol.registration("Carol"))
            .expect("register carol");

        assert!(matches!(
            broker.grant_delegation(&alice.account_id, &carol.account_id, self_sync_grant()),
            Err(BrokerError::SubscriptionRequired)
        ));
        assert!(matches!(
            broker.grant_delegation(&alice.account_id, "missing-account", self_sync_grant()),
            Err(BrokerError::AccountNotFound)
        ));
        assert!(matches!(
            broker.grant_delegation(
                &alice.account_id,
                &bob.account_id,
                DelegationGrant {
                    scope: "everything".to_string(),
                },
            ),
            Err(BrokerError::InvalidInput(_))
        ));
        assert!(matches!(
            broker.grant_delegation(&alice.account_id, &alice.account_id, self_sync_grant()),
            Err(BrokerError::InvalidInput(_))
        ));

        broker
            .revoke_subscription(
                &alice.account_id,
                SubscriptionRevoke {
                    other_account_id: bob.account_id.clone(),
                },
            )
            .expect("revoke subscription");
        assert!(matches!(
            broker.grant_delegation(&alice.account_id, &bob.account_id, self_sync_grant()),
            Err(BrokerError::SubscriptionRequired)
        ));
        assert!(
            broker
                .delegations(&alice.account_id)
                .expect("list")
                .delegations
                .is_empty()
        );
    }

    #[test]
    fn delegated_self_sync_reaches_every_owner_device_with_delegated_by() {
        let (broker, alice, bob) = delegation_pair();
        broker
            .grant_delegation(&alice.account_id, &bob.account_id, self_sync_grant())
            .expect("grant");

        let envelope = delegated_envelope(&alice, &bob, "bob-bot", "delegated-1");
        assert!(!envelope.should_send_push_notification());
        let response =
            send_delegated(&broker, &bob, "bob-bot", envelope.clone()).expect("delegated send");
        assert_eq!(
            response.delivered_device_ids,
            vec!["alice-mac".to_string(), "alice-phone".to_string()]
        );

        for device_id in ["alice-mac", "alice-phone"] {
            let inbox = broker
                .pending_inbox(&alice.account_id, device_id)
                .expect("inbox");
            assert_eq!(inbox.messages.len(), 1);
            let delivered = &inbox.messages[0].envelope;
            assert_eq!(delivered.message_id, "delegated-1");
            assert_eq!(delivered.delegated_by.as_deref(), Some(bob.account_id.as_str()));
            assert_eq!(delivered.server_sequence, Some(response.server_sequence));
            assert!(!delivered.should_send_push_notification());
        }
        assert!(
            broker
                .pending_inbox(&bob.account_id, "bob-bot")
                .expect("delegate inbox")
                .messages
                .is_empty()
        );

        let history = broker
            .history(&alice.account_id, "alice-mac", 50, None)
            .expect("history");
        assert_eq!(history.messages.len(), 1);
        assert_eq!(
            history.messages[0].delegated_by.as_deref(),
            Some(bob.account_id.as_str())
        );
        let around = broker
            .history_around(&alice.account_id, "alice-phone", "delegated-1", 10)
            .expect("history around");
        assert_eq!(
            around.messages[0].delegated_by.as_deref(),
            Some(bob.account_id.as_str())
        );
        let admin = broker
            .admin_messages(None, Some(&alice.account_id), None, None, 10, None)
            .expect("admin messages");
        assert_eq!(
            admin.messages[0].envelope.delegated_by.as_deref(),
            Some(bob.account_id.as_str())
        );
        let serialized = serde_json::to_value(&history.messages[0]).expect("serialize");
        assert_eq!(
            serialized.get("delegated_by").and_then(|value| value.as_str()),
            Some(bob.account_id.as_str())
        );

        // The delegate's device id says nothing about the owner's devices, even when they match.
        broker
            .add_device(
                &bob.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "alice-mac".to_string(),
                    label: "alice-mac".to_string(),
                },
            )
            .expect("colliding delegate device");
        let colliding = delegated_envelope(&alice, &bob, "alice-mac", "delegated-2");
        let response =
            send_delegated(&broker, &bob, "alice-mac", colliding).expect("colliding send");
        assert_eq!(
            response.delivered_device_ids,
            vec!["alice-mac".to_string(), "alice-phone".to_string()]
        );
    }

    #[test]
    fn delegated_message_requires_a_grant_and_survives_only_exact_retry_after_revoke() {
        let (broker, alice, bob) = delegation_pair();

        let envelope = delegated_envelope(&alice, &bob, "bob-bot", "delegated-1");
        assert!(matches!(
            send_delegated(&broker, &bob, "bob-bot", envelope.clone()),
            Err(BrokerError::DelegationRequired)
        ));

        broker
            .grant_delegation(&alice.account_id, &bob.account_id, self_sync_grant())
            .expect("grant");
        let first =
            send_delegated(&broker, &bob, "bob-bot", envelope.clone()).expect("granted send");

        broker
            .revoke_delegation(&alice.account_id, &bob.account_id)
            .expect("revoke");
        let retried =
            send_delegated(&broker, &bob, "bob-bot", envelope.clone()).expect("exact retry");
        assert_eq!(retried.server_sequence, first.server_sequence);
        assert_eq!(retried.delivered_device_ids, first.delivered_device_ids);
        assert!(matches!(
            send_delegated(
                &broker,
                &bob,
                "bob-bot",
                delegated_envelope(&alice, &bob, "bob-bot", "delegated-2"),
            ),
            Err(BrokerError::DelegationRequired)
        ));

        let mut conflict = envelope;
        conflict.ciphertext = "different-ciphertext".to_string();
        conflict.envelope_signature = bob.sign(&canonical_message(&conflict));
        broker
            .grant_delegation(&alice.account_id, &bob.account_id, self_sync_grant())
            .expect("grant again");
        assert!(matches!(
            send_delegated(&broker, &bob, "bob-bot", conflict),
            Err(BrokerError::MessageConflict)
        ));

        // A grant counts only while the subscription that allowed it is still accepted.
        broker
            .revoke_subscription(
                &alice.account_id,
                SubscriptionRevoke {
                    other_account_id: bob.account_id.clone(),
                },
            )
            .expect("revoke subscription");
        assert!(matches!(
            send_delegated(
                &broker,
                &bob,
                "bob-bot",
                delegated_envelope(&alice, &bob, "bob-bot", "delegated-3"),
            ),
            Err(BrokerError::SubscriptionRequired)
        ));
    }

    #[test]
    fn delegated_message_must_be_the_owners_self_sync_signed_by_the_delegate() {
        let (broker, alice, bob) = delegation_pair();
        broker
            .grant_delegation(&alice.account_id, &bob.account_id, self_sync_grant())
            .expect("grant");

        let mut to_bob = delegated_envelope(&alice, &bob, "bob-bot", "not-self-sync");
        to_bob.recipient_account_id = bob.account_id.clone();
        to_bob.envelope_signature = bob.sign(&canonical_message(&to_bob));
        assert!(matches!(
            send_delegated(&broker, &bob, "bob-bot", to_bob),
            Err(BrokerError::InvalidInput(_))
        ));

        let own_self_sync = delegated_envelope(&bob, &bob, "bob-bot", "delegate-own");
        assert!(matches!(
            send_delegated(&broker, &bob, "bob-bot", own_self_sync),
            Err(BrokerError::InvalidInput(_))
        ));

        let wrong_device = delegated_envelope(&alice, &bob, "alice-mac", "wrong-device");
        assert!(matches!(
            send_delegated(&broker, &bob, "bob-bot", wrong_device),
            Err(BrokerError::InvalidInput(_))
        ));

        let foreign_device = delegated_envelope(&alice, &bob, "alice-mac", "foreign-device");
        assert!(matches!(
            send_delegated(&broker, &bob, "alice-mac", foreign_device),
            Err(BrokerError::DeviceNotFound)
        ));

        let owner_signed = delegated_envelope(&alice, &alice, "bob-bot", "owner-signed");
        assert!(matches!(
            send_delegated(&broker, &bob, "bob-bot", owner_signed),
            Err(BrokerError::Crypto(CryptoError::InvalidSignature))
        ));

        assert!(
            broker
                .history(&alice.account_id, "alice-mac", 50, None)
                .expect("history")
                .messages
                .is_empty()
        );
    }

    #[test]
    fn regular_sends_drop_sender_supplied_delegated_by() {
        let (broker, alice, bob) = delegation_pair();

        let mut self_sync = test_envelope(
            &alice,
            "alice-mac",
            &alice.account_id,
            "claimed-self-sync",
            1_000,
        );
        self_sync.delegated_by = Some(bob.account_id.clone());
        let signed = alice.signed_request(
            "alice-mac",
            "POST",
            "/v1/messages",
            b"{}",
            "claimed-self-sync",
        );
        let response = broker
            .send_message(&signed, self_sync.clone())
            .expect("self sync");
        assert_eq!(response.delivered_device_ids, vec!["alice-phone".to_string()]);
        let retried = broker
            .send_message(&signed, self_sync)
            .expect("retry with the same claim");
        assert_eq!(retried.server_sequence, response.server_sequence);

        let mut admin_post = test_envelope(&bob, "bob-bot", &alice.account_id, "claimed-admin", 1_001);
        admin_post.delegated_by = Some(bob.account_id.clone());
        broker
            .admin_send_message(admin_post)
            .expect("admin send");

        let inbox = broker
            .pending_inbox(&alice.account_id, "alice-phone")
            .expect("inbox");
        assert_eq!(inbox.messages.len(), 2);
        assert!(
            inbox
                .messages
                .iter()
                .all(|message| message.envelope.delegated_by.is_none())
        );
        let history = broker
            .history(&alice.account_id, "alice-mac", 50, None)
            .expect("history");
        assert!(
            history
                .messages
                .iter()
                .all(|envelope| envelope.delegated_by.is_none())
        );
        let serialized = serde_json::to_value(&history.messages[0]).expect("serialize");
        assert!(serialized.get("delegated_by").is_none());
    }

    #[test]
    fn delegated_by_migration_adds_the_column_and_survives_restart() {
        let path = std::env::temp_dir().join(format!(
            "tao-silence-delegation-test-{}.sqlite3",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .expect("clock")
                .as_nanos()
        ));
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        {
            let broker = Broker::new_persistent(&path).expect("persistent broker");
            for (identity, name, device_id) in [
                (&alice, "Alice", "alice-mac"),
                (&bob, "Bob", "bob-bot"),
            ] {
                broker
                    .register_account(identity.registration(name))
                    .expect("account");
                broker
                    .add_device(
                        &identity.account_id,
                        DeviceRegistration { device_key: None,
                            device_id: device_id.to_string(),
                            label: device_id.to_string(),
                        },
                    )
                    .expect("device");
            }
        }
        {
            // A database from before Delegated Self-Sync has no `delegated_by` column.
            let connection = Connection::open(&path).expect("raw sqlite");
            connection
                .execute_batch("ALTER TABLE encrypted_messages DROP COLUMN delegated_by;")
                .expect("drop column");
        }
        {
            let broker = Broker::new_persistent(&path).expect("migrated broker");
            broker
                .request_subscription(
                    &bob.account_id,
                    SubscriptionRequest {
                        target_account_id: alice.account_id.clone(),
                        bundle_code: None,
                    },
                )
                .expect("request");
            broker
                .accept_subscription(
                    &alice.account_id,
                    SubscriptionAccept {
                        requester_account_id: bob.account_id.clone(),
                    },
                )
                .expect("accept");
            broker
                .grant_delegation(&alice.account_id, &bob.account_id, self_sync_grant())
                .expect("grant");
            send_delegated(
                &broker,
                &bob,
                "bob-bot",
                delegated_envelope(&alice, &bob, "bob-bot", "persisted-delegated"),
            )
            .expect("delegated send");
        }

        let reopened = Broker::new_persistent(&path).expect("reopened broker");
        assert_eq!(
            reopened
                .delegations(&alice.account_id)
                .expect("delegations")
                .delegations
                .len(),
            1
        );
        let envelope = reopened
            .history(&alice.account_id, "alice-mac", 10, None)
            .expect("history")
            .messages
            .into_iter()
            .next()
            .expect("message");
        assert_eq!(envelope.delegated_by.as_deref(), Some(bob.account_id.as_str()));
        drop(reopened);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn mini_app_launchpad_migration_persistence_order_and_cleanup() {
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let path = std::env::temp_dir().join(format!("tao-launchpad-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        let alice = TestIdentity::new();
        let (bot, first, second) = {
            let broker = Broker::new_persistent(&path).unwrap();
            broker.register_account(alice.registration("Alice")).unwrap();
            let bot = broker.create_bot(Some("Pi".into())).unwrap();
            broker.request_subscription(&alice.account_id, SubscriptionRequest { target_account_id: bot.account_id.clone(), bundle_code: None }).unwrap();
            let publish = || broker.bot_publish_mini_app(&bot.account_id, MiniAppPublishRequest {
                recipient_account_id: alice.account_id.clone(), title: "Board".into(), html: "<html>Board</html>".into(), pinned: false, icon: None,
            }).unwrap();
            let first = publish();
            let second = publish();
            assert_eq!(broker.list_mini_apps(&alice.account_id).unwrap().instances.iter().map(|a| a.instance_id.as_str()).collect::<Vec<_>>(), vec![first.instance_id.as_str(), second.instance_id.as_str()]);
            (bot, first, second)
        };
        {
            let db = Connection::open(&path).unwrap();
            db.execute_batch("ALTER TABLE mini_app_instances DROP COLUMN pinned_at; ALTER TABLE mini_app_instances DROP COLUMN position; PRAGMA user_version = 11;").unwrap();
        }
        {
            let broker = Broker::new_persistent(&path).unwrap();
            let migrated = broker.list_mini_apps(&alice.account_id).unwrap().instances;
            assert!(migrated.iter().all(|app| app.pinned_at.is_none()));
            assert_eq!(migrated.iter().map(|app| app.instance_id.as_str()).collect::<Vec<_>>(), vec![second.instance_id.as_str(), first.instance_id.as_str()]);
            assert_eq!(migrated.iter().map(|app| app.position).collect::<Vec<_>>(), vec![0, 1]);
            broker.pin_mini_app(&alice.account_id, &first.instance_id, true).unwrap();
            broker.send_mini_app_event(&alice.account_id, &first.instance_id, MiniAppEventSendRequest { event_id: "pending".into(), event: serde_json::json!({}) }).unwrap();
        }
        {
            let broker = Broker::new_persistent(&path).unwrap();
            assert!(broker.list_mini_apps(&alice.account_id).unwrap().instances[0].pinned_at.is_some());
            let db = Connection::open(&path).unwrap();
            assert_eq!(db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 49);
            // A future multi-instance bundle must retain HTML until its last instance is removed.
            db.execute("INSERT INTO mini_app_instances(instance_id, app_id, recipient_account_id, created_at) VALUES ('sibling', ?1, ?2, 1)", rusqlite::params![first.app_id, alice.account_id]).unwrap();
            broker.bot_delete_mini_app(&bot.account_id, &first.instance_id).unwrap();
            assert_eq!(db.query_row("SELECT count(*) FROM mini_app_events WHERE instance_id = ?1", [&first.instance_id], |r| r.get::<_, i64>(0)).unwrap(), 0);
            assert!(broker.mini_app_document("sibling").is_ok());
            broker.bot_delete_mini_app(&bot.account_id, "sibling").unwrap();
            assert_eq!(db.query_row("SELECT count(*) FROM mini_apps WHERE app_id = ?1", [&first.app_id], |r| r.get::<_, i64>(0)).unwrap(), 0);
            assert!(broker.mini_app_document(&second.instance_id).is_ok());
        }
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn mini_app_order_and_recipient_delete_are_atomic_and_scoped() {
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let path = std::env::temp_dir().join(format!("tao-order-{}.sqlite3", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        let broker = Broker::new_persistent(&path).unwrap();
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        let bot = broker.create_bot(Some("Apps".into())).unwrap();
        for person in [&alice, &bob] {
            broker.register_account(person.registration("Person")).unwrap();
            broker.request_subscription(&person.account_id, SubscriptionRequest { target_account_id: bot.account_id.clone(), bundle_code: None }).unwrap();
        }
        let publish = |person: &str, pinned| broker.bot_publish_mini_app(&bot.account_id, MiniAppPublishRequest {
            recipient_account_id: person.into(), title: "App".into(), html: "<html>App</html>".into(), pinned, icon: None,
        }).unwrap();
        let a = publish(&alice.account_id, true);
        let b = publish(&alice.account_id, true);
        let c = publish(&alice.account_id, false);
        let d = publish(&alice.account_id, false);
        let foreign = publish(&bob.account_id, true);
        let ids = || broker.list_mini_apps(&alice.account_id).unwrap().instances.into_iter().map(|a| a.instance_id).collect::<Vec<_>>();
        assert_eq!(ids(), vec![a.instance_id.clone(), b.instance_id.clone(), c.instance_id.clone(), d.instance_id.clone()]);
        broker.order_mini_apps(&alice.account_id, vec![b.instance_id.clone(), a.instance_id.clone(), d.instance_id.clone()]).unwrap();
        assert_eq!(ids(), vec![b.instance_id.clone(), a.instance_id.clone(), d.instance_id.clone(), c.instance_id.clone()]);
        broker.order_mini_apps(&alice.account_id, vec![a.instance_id.clone()]).unwrap();
        let before = ids();
        for invalid in [vec![b.instance_id.clone(), foreign.instance_id.clone()], vec![b.instance_id.clone(), "missing".into()]] {
            assert!(matches!(broker.order_mini_apps(&alice.account_id, invalid), Err(BrokerError::MiniAppNotFound)));
            assert_eq!(ids(), before);
        }
        for invalid in [vec![a.instance_id.clone(), a.instance_id.clone()], (0..1001).map(|n| n.to_string()).collect()] {
            assert!(matches!(broker.order_mini_apps(&alice.account_id, invalid), Err(BrokerError::InvalidInput(_))));
            assert_eq!(ids(), before);
        }
        broker.order_mini_apps(&alice.account_id, vec![]).unwrap();
        assert_eq!(ids(), before);
        let pinned = broker.pin_mini_app(&alice.account_id, &d.instance_id, true).unwrap();
        assert_eq!(broker.pin_mini_app(&alice.account_id, &d.instance_id, true).unwrap().position, pinned.position);
        broker.pin_mini_app(&alice.account_id, &a.instance_id, false).unwrap();
        broker.pin_mini_app(&alice.account_id, &a.instance_id, true).unwrap();
        let newest = publish(&alice.account_id, true);
        let expected = vec![b.instance_id.clone(), d.instance_id.clone(), a.instance_id.clone(), newest.instance_id.clone(), c.instance_id.clone()];
        assert_eq!(ids(), expected);
        assert_eq!(broker.list_mini_apps(&bob.account_id).unwrap().instances[0].position, 0);
        broker.bot_set_mini_app_state(&bot.account_id, &a.instance_id, MiniAppStateUpdateRequest { expected_version: 0, state: serde_json::json!({"secret":true}) }).unwrap();
        broker.send_mini_app_event(&alice.account_id, &a.instance_id, MiniAppEventSendRequest { event_id: "pending".into(), event: serde_json::json!({}) }).unwrap();
        assert!(matches!(broker.delete_mini_app_for_account(&bob.account_id, &a.instance_id), Err(BrokerError::MiniAppNotFound)));
        drop(broker);
        let broker = Broker::new_persistent(&path).unwrap();
        assert_eq!(broker.list_mini_apps(&alice.account_id).unwrap().instances.into_iter().map(|a| a.instance_id).collect::<Vec<_>>(), expected);
        let db = Connection::open(&path).unwrap();
        db.execute("INSERT INTO mini_app_instances(instance_id, app_id, recipient_account_id, created_at) VALUES ('sibling', ?1, ?2, 1)", rusqlite::params![a.app_id, bob.account_id]).unwrap();
        broker.revoke_subscription(&alice.account_id, SubscriptionRevoke { other_account_id: bot.account_id.clone() }).unwrap();
        assert!(broker.list_mini_apps(&alice.account_id).unwrap().instances.is_empty());
        assert_eq!(broker.delete_mini_app_for_account(&alice.account_id, &a.instance_id).unwrap().deleted_instance_id, a.instance_id);
        assert!(matches!(broker.delete_mini_app_for_account(&alice.account_id, &a.instance_id), Err(BrokerError::MiniAppNotFound)));
        assert_eq!(db.query_row("SELECT count(*) FROM mini_app_events WHERE instance_id = ?1", [&a.instance_id], |r| r.get::<_, i64>(0)).unwrap(), 0);
        assert_eq!(db.query_row("SELECT count(*) FROM mini_app_instances WHERE instance_id = ?1", [&a.instance_id], |r| r.get::<_, i64>(0)).unwrap(), 0);
        assert!(broker.mini_app_document("sibling").is_ok());
        assert!(matches!(broker.bot_mini_app_state(&bot.account_id, &a.instance_id), Err(BrokerError::MiniAppNotFound)));
        assert!(matches!(broker.bot_set_mini_app_state(&bot.account_id, &a.instance_id, MiniAppStateUpdateRequest { expected_version: 1, state: serde_json::json!({}) }), Err(BrokerError::MiniAppNotFound)));
        assert!(matches!(broker.bot_mini_app_events(&bot.account_id, &a.instance_id), Err(BrokerError::MiniAppNotFound)));
        assert!(matches!(broker.bot_ack_mini_app_events(&bot.account_id, &a.instance_id, MiniAppEventAckRequest { event_ids: vec!["pending".into()] }), Err(BrokerError::MiniAppNotFound)));
        assert!(matches!(broker.bot_update_mini_app(&bot.account_id, &a.instance_id, serde_json::from_value(serde_json::json!({"title":"Gone"})).unwrap()), Err(BrokerError::MiniAppNotFound)));
        assert!(matches!(broker.bot_delete_mini_app(&bot.account_id, &a.instance_id), Err(BrokerError::MiniAppNotFound)));
        broker.delete_mini_app_for_account(&bob.account_id, "sibling").unwrap();
        assert_eq!(db.query_row("SELECT count(*) FROM mini_apps WHERE app_id = ?1", [&a.app_id], |r| r.get::<_, i64>(0)).unwrap(), 0);
        drop(db);
        drop(broker);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn mini_app_icons_validate_update_authorize_and_migrate() {
        use crate::protocol::{MiniAppIcon, MiniAppUpdateRequest};
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let fixtures: serde_json::Value = serde_json::from_str(include_str!("../tests/fixtures/mini_app_icons.json")).unwrap();
        let path = std::env::temp_dir().join(format!("tao-icons-{}.sqlite3", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
        let broker = Broker::new_persistent(&path).unwrap();
        let alice = TestIdentity::new();
        broker.register_account(alice.registration("Alice")).unwrap();
        let bot = broker.create_bot(Some("Icons".into())).unwrap();
        let other = broker.create_bot(Some("Other".into())).unwrap();
        broker.request_subscription(&alice.account_id, SubscriptionRequest { target_account_id: bot.account_id.clone(), bundle_code: None }).unwrap();
        let png: MiniAppIcon = serde_json::from_value(fixtures["PNG"].clone()).unwrap();
        let app = broker.bot_publish_mini_app(&bot.account_id, MiniAppPublishRequest {
            recipient_account_id: alice.account_id.clone(), title: "Old".into(), html: "<html></html>".into(), pinned: true, icon: Some(png),
        }).unwrap();
        let id = &app.instance_id;
        let patch = |value| broker.bot_update_mini_app(&bot.account_id, id, serde_json::from_value(value).unwrap());
        let hash = broker.list_mini_apps(&alice.account_id).unwrap().instances[0].icon_sha256.clone();
        assert!(hash.is_some());
        assert_eq!(patch(serde_json::json!({"title":"New"})).unwrap().icon_sha256, hash);
        for format in ["PNG", "JPEG", "WEBP"] {
            let result = patch(serde_json::json!({"icon":fixtures[format]})).unwrap();
            let (mime, bytes) = broker.mini_app_icon(&alice.account_id, id).unwrap();
            assert_eq!(mime, fixtures[format]["mime_type"]);
            assert_eq!(Some(crate::crypto::sha256_hex(&bytes)), result.icon_sha256);
            assert_eq!(result.title, "New");
        }
        assert!(broker.mini_app_icon("someone-else", id).is_err());
        assert!(broker.bot_update_mini_app(&other.account_id, id, MiniAppUpdateRequest { title: None, icon: Some(None), html: None }).is_err());
        for bad in [
            serde_json::json!({"mime_type":"image/svg+xml","data_b64":encode_b64(b"<svg/>")}),
            serde_json::json!({"mime_type":"image/jpeg","data_b64":fixtures["PNG"]["data_b64"]}),
            serde_json::json!({"mime_type":"image/png","data_b64":"!bad"}),
            serde_json::json!({"mime_type":"image/png","data_b64":encode_b64(b"\x89PNG\r\n\x1a\n")}),
            serde_json::json!({"mime_type":"image/png","data_b64":encode_b64(&vec![0; 65537])}),
        ] { assert!(patch(serde_json::json!({"icon":bad})).is_err()); }
        for (width, height) in [(10, 11), (1025, 1025)] {
            let mut bytes = std::io::Cursor::new(Vec::new());
            image::DynamicImage::new_rgb8(width, height).write_to(&mut bytes, image::ImageFormat::Png).unwrap();
            assert!(patch(serde_json::json!({"icon":{"mime_type":"image/png","data_b64":encode_b64(bytes.get_ref())}})).is_err());
        }
        assert!(patch(serde_json::json!({"title":"Rollback", "icon":{"mime_type":"bad", "data_b64":""}})).is_err());
        assert_eq!(patch(serde_json::json!({})).unwrap().title, "New");
        assert!(patch(serde_json::json!({"title":null})).is_err());
        assert!(patch(serde_json::json!({"title":" "})).is_err());
        assert!(patch(serde_json::json!({"icon":null})).unwrap().icon_sha256.is_none());
        assert!(broker.mini_app_icon(&alice.account_id, id).is_err());
        patch(serde_json::json!({"icon":fixtures["PNG"]})).unwrap();
        drop(broker);
        let broker = Broker::new_persistent(&path).unwrap();
        assert!(broker.mini_app_icon(&alice.account_id, id).is_ok());
        let db = Connection::open(&path).unwrap();
        db.execute("UPDATE subscriptions SET state = 'revoked'", []).unwrap();
        assert!(broker.mini_app_icon(&alice.account_id, id).is_err());
        drop(broker);
        db.execute_batch("ALTER TABLE mini_apps DROP COLUMN icon_mime_type; ALTER TABLE mini_apps DROP COLUMN icon_data; ALTER TABLE mini_apps DROP COLUMN icon_sha256; PRAGMA user_version = 12;").unwrap();
        for _ in 0..2 {
            let broker = Broker::new_persistent(&path).unwrap();
            assert!(broker.bot_update_mini_app(&bot.account_id, id, serde_json::from_value(serde_json::json!({})).unwrap()).unwrap().icon_sha256.is_none());
            assert_eq!(db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 49);
        }
        drop(db);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn mini_app_is_recipient_scoped_and_state_is_versioned() {
        // SAFETY: single-threaded test setup; the value is fixed across bot tests.
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let broker = Broker::new();
        let bot = broker.create_bot(Some("Todo".to_string())).expect("create bot");
        let alice = TestIdentity::new();
        let bob = TestIdentity::new();
        for person in [&alice, &bob] {
            broker
                .register_account(person.registration("Person"))
                .expect("register person");
        }
        broker
            .request_subscription(
                &alice.account_id,
                SubscriptionRequest {
                    target_account_id: bot.account_id.clone(),
                    bundle_code: None,
                },
            )
            .expect("accept bot subscription");
        let app = broker
            .bot_publish_mini_app(
                &bot.account_id,
                MiniAppPublishRequest {
                    recipient_account_id: alice.account_id.clone(),
                    title: "Tasks".to_string(),
                    html: "<!doctype html><html><body>Tasks</body></html>".to_string(),
                    pinned: true,
                    icon: None,
                },
            )
            .expect("publish mini app");
        let listed = broker.list_mini_apps(&alice.account_id).unwrap().instances;
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].instance_id, app.instance_id);
        assert!(listed[0].pinned_at.is_some());
        assert!(broker.list_mini_apps(&bob.account_id).unwrap().instances.is_empty());
        assert!(broker.pin_mini_app(&alice.account_id, &app.instance_id, false).unwrap().pinned_at.is_none());
        let pinned = broker.pin_mini_app(&alice.account_id, &app.instance_id, true).unwrap();
        assert_eq!(broker.pin_mini_app(&alice.account_id, &app.instance_id, true).unwrap().pinned_at, pinned.pinned_at);
        assert!(matches!(broker.pin_mini_app(&bob.account_id, &app.instance_id, true), Err(BrokerError::MiniAppNotFound)));
        assert!(broker.mini_app_document(&app.instance_id).unwrap().contains("Tasks"));
        assert!(broker
            .authorize_mini_app_launch(&alice.account_id, &app.instance_id)
            .unwrap());
        assert!(!broker
            .authorize_mini_app_launch(&bob.account_id, &app.instance_id)
            .unwrap());
        assert_eq!(
            broker.bot_mini_app_state(&bot.account_id, &app.instance_id).unwrap().version,
            0
        );
        let updated = broker
            .bot_set_mini_app_state(
                &bot.account_id,
                &app.instance_id,
                MiniAppStateUpdateRequest {
                    expected_version: 0,
                    state: serde_json::json!({"tasks": [{"title": "Milk", "done": false}]}),
                },
            )
            .expect("update state");
        assert_eq!(updated.version, 1);
        let user_state = broker
            .mini_app_state_for_account(&alice.account_id, &app.instance_id)
            .expect("recipient reads mini-app state");
        assert_eq!(user_state.version, 1);
        let user_update = broker
            .set_mini_app_state_for_account(
                &alice.account_id,
                &app.instance_id,
                MiniAppStateUpdateRequest {
                    expected_version: 1,
                    state: serde_json::json!({"tasks": [{"title": "Milk", "done": true}]}),
                },
            )
            .expect("recipient updates mini-app state");
        assert_eq!(user_update.version, 2);
        let (event, event_bot) = broker
            .send_mini_app_event(
                &alice.account_id,
                &app.instance_id,
                MiniAppEventSendRequest {
                    event_id: "event-1".to_string(),
                    event: serde_json::json!({"kind": "toggle", "task": "milk"}),
                },
            )
            .expect("app sends event to bot");
        assert_eq!(event.event["kind"], "toggle");
        assert_eq!(event_bot, bot.account_id);
        assert_eq!(
            broker
                .bot_mini_app_events(&bot.account_id, &app.instance_id)
                .unwrap()
                .events
                .len(),
            1
        );
        assert_eq!(
            broker
                .bot_ack_mini_app_events(
                    &bot.account_id,
                    &app.instance_id,
                    MiniAppEventAckRequest {
                        event_ids: vec!["event-1".to_string()],
                    },
                )
                .unwrap()
                .acked_event_ids,
            vec!["event-1"]
        );
        assert!(matches!(
            broker.set_mini_app_state_for_account(
                &bob.account_id,
                &app.instance_id,
                MiniAppStateUpdateRequest {
                    expected_version: 2,
                    state: serde_json::json!({}),
                },
            ),
            Err(BrokerError::InvalidInput(_))
        ));
        assert!(matches!(
            broker.bot_set_mini_app_state(
                &bot.account_id,
                &app.instance_id,
                MiniAppStateUpdateRequest {
                    expected_version: 0,
                    state: serde_json::json!({}),
                },
            ),
            Err(BrokerError::MiniAppStateConflict)
        ));
        assert!(matches!(
            broker.bot_mini_app_state("another-bot", &app.instance_id),
            Err(BrokerError::MiniAppNotFound)
        ));
        assert!(matches!(broker.bot_delete_mini_app("another-bot", &app.instance_id), Err(BrokerError::MiniAppNotFound)));
        broker.revoke_subscription(&alice.account_id, SubscriptionRevoke { other_account_id: bot.account_id.clone() }).unwrap();
        assert!(broker.list_mini_apps(&alice.account_id).unwrap().instances.is_empty());
        assert!(matches!(broker.pin_mini_app(&alice.account_id, &app.instance_id, true), Err(BrokerError::MiniAppNotFound)));
        broker.bot_delete_mini_app(&bot.account_id, &app.instance_id).unwrap();
        assert!(broker.mini_app_document(&app.instance_id).is_err());
        assert!(matches!(broker.bot_mini_app_events(&bot.account_id, &app.instance_id), Err(BrokerError::MiniAppNotFound)));
        assert!(matches!(broker.bot_delete_mini_app(&bot.account_id, &app.instance_id), Err(BrokerError::MiniAppNotFound)));
    }

    #[test]
    fn fcm_push_tokens_register_without_environment_or_bundle() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .unwrap();
        broker
            .add_device(
                &alice.account_id,
                DeviceRegistration { device_key: None,
                    device_id: "phone".into(),
                    label: "Phone".into(),
                },
            )
            .unwrap();
        let registration =
            |platform: &str, token: &str, environment: Option<&str>, bundle_id: Option<&str>| {
                PushTokenRegistration {
                    push_tag: None,
                    accepts: Vec::new(),
                    platform: platform.to_string(),
                    token: token.to_string(),
                    environment: environment.map(str::to_string),
                    bundle_id: bundle_id.map(str::to_string),
                }
            };

        let response = broker
            .register_push_token(
                &alice.account_id,
                "phone",
                registration("fcm", "fcm-token-1", None, None),
            )
            .unwrap();
        assert_eq!(
            (response.platform.as_str(), response.environment.as_str()),
            ("fcm", "production")
        );
        // A sandbox environment means nothing to FCM; the application id is kept for the admin.
        let response = broker
            .register_push_token(
                &alice.account_id,
                "phone",
                registration(
                    "fcm",
                    "fcm-token-2",
                    Some("development"),
                    Some("org.example.TaoS"),
                ),
            )
            .unwrap();
        assert_eq!(response.environment, "production");
        let stored = broker
            .push_token_for_device(&alice.account_id, "phone")
            .unwrap();
        assert_eq!(
            (
                stored.platform.as_str(),
                stored.environment.as_str(),
                stored.token.as_str(),
                stored.bundle_id.as_str()
            ),
            ("fcm", "production", "fcm-token-2", "org.example.TaoS")
        );
        for rejected in [
            registration("gcm", "t", None, None),
            registration("fcm", "  ", None, None),
            registration("apns", "t", None, Some("org.example.TaoS")),
            registration("apns", "t", Some("production"), None),
        ] {
            assert!(matches!(
                broker.register_push_token(&alice.account_id, "phone", rejected),
                Err(BrokerError::InvalidInput(_))
            ));
        }

        // A dead token is dropped, but never the replacement registered meanwhile.
        assert!(
            !broker
                .delete_push_token(&alice.account_id, "phone", "fcm-token-1")
                .unwrap()
        );
        assert!(
            broker
                .push_token_for_device(&alice.account_id, "phone")
                .is_some()
        );
        assert!(
            broker
                .delete_push_token(&alice.account_id, "phone", "fcm-token-2")
                .unwrap()
        );
        assert!(
            broker
                .push_token_for_device(&alice.account_id, "phone")
                .is_none()
        );
    }

    #[test]
    fn migration17_lets_schema_16_push_tokens_accept_fcm() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration17-{}.sqlite3",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let alice = TestIdentity::new();
        {
            let broker = Broker::new_persistent(&path).unwrap();
            broker
                .register_account(alice.registration("Alice"))
                .unwrap();
            for device_id in ["mac", "phone"] {
                broker
                    .add_device(
                        &alice.account_id,
                        DeviceRegistration { device_key: None,
                            device_id: device_id.into(),
                            label: device_id.into(),
                        },
                    )
                    .unwrap();
            }
        }
        {
            // Put the push-token table back the way schema 16 had it, with one APNs token in it.
            let db = Connection::open(&path).unwrap();
            db.execute_batch(&format!(
                "DROP TABLE device_push_tokens;
                 CREATE TABLE device_push_tokens (
                     account_id TEXT NOT NULL,
                     device_id TEXT NOT NULL,
                     platform TEXT NOT NULL CHECK (platform IN ('apns')),
                     environment TEXT NOT NULL CHECK (environment IN ('development', 'production')),
                     token TEXT NOT NULL,
                     bundle_id TEXT NOT NULL,
                     updated_at INTEGER NOT NULL,
                     PRIMARY KEY (account_id, device_id),
                     FOREIGN KEY (account_id, device_id) REFERENCES devices(account_id, device_id)
                         ON DELETE CASCADE
                 );
                 INSERT INTO device_push_tokens VALUES ('{}', 'mac', 'apns', 'development',
                     'apns-token', 'org.example.TaoS', 5);
                 PRAGMA user_version = 16;",
                alice.account_id
            ))
            .unwrap();
            assert!(
                db.execute(
                    "INSERT INTO device_push_tokens VALUES
                     (?1, 'phone', 'fcm', 'production', 'fcm-token', '', 6)",
                    [&alice.account_id],
                )
                .is_err()
            );
        }
        for round in 0..2 {
            let broker = Broker::new_persistent(&path).unwrap();
            let apns = broker
                .push_token_for_device(&alice.account_id, "mac")
                .unwrap();
            assert_eq!(
                (
                    apns.platform.as_str(),
                    apns.environment.as_str(),
                    apns.token.as_str(),
                    apns.bundle_id.as_str(),
                    apns.updated_at
                ),
                (
                    "apns",
                    "development",
                    "apns-token",
                    "org.example.TaoS",
                    5
                )
            );
            broker
                .register_push_token(
                    &alice.account_id,
                    "phone",
                    PushTokenRegistration {
                        push_tag: None,
                        accepts: Vec::new(),
                        platform: "fcm".to_string(),
                        token: format!("fcm-token-{round}"),
                        environment: None,
                        bundle_id: None,
                    },
                )
                .unwrap();
            let db = Connection::open(&path).unwrap();
            assert_eq!(
                db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                49
            );
        }
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn schema_18_adds_the_we_member_list() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration18-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        drop(Broker::new_persistent(&path).unwrap());
        Connection::open(&path)
            .unwrap()
            .execute_batch("DROP TABLE we_members; PRAGMA user_version = 17;")
            .unwrap();
        for _ in 0..2 {
            drop(Broker::new_persistent(&path).unwrap());
            let db = Connection::open(&path).unwrap();
            assert_eq!(
                db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                49
            );
            let columns = db
                .prepare("SELECT name FROM pragma_table_info('we_members') ORDER BY cid")
                .unwrap()
                .query_map([], |row| row.get::<_, String>(0))
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap();
            assert_eq!(columns, ["account_id", "added_at"]);
        }
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn a_database_without_the_bot_event_index_gets_it_on_start() {
        let path = std::env::temp_dir().join(format!(
            "tao-event-index-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        drop(Broker::new_persistent(&path).unwrap());
        Connection::open(&path)
            .unwrap()
            .execute_batch("DROP INDEX idx_mini_app_events_bot_pending;")
            .unwrap();
        drop(Broker::new_persistent(&path).unwrap());
        let db = Connection::open(&path).unwrap();
        let plan: String = db
            .query_row(
                &format!("EXPLAIN QUERY PLAN {}", include_str!("../sql/queries/bots/pending_mini_app_events.sql")),
                rusqlite::params!["bot", 100],
                |row| row.get(3),
            )
            .unwrap();
        assert!(plan.contains("idx_mini_app_events_bot_pending"), "{plan}");
        assert_eq!(db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 49);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn schema_20_remembers_deleted_accounts() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration20-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        drop(Broker::new_persistent(&path).unwrap());
        Connection::open(&path)
            .unwrap()
            .execute_batch("DROP TABLE deleted_accounts; PRAGMA user_version = 19;")
            .unwrap();
        for _ in 0..2 {
            drop(Broker::new_persistent(&path).unwrap());
            let db = Connection::open(&path).unwrap();
            assert_eq!(
                db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                49
            );
            let columns = db
                .prepare("SELECT name FROM pragma_table_info('deleted_accounts') ORDER BY cid")
                .unwrap()
                .query_map([], |row| row.get::<_, String>(0))
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap();
            assert_eq!(columns, ["account_id", "deleted_at", "statement", "deleted_by", "display_name"]);
        }
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn schema_21_marks_the_chat_of_each_copy() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration21-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        // A schema 20 database: encrypted_messages and encrypted_files as they were, without the
        // chat columns.
        Connection::open(&path)
            .unwrap()
            .execute_batch(&format!(
                "{}{}PRAGMA user_version = 20;",
                table_up_to(
                    "encrypted_messages",
                    "    is_saved INTEGER NOT NULL DEFAULT 0"
                ),
                table_up_to("encrypted_files", "    created_at INTEGER NOT NULL"),
            ))
            .unwrap();
        for _ in 0..2 {
            drop(Broker::new_persistent(&path).unwrap());
            let db = Connection::open(&path).unwrap();
            assert_eq!(
                db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                49
            );
            let columns = db
                .prepare("SELECT name FROM pragma_table_info('encrypted_messages')")
                .unwrap()
                .query_map([], |row| row.get::<_, String>(0))
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap();
            assert!(columns.contains(&"chat_id".to_string()), "{columns:?}");
        }
        let _ = std::fs::remove_file(path);
    }

    /// A table of schema.sql as it was before the columns that follow `last_column`.
    fn table_up_to(table: &str, last_column: &str) -> String {
        let start = queries::SCHEMA
            .find(&format!("CREATE TABLE IF NOT EXISTS {table} ("))
            .unwrap();
        let (before, _) = queries::SCHEMA[start..].split_once(last_column).unwrap();
        format!("{before}{last_column}\n);\n")
    }

    fn deletion_key_indexes(db: &Connection) -> Vec<String> {
        db.prepare(
            "SELECT name FROM sqlite_master
             WHERE type = 'index' AND name LIKE 'encrypted_messages_%'
             ORDER BY name",
        )
        .unwrap()
        .query_map([], |row| row.get::<_, String>(0))
        .unwrap()
        .collect::<Result<Vec<_>, _>>()
        .unwrap()
    }

    #[test]
    fn schema_22_adds_the_deletion_keys_and_we_files() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration22-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        let indexes = [
            "encrypted_messages_client_message_id",
            "encrypted_messages_target_client_message_id",
            "encrypted_messages_thread_root_id",
        ];
        // A schema 21 database: no deletion keys, and files only for one recipient.
        Connection::open(&path)
            .unwrap()
            .execute_batch(&format!(
                "{}{}PRAGMA user_version = 21;",
                table_up_to("encrypted_messages", "    chat_id TEXT"),
                table_up_to("encrypted_files", "    created_at INTEGER NOT NULL"),
            ))
            .unwrap();
        // One that has the first two keys already, from before the thread key.
        let early = path.with_extension("early.sqlite3");
        Connection::open(&early)
            .unwrap()
            .execute_batch(&format!(
                "{}{}PRAGMA user_version = 22;",
                table_up_to("encrypted_messages", "    target_client_message_id TEXT"),
                table_up_to("encrypted_files", "    chat_id TEXT"),
            ))
            .unwrap();
        for database in [&path, &path, &early, &early] {
            drop(Broker::new_persistent(database).unwrap());
            let db = Connection::open(database).unwrap();
            assert_eq!(
                db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                49
            );
            let columns = |table: &str| {
                db.prepare(&format!("SELECT name FROM pragma_table_info('{table}')"))
                    .unwrap()
                    .query_map([], |row| row.get::<_, String>(0))
                    .unwrap()
                    .collect::<Result<Vec<_>, _>>()
                    .unwrap()
            };
            let message_columns = columns("encrypted_messages");
            for column in [
                "chat_id",
                "client_message_id",
                "target_client_message_id",
                "thread_root_id",
            ] {
                assert!(
                    message_columns.contains(&column.to_string()),
                    "{message_columns:?}"
                );
            }
            assert!(columns("encrypted_files").contains(&"chat_id".to_string()));
            assert_eq!(deletion_key_indexes(&db), indexes);
        }
        // A database made from schema.sql has the columns already and gets the indexes too.
        let fresh = path.with_extension("fresh.sqlite3");
        drop(Broker::new_persistent(&fresh).unwrap());
        assert_eq!(
            deletion_key_indexes(&Connection::open(&fresh).unwrap()),
            indexes
        );
        for database in [path, early, fresh] {
            let _ = std::fs::remove_file(database);
        }
    }

    #[test]
    fn schema_19_adds_the_avatar_video_table() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration19-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        drop(Broker::new_persistent(&path).unwrap());
        Connection::open(&path)
            .unwrap()
            .execute_batch("DROP TABLE account_avatar_videos; PRAGMA user_version = 18;")
            .unwrap();
        for _ in 0..2 {
            drop(Broker::new_persistent(&path).unwrap());
            let db = Connection::open(&path).unwrap();
            assert_eq!(
                db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                49
            );
            let columns = db
                .prepare("SELECT name FROM pragma_table_info('account_avatar_videos') ORDER BY cid")
                .unwrap()
                .query_map([], |row| row.get::<_, String>(0))
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap();
            assert_eq!(
                columns,
                [
                    "account_id",
                    "mime_type",
                    "data",
                    "sha256",
                    "size_bytes",
                    "updated_at"
                ]
            );
        }
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn schema_23_adds_the_voip_token_table() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration23-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        drop(Broker::new_persistent(&path).unwrap());
        Connection::open(&path)
            .unwrap()
            .execute_batch("DROP TABLE device_voip_tokens; PRAGMA user_version = 22;")
            .unwrap();
        for _ in 0..2 {
            drop(Broker::new_persistent(&path).unwrap());
            let db = Connection::open(&path).unwrap();
            assert_eq!(
                db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                49
            );
            let columns = db
                .prepare("SELECT name FROM pragma_table_info('device_voip_tokens') ORDER BY cid")
                .unwrap()
                .query_map([], |row| row.get::<_, String>(0))
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap();
            assert_eq!(
                columns,
                [
                    "account_id",
                    "device_id",
                    "environment",
                    "token",
                    "bundle_id",
                    "updated_at", "push_tag"
                ]
            );
        }
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn the_key_bundle_migration_leaves_the_older_version_gates_to_run() {
        // 0026 writes user_version itself. Run before the broker read the version, it made every
        // `version < N` step of an older database look done already. A clock in seconds is what
        // shows it: 0015 rewrites the row, and schema.sql cannot do that for it.
        let path = std::env::temp_dir().join(format!(
            "tao-migration26-gates-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        let seconds = 1_782_730_113_i64;
        drop(Broker::new_persistent(&path).unwrap());
        let db = Connection::open(&path).unwrap();
        db.execute(
            "INSERT INTO accounts (account_id, signing_public_key, encryption_public_key, created_at)
             VALUES ('old-account', 'sign', 'encrypt', ?1)",
            [seconds],
        )
        .unwrap();
        db.execute_batch(
            "ALTER TABLE accounts DROP COLUMN key_bundle_version;
             ALTER TABLE accounts DROP COLUMN key_bundle_issued_at;
             ALTER TABLE accounts DROP COLUMN key_bundle_signature;
             PRAGMA user_version = 14;",
        )
        .unwrap();
        drop(db);
        drop(Broker::new_persistent(&path).unwrap());
        let db = Connection::open(&path).unwrap();
        assert_eq!(
            db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            49
        );
        assert_eq!(
            db.query_row(
                "SELECT created_at FROM accounts WHERE account_id = 'old-account'",
                [],
                |r| r.get::<_, i64>(0),
            )
            .unwrap(),
            seconds * 1000,
            "the step for schema 15 was skipped"
        );
        let columns = db
            .prepare("SELECT name FROM pragma_table_info('accounts') WHERE name LIKE 'key_bundle_%' ORDER BY cid")
            .unwrap()
            .query_map([], |row| row.get::<_, String>(0))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        assert_eq!(
            columns,
            ["key_bundle_version", "key_bundle_issued_at", "key_bundle_signature"]
        );
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn schema_24_adds_the_read_state_table() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration24-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        drop(Broker::new_persistent(&path).unwrap());
        Connection::open(&path)
            .unwrap()
            .execute_batch(
                "DROP INDEX idx_chat_read_state_owner_revision; DROP TABLE chat_read_state;
                 PRAGMA user_version = 23;",
            )
            .unwrap();
        for _ in 0..2 {
            drop(Broker::new_persistent(&path).unwrap());
            let db = Connection::open(&path).unwrap();
            assert_eq!(
                db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                49
            );
            let columns = db
                .prepare("SELECT name FROM pragma_table_info('chat_read_state') ORDER BY cid")
                .unwrap()
                .query_map([], |row| row.get::<_, String>(0))
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap();
            assert_eq!(
                columns,
                [
                    "owner_account_id",
                    "peer_account_id",
                    "server_sequence",
                    "unread",
                    "updated_at",
                    "updated_by_device_id",
                    "revision"
                ]
            );
            let indexes = db
                .prepare("SELECT name FROM pragma_index_list('chat_read_state')")
                .unwrap()
                .query_map([], |row| row.get::<_, String>(0))
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap();
            assert!(indexes.contains(&"idx_chat_read_state_owner_revision".to_string()));
        }
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn read_reports_parse_strictly() {
        let parse = |body: &str| {
            ReadReport::from_json(&serde_json::from_str(body).unwrap()).map_err(|error| match error {
                BrokerError::InvalidInput(message) => message,
                other => panic!("{other:?}"),
            })
        };
        assert_eq!(
            parse(r#"{"server_sequence":0}"#),
            Ok(ReadReport { server_sequence: Some(0), unread: false })
        );
        assert_eq!(
            parse(r#"{"unread":true}"#),
            Ok(ReadReport { server_sequence: None, unread: true })
        );
        assert_eq!(
            parse(r#"{"server_sequence":9223372036854775807,"unread":true}"#),
            Ok(ReadReport { server_sequence: Some(i64::MAX), unread: true })
        );
        // serde_json reads `-0` as a float, so it is not a non-negative integer.
        assert_eq!(
            parse(r#"{"server_sequence":-0}"#),
            Err("server_sequence must be a non-negative integer".to_string())
        );
        assert_eq!(
            parse(r#"{"server_sequence":1e2}"#),
            Err("server_sequence must be a non-negative integer".to_string())
        );
    }

    #[test]
    fn voip_tokens_ring_active_devices_and_a_dead_one_is_dropped() {
        let path = std::env::temp_dir().join(format!(
            "tao-voip-tokens-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        let broker = Broker::new_persistent(&path).unwrap();
        let alice = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .unwrap();
        for device_id in ["phone", "pad"] {
            broker
                .add_device(
                    &alice.account_id,
                    DeviceRegistration { device_key: None,
                        device_id: device_id.into(),
                        label: device_id.into(),
                    },
                )
                .unwrap();
        }
        let registration = |token: &str, environment: &str, bundle_id: &str| VoipTokenRegistration {
            push_tag: None,
            token: token.to_string(),
            environment: environment.to_string(),
            bundle_id: bundle_id.to_string(),
        };
        for (device_id, token) in [("phone", "0101010101010101010101010101010101010101010101010101010101010101"), ("pad", "0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a")] {
            let response = broker
                .register_voip_token(
                    &alice.account_id,
                    device_id,
                    registration(token, "development", " org.example.TaoS.iOS "),
                )
                .unwrap();
            assert_eq!(
                (response.platform.as_str(), response.environment.as_str()),
                ("voip", "development")
            );
        }
        // A device has one VoIP token: a new one replaces it.
        broker
            .register_voip_token(
                &alice.account_id,
                "phone",
                registration("0202020202020202020202020202020202020202020202020202020202020202", "production", "org.example.TaoS.iOS"),
            )
            .unwrap();
        for rejected in [
            registration("t", "staging", "org.example.TaoS.iOS"),
            registration(" ", "production", "org.example.TaoS.iOS"),
            registration("t", "production", " "),
            // An APNs token is 64 to 200 hex digits: it goes into the request path.
            registration("t", "production", "org.example.TaoS.iOS"),
            registration(&"0g".repeat(32), "production", "org.example.TaoS.iOS"),
            registration(&"ab".repeat(31), "production", "org.example.TaoS.iOS"),
            registration(&"ab".repeat(101), "production", "org.example.TaoS.iOS"),
            registration(&format!("{}/x", "ab".repeat(32)), "production", "org.example.TaoS.iOS"),
        ] {
            assert!(matches!(
                broker.register_voip_token(&alice.account_id, "phone", rejected),
                Err(BrokerError::InvalidInput(_))
            ));
        }
        assert!(matches!(
            broker.register_voip_token(
                &alice.account_id,
                "unknown",
                registration(&"ab".repeat(100), "production", "org.example.TaoS.iOS"),
            ),
            Err(BrokerError::DeviceNotFound)
        ));
        let tokens = |broker: &Broker| {
            broker
                .voip_tokens(&alice.account_id)
                .unwrap()
                .into_iter()
                .map(|token| {
                    (
                        token.device_id,
                        token.environment,
                        token.token,
                        token.bundle_id,
                    )
                })
                .collect::<Vec<_>>()
        };
        assert_eq!(
            tokens(&broker),
            [
                (
                    "pad".to_string(),
                    "development".to_string(),
                    "0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a".to_string(),
                    "org.example.TaoS.iOS".to_string()
                ),
                (
                    "phone".to_string(),
                    "production".to_string(),
                    "0202020202020202020202020202020202020202020202020202020202020202".to_string(),
                    "org.example.TaoS.iOS".to_string()
                ),
            ]
        );
        // Only the active devices ring.
        Connection::open(&path)
            .unwrap()
            .execute(
                "UPDATE devices SET active = 0 WHERE account_id = ?1 AND device_id = 'pad'",
                [&alice.account_id],
            )
            .unwrap();
        assert_eq!(tokens(&broker).len(), 1);

        // A dead token is dropped, but never the replacement registered meanwhile.
        assert!(
            !broker
                .delete_voip_token(&alice.account_id, "phone", "0101010101010101010101010101010101010101010101010101010101010101")
                .unwrap()
        );
        assert!(
            broker
                .delete_voip_token(&alice.account_id, "phone", "0202020202020202020202020202020202020202020202020202020202020202")
                .unwrap()
        );
        assert!(tokens(&broker).is_empty());
        drop(broker);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn push_tokens_lists_the_active_devices_tokens() {
        let broker = Broker::new();
        let alice = TestIdentity::new();
        broker
            .register_account(alice.registration("Alice"))
            .unwrap();
        for device_id in ["phone", "mac"] {
            broker
                .add_device(
                    &alice.account_id,
                    DeviceRegistration { device_key: None,
                        device_id: device_id.into(),
                        label: device_id.into(),
                    },
                )
                .unwrap();
        }
        broker
            .register_push_token(
                &alice.account_id,
                "phone",
                PushTokenRegistration {
                    push_tag: None,
                    accepts: Vec::new(),
                    platform: "fcm".to_string(),
                    token: "fcm-phone".to_string(),
                    environment: None,
                    bundle_id: None,
                },
            )
            .unwrap();
        broker
            .register_push_token(
                &alice.account_id,
                "mac",
                PushTokenRegistration {
                    push_tag: None,
                    accepts: Vec::new(),
                    platform: "apns".to_string(),
                    token: "0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b".to_string(),
                    environment: Some("development".to_string()),
                    bundle_id: Some("org.example.TaoS".to_string()),
                },
            )
            .unwrap();
        let listed = broker
            .push_tokens(&alice.account_id)
            .unwrap()
            .into_iter()
            .map(|token| (token.device_id, token.platform, token.token))
            .collect::<Vec<_>>();
        assert_eq!(
            listed,
            [
                ("mac".to_string(), "apns".to_string(), "0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b".to_string()),
                ("phone".to_string(), "fcm".to_string(), "fcm-phone".to_string()),
            ]
        );
        assert!(broker.push_tokens("nobody").unwrap().is_empty());
    }

    // ---- Invites and circles, schema 25 (docs/protocol.md "Invites", "Account circles") ----

    const SCHEMA_24_FIXTURE: &str = include_str!("../tests/fixtures/schema_24.sql");
    const FIXTURE_ANNA: &str = "FixtureAnna0000000000000000000000000000000";
    const FIXTURE_BORIS: &str = "FixtureBoris000000000000000000000000000000";
    const FIXTURE_ROBOT: &str = "FixtureRobot000000000000000000000000000000";

    fn table_columns(db: &Connection, table: &str) -> Vec<String> {
        db.prepare(&format!("SELECT name FROM pragma_table_info('{table}') ORDER BY cid"))
            .unwrap()
            .query_map([], |row| row.get::<_, String>(0))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap()
    }

    fn count(db: &Connection, sql: &str) -> i64 {
        db.query_row(sql, [], |row| row.get(0)).unwrap()
    }

    #[test]
    fn schema_25_migrates_a_schema_24_database_with_its_data() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration25-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        Connection::open(&path).unwrap().execute_batch(SCHEMA_24_FIXTURE).unwrap();
        // One account with real keys on top of the fixture's rows, to register again afterwards.
        let carol = TestIdentity::new();
        Connection::open(&path)
            .unwrap()
            .execute(
                "INSERT INTO accounts (account_id, display_name, signing_public_key,
                    encryption_public_key, created_at) VALUES (?1, 'Carol', ?2, ?2, 1792562866673)",
                rusqlite::params![carol.account_id, carol.public_key],
            )
            .unwrap();
        for _ in 0..2 {
            let broker = Broker::new_persistent(&path)
                .unwrap()
                .with_registration_mode(RegistrationMode::Invite);
            assert!(
                matches!(
                    broker.register_account(carol.registration("Carol")),
                    Err(BrokerError::AccountExists)
                ),
                "an account from before the migration still registers as existing"
            );
            drop(broker);
            let db = Connection::open(&path).unwrap();
            assert_eq!(count(&db, "PRAGMA user_version"), 49);
            assert_eq!(
                table_columns(&db, "invites"),
                ["code", "label", "circle", "created_at", "expires_at", "max_uses", "use_count", "revoked_at", "created_by"]
            );
            assert_eq!(table_columns(&db, "invite_uses"), ["code", "account_id", "used_at"]);
            assert_eq!(table_columns(&db, "account_circles"), ["account_id", "circle", "set_at"]);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM pragma_foreign_key_check"), 0);
            // Nothing that existed changed, and every account is a member.
            assert_eq!(count(&db, "SELECT COUNT(*) FROM accounts"), 4);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM devices"), 2);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM subscriptions WHERE state = 'accepted'"), 1);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM encrypted_messages WHERE chat_id = 'we'"), 1);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM device_deliveries WHERE state = 'pending'"), 1);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM we_members"), 2);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM account_file_vault_settings WHERE enabled = 1"), 1);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM chat_read_state"), 1);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM deleted_accounts"), 1);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM account_circles"), 0);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM invites"), 0);
        }

        // The new tables work on the migrated data.
        let broker = Broker::new_persistent(&path)
            .unwrap()
            .with_registration_mode(RegistrationMode::Invite);
        let (people, bots) = broker.server_admin_listing(&HashSet::new()).unwrap();
        assert_eq!(people.len(), 3);
        assert!(people.iter().all(|person| person.circle == "member"));
        assert!(bots.iter().all(|bot| bot.circle == "member"));
        assert_eq!(bots.len(), 1);
        assert_eq!(bots[0].account_id, FIXTURE_ROBOT);
        let changed = broker.set_account_circle(FIXTURE_BORIS, "outer").unwrap();
        assert!(changed.we_removed);
        assert_eq!(
            broker.we_members().unwrap().into_iter().map(|member| member.account_id).collect::<Vec<_>>(),
            [FIXTURE_ANNA]
        );
        assert!(broker.is_outer(FIXTURE_BORIS).unwrap());
        assert!(!broker.is_outer(FIXTURE_ANNA).unwrap());
        let invite = broker
            .create_invite(&InviteCreate {
                label: Some("Dora".to_string()),
                circle: "outer".to_string(),
                expires_in_hours: 1,
                max_uses: 1,
            }, None)
            .unwrap();
        let dora = TestIdentity::new();
        let mut registration = dora.registration("Dora");
        registration.invite_code = Some(invite.code.clone());
        broker.register_account(registration).unwrap();
        assert!(broker.is_outer(&dora.account_id).unwrap());
        drop(broker);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn deleting_an_account_takes_its_circle_and_use_but_not_the_count() {
        let broker = Broker::new().with_registration_mode(RegistrationMode::Invite);
        let invite = broker
            .create_invite(&InviteCreate {
                label: None,
                circle: "outer".to_string(),
                expires_in_hours: 168,
                max_uses: 2,
            }, None)
            .unwrap();
        let guest = TestIdentity::new();
        let mut registration = guest.registration("Guest");
        registration.invite_code = Some(invite.code.clone());
        broker.register_account(registration).unwrap();
        assert!(broker.is_outer(&guest.account_id).unwrap());
        assert_eq!(broker.invites().unwrap()[0].uses.len(), 1);

        broker.delete_account(&guest.account_id, crate::store::WipeBy::Admin, None).unwrap();
        let invite = broker.invites().unwrap().remove(0);
        assert_eq!(invite.use_count, 1);
        assert!(invite.uses.is_empty());
        assert_eq!(invite.status, "active");
        assert!(!broker.is_outer(&guest.account_id).unwrap());
        // The same keys stay deleted, invitation or not.
        let mut again = guest.registration("Guest");
        again.invite_code = Some(invite.code);
        assert!(matches!(broker.register_account(again), Err(BrokerError::AccountDeleted(_))));
        assert_eq!(broker.invites().unwrap()[0].use_count, 1, "a refused registration uses nothing");
    }

    #[test]
    fn threads_racing_for_an_invitation_get_only_its_uses() {
        let broker = std::sync::Arc::new(Broker::new().with_registration_mode(RegistrationMode::Invite));
        let code = broker
            .create_invite(&InviteCreate {
                label: None,
                circle: "member".to_string(),
                expires_in_hours: 1,
                max_uses: 3,
            }, None)
            .unwrap()
            .code;
        let threads: Vec<_> = (0..16)
            .map(|_| {
                let broker = broker.clone();
                let code = code.clone();
                std::thread::spawn(move || {
                    let identity = TestIdentity::new();
                    let mut registration = identity.registration("Racer");
                    registration.invite_code = Some(code);
                    broker.register_account(registration)
                })
            })
            .collect();
        let results: Vec<_> = threads.into_iter().map(|thread| thread.join().unwrap()).collect();
        assert_eq!(results.iter().filter(|result| result.is_ok()).count(), 3);
        assert!(
            results
                .iter()
                .filter_map(|result| result.as_ref().err())
                .all(|error| matches!(error, BrokerError::InviteInvalid))
        );
        let invite = broker.invites().unwrap().remove(0);
        assert_eq!((invite.use_count, invite.uses.len()), (3, 3));
        assert_eq!(broker.stats().account_count, 3);
    }

    /// Schema 47 (docs/protocol.md "Invites": the creator): a schema 46 database keeps its
    /// invitations, without a creator, and they still register an account, with no contact.
    #[test]
    fn schema_47_gives_old_invitations_no_creator_and_they_keep_working() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration47-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        drop(Broker::new_persistent(&path).unwrap());
        // Back to 46: `invites` as it was, without `created_by` (a column with a foreign key cannot
        // be dropped, so the table is made again; `legacy_alter_table` keeps invite_uses pointing
        // at `invites`).
        Connection::open(&path)
            .unwrap()
            .execute_batch(
                "PRAGMA foreign_keys = OFF; PRAGMA legacy_alter_table = ON;
                 ALTER TABLE invites RENAME TO invites_47;
                 CREATE TABLE invites (
                     code TEXT PRIMARY KEY, label TEXT,
                     circle TEXT NOT NULL CHECK (circle IN ('member', 'outer')),
                     created_at INTEGER NOT NULL, expires_at INTEGER NOT NULL,
                     max_uses INTEGER NOT NULL DEFAULT 1 CHECK (max_uses > 0),
                     use_count INTEGER NOT NULL DEFAULT 0 CHECK (use_count >= 0),
                     revoked_at INTEGER);
                 DROP TABLE invites_47;
                 INSERT INTO invites (code, label, circle, created_at, expires_at, max_uses)
                     VALUES ('OldInvite00000000000', 'Old', 'member', 1, 4102444800000, 2);
                 PRAGMA user_version = 46;",
            )
            .unwrap();
        for _ in 0..2 {
            drop(Broker::new_persistent(&path).unwrap());
            let db = Connection::open(&path).unwrap();
            assert_eq!(count(&db, "PRAGMA user_version"), 49);
            assert_eq!(table_columns(&db, "invites").last().unwrap(), "created_by");
            assert_eq!(count(&db, "SELECT COUNT(*) FROM invites WHERE created_by IS NULL"), 1);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM pragma_foreign_key_check"), 0);
        }
        let broker = Broker::new_persistent(&path)
            .unwrap()
            .with_registration_mode(RegistrationMode::Invite);
        assert_eq!(broker.invites().unwrap()[0].created_by, None);
        let newcomer = TestIdentity::new();
        let mut registration = newcomer.registration("Newcomer");
        registration.invite_code = Some("OldInvite00000000000".to_string());
        broker.register_account(registration).unwrap();
        drop(broker);
        let db = Connection::open(&path).unwrap();
        assert_eq!(count(&db, "SELECT COUNT(*) FROM subscriptions"), 0);
        assert_eq!(count(&db, "SELECT COUNT(*) FROM roster_entries"), 0);
        assert_eq!(count(&db, "SELECT use_count FROM invites"), 1);
        drop(db);
        let _ = std::fs::remove_file(path);
    }

    /// Schema 48 (docs/protocol.md "Muted chats", "Push tags and extra pushes"): a schema 47 database
    /// keeps its tokens, untagged and without extra pushes, and has no mutes.
    #[test]
    fn schema_48_keeps_the_tokens_and_mutes_nothing() {
        let path = std::env::temp_dir().join(format!(
            "tao-migration48-{}.sqlite3",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        let alice = TestIdentity::new();
        let broker = Broker::new_persistent(&path).unwrap();
        let device_id = "alice-phone".to_string();
        broker.register_account(alice.registration("Alice")).unwrap();
        let device = DeviceRegistration { device_key: None, device_id: device_id.clone(), label: "Phone".into() };
        broker.add_device(&alice.account_id, device).unwrap();
        drop(broker);
        Connection::open(&path)
            .unwrap()
            .execute_batch(&format!(
                "INSERT INTO device_push_tokens (account_id, device_id, platform, token, environment, bundle_id, updated_at)
                     VALUES ('{account}', '{device}', 'fcm', 'kept', 'production', '', 1);
                 INSERT INTO device_voip_tokens (account_id, device_id, token, environment, bundle_id, updated_at)
                     VALUES ('{account}', '{device}', 'kept-voip', 'production', 'org.example.TaoS.iOS', 1);
                 DROP TABLE chat_mutes; DROP TABLE account_mute_state;
                 ALTER TABLE device_push_tokens DROP COLUMN push_tag;
                 ALTER TABLE device_push_tokens DROP COLUMN accepts;
                 ALTER TABLE device_voip_tokens DROP COLUMN push_tag;
                 PRAGMA user_version = 47;",
                account = alice.account_id,
                device = device_id,
            ))
            .unwrap();
        for _ in 0..2 {
            let broker = Broker::new_persistent(&path).unwrap();
            let token = broker.push_token_for_device(&alice.account_id, &device_id).unwrap();
            assert_eq!((token.token.as_str(), token.push_tag.as_deref()), ("kept", None));
            assert!(!token.accepts("muted") && !token.accepts("call"));
            assert_eq!(broker.mutes_revision(&alice.account_id).unwrap(), 0);
            assert!(!broker.is_chat_muted(&alice.account_id, "we", 0).unwrap());
            drop(broker);
            let db = Connection::open(&path).unwrap();
            assert_eq!(count(&db, "PRAGMA user_version"), 49);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM device_voip_tokens WHERE push_tag IS NULL"), 1);
            assert_eq!(count(&db, "SELECT COUNT(*) FROM pragma_foreign_key_check"), 0);
        }
        let _ = std::fs::remove_file(path);
    }

    include!("store_security_tests.rs");
}
