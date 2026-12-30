//! We, the server's shared chat (docs/protocol.md "We", docs/we-chat.md).
//!
//! Its members are the server admin's list, `we_members`, and — once the admin's client signed one —
//! the latest signed list too (`we_participants`; docs/protocol.md "We's signed member list"). A
//! member writes to We by sealing the message once for every member, itself included, and sending
//! all the copies in one request. The broker checks each copy, stores it as an ordinary envelope
//! that it marks with the chat, and delivers it like any other; it never reads one.

use std::collections::{BTreeMap, BTreeSet};

use rusqlite::{Connection, OptionalExtension, params};

use super::groups::{
    GroupsChanged, HAND_OVER_CHANGES_ONLY_THE_ADMIN, bump_on, check_document_body, group_account,
    hands_over, max_sequence_on, parse_stored,
};
use super::{
    Broker, BrokerError, account_on, ensure_active_device, key_bundle_from_columns, message_on,
    queries, storage_error, verify_envelope_with_key,
};
use crate::crypto::{CryptoError, sha256_hex, verify_ed25519};
use crate::protocol::{
    GroupDocument, GroupRevisionEntry, MessageEnvelope, SendMessageResponse, SignedRequest,
    WE_CHAT_ID, WE_COPIES_MAX, WeChatMember, WeChatResponse, WeCopyAccepted, WeCopyRejected,
    WeDocumentPutRequest, WeRevisionsResponse, WeSendRequest, WeSendResponse,
    canonical_group_document,
};

const NOT_A_MEMBER: &str = "not a member of We";
/// docs/protocol.md "Frozen accounts": no copy for a frozen member is stored.
const FROZEN: &str = "account_frozen";
const DIFFERENT_ENVELOPE: &str = "message id already exists with a different envelope";
/// The We document's fixed title (docs/protocol.md "We's signed member list").
const WE_TITLE: &str = "We";
const WE_REVISION_CONFLICT: &str = "we revision conflict";

/// A copy stored by this request, to deliver live and announce once it commits.
#[derive(Debug, Clone)]
pub struct WeDelivery {
    pub envelope: MessageEnvelope,
    pub response: SendMessageResponse,
}

/// A member of a chat written to with one copy per member (We, a group): whether the admin froze
/// it, and whether it is the group's bot.
#[derive(Debug, Clone, Copy)]
pub(super) struct ChatMember {
    pub frozen: bool,
    pub bot: bool,
}

impl Broker {
    /// Whether the account is in We and, only for a member, who is, with their keys; for a member
    /// and the server admin also the latest signed list and the admin's keys, and for the server
    /// admin the list Server Admin keeps.
    pub fn we_chat(&self, account_id: &str) -> Result<WeChatResponse, BrokerError> {
        we_chat_on(self, &self.connection(), account_id)
    }

    /// `PUT /v1/we/document` (docs/protocol.md "We's signed member list"): the server admin's next
    /// signed list of We. From then on We is whoever both lists name: the admin's list in Server
    /// Admin and this one. Answers We as the admin now sees it, and whose groups revision went up —
    /// the admin and everyone this or the previous revision lists — so their clients read We again.
    pub fn put_we_document(
        &self,
        signed: &SignedRequest,
        request: WeDocumentPutRequest,
    ) -> Result<(WeChatResponse, GroupsChanged), BrokerError> {
        let document = request.document;
        check_we_document_shape(&document)?;
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_device(&transaction, &signed.account_id, &signed.device_id)?;
        let server_admin = self.admin_on(&transaction)?;
        let latest = latest_document_on(&transaction)?;
        // docs/protocol.md "Handing over to a new admin": the admin who signed the latest list, no
        // longer the server admin, signs the revision that names the server admin.
        let hand_over = match (&server_admin, &latest) {
            (Some(admin), Some((latest, _))) => {
                admin.account_id != signed.account_id && latest.admin_account_id == signed.account_id
            }
            _ => false,
        };
        if !hand_over
            && server_admin.as_ref().is_none_or(|admin| admin.account_id != signed.account_id)
            && we_handed_over_before_on(&transaction, &document, &signed.account_id)?
        {
            // The previous admin's hand-over again (a retry), answered as it was.
            let view = we_chat_on(self, &transaction, &signed.account_id)?;
            return Ok((view, Vec::new()));
        }
        let signer_key = if hand_over {
            let admin = server_admin.as_ref().expect("a hand-over has a server admin");
            if document.admin_account_id != admin.account_id {
                return Err(BrokerError::Forbidden(
                    "the document's admin_account_id must be the server admin".to_string(),
                ));
            }
            account_on(&transaction, &signed.account_id)?.signing_public_key
        } else {
            let admin = server_admin
                .as_ref()
                .filter(|admin| admin.account_id == signed.account_id)
                .ok_or_else(|| {
                    BrokerError::Forbidden("only the server admin signs We's members".to_string())
                })?;
            if document.admin_account_id != admin.account_id {
                return Err(BrokerError::Forbidden(
                    "the document's admin_account_id must be the server admin".to_string(),
                ));
            }
            if latest
                .as_ref()
                .is_some_and(|(latest, _)| latest.admin_account_id != admin.account_id)
            {
                return Err(BrokerError::Forbidden(
                    "another admin signed We's members".to_string(),
                ));
            }
            admin.signing_public_key.clone()
        };
        let server_admin_id = server_admin
            .as_ref()
            .map(|admin| admin.account_id.clone())
            .unwrap_or_default();
        verify_ed25519(
            &signer_key,
            canonical_group_document(&document).as_bytes(),
            &document.signature,
        )?;
        let listed_before: Vec<String> = match &latest {
            None if document.revision != 1 => {
                return Err(BrokerError::GroupConflict(WE_REVISION_CONFLICT.to_string()));
            }
            None => Vec::new(),
            Some((current, _)) => {
                if document.revision <= current.revision {
                    // The same revision again (a retry) is answered as it was; anything else lost
                    // the race.
                    if document_on(&transaction, document.revision)?.as_ref() == Some(&document) {
                        let view = we_chat_on(self, &transaction, &signed.account_id)?;
                        return Ok((view, Vec::new()));
                    }
                    return Err(BrokerError::GroupConflict(WE_REVISION_CONFLICT.to_string()));
                }
                let previous = sha256_hex(canonical_group_document(current).as_bytes());
                if document.revision != current.revision + 1 || document.previous != previous {
                    return Err(BrokerError::GroupConflict(WE_REVISION_CONFLICT.to_string()));
                }
                if hand_over && !hands_over(&document, current) {
                    return Err(BrokerError::InvalidInput(HAND_OVER_CHANGES_ONLY_THE_ADMIN.to_string()));
                }
                current.members.clone()
            }
        };
        for member in &document.members {
            super::server_admin::person_on(&transaction, member)?;
        }
        let now = crate::clock::unix_millis();
        transaction
            .execute(
                "INSERT INTO we_documents (revision, admin_account_id, document_json, accepted_at, after_sequence)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                params![
                    document.revision,
                    document.admin_account_id,
                    serde_json::to_string(&document)
                        .map_err(|error| BrokerError::Storage(error.to_string()))?,
                    now,
                    max_sequence_on(&transaction)?,
                ],
            )
            .map_err(storage_error)?;
        transaction
            .execute("DELETE FROM we_signed_members", [])
            .map_err(storage_error)?;
        for member in &document.members {
            transaction
                .execute(
                    "INSERT INTO we_signed_members (account_id) VALUES (?1)",
                    [member],
                )
                .map_err(storage_error)?;
        }
        let mut affected: BTreeSet<String> = listed_before.into_iter().collect();
        affected.extend(document.members.iter().cloned());
        affected.insert(server_admin_id);
        // The previous admin, who handed it over, hears of it too.
        affected.insert(signed.account_id.clone());
        let changed = bump_on(&transaction, &affected)?;
        let view = we_chat_on(self, &transaction, &signed.account_id)?;
        transaction.commit().map_err(storage_error)?;
        Ok((view, changed))
    }

    /// The admin's list changed in Server Admin: its groups revision goes up, so its client reads
    /// We and signs the change (docs/protocol.md "We's signed member list").
    pub fn note_we_list_changed(&self) -> Result<GroupsChanged, BrokerError> {
        let connection = self.connection();
        let Some(admin) = self.admin_on(&connection)? else {
            return Ok(Vec::new());
        };
        bump_on(&connection, &BTreeSet::from([admin.account_id]))
    }

    /// `GET /v1/we/revisions` (docs/protocol.md "We's signed member list"): the signed lists the
    /// account may see, oldest first, each with its `after_sequence` — every one for a member of We,
    /// the server admin, and whoever the latest names or signed; for a former member those up to the
    /// one that stopped naming it; none for anybody else.
    pub fn we_revisions(&self, signed: &SignedRequest) -> Result<WeRevisionsResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_device(&connection, &signed.account_id, &signed.device_id)?;
        let all = all_documents_on(&connection)?;
        let account_id = signed.account_id.as_str();
        let sees_all = is_member_on(&connection, account_id)?
            || self
                .admin_on(&connection)?
                .is_some_and(|admin| admin.account_id == account_id)
            || all.last().is_some_and(|latest| {
                latest.document.admin_account_id == account_id
                    || latest.document.members.iter().any(|member| member == account_id)
            });
        let until = if sees_all {
            i64::MAX
        } else {
            // The revision after the last one that named it: the one that took it off.
            match all
                .iter()
                .rev()
                .find(|entry| entry.document.members.iter().any(|member| member == account_id))
            {
                Some(entry) => entry.document.revision + 1,
                None => 0,
            }
        };
        Ok(WeRevisionsResponse {
            revisions: all
                .into_iter()
                .filter(|entry| entry.document.revision <= until)
                .collect(),
        })
    }

    /// Stores the copies of one We message. A copy for an account outside We, or for a member the
    /// admin froze, is refused, not stored; a member without a copy is named in
    /// `missing_account_ids` (a frozen one is not). The same copy again is accepted once more and
    /// stored once.
    pub fn send_we(
        &self,
        signed: &SignedRequest,
        request: WeSendRequest,
    ) -> Result<(WeSendResponse, Vec<WeDelivery>), BrokerError> {
        let recipients = check_copies(signed, &request.copies, "We")?;
        let signing_key = self.verify_copies_unlocked(signed, &request.copies, WE_CHAT_ID, |connection| {
            ensure_member(connection, &signed.account_id)
        })?;
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_device(&transaction, &signed.account_id, &signed.device_id)?;
        ensure_signing_key_on(&transaction, &signed.account_id, &signing_key)?;
        ensure_member(&transaction, &signed.account_id)?;
        let members: BTreeMap<String, ChatMember> = members_on(&transaction)?
            .into_iter()
            .map(|member| {
                let frozen = member.frozen;
                (member.account_id, ChatMember { frozen, bot: false })
            })
            .collect();
        let (mut response, deliveries) = self.store_copies_on(
            &transaction,
            request.copies,
            WE_CHAT_ID,
            &members,
            NOT_A_MEMBER,
        )?;
        transaction.commit().map_err(storage_error)?;
        response.missing_account_ids = members
            .iter()
            .filter(|(account_id, member)| !member.frozen && !recipients.contains(*account_id))
            .map(|(account_id, _)| account_id.clone())
            .collect();
        Ok((response, deliveries))
    }

    /// The expensive half of taking a chat's copies, with the database unlocked (docs/group-chats.md
    /// §5.3): the device, the signer's right to write (`authorize`) and its signing key are read
    /// under the lock, then every copy's Ed25519 signature is checked without it, so a request with
    /// a thousand copies holds up nobody. Answers the key the copies were checked with, which the
    /// caller's transaction confirms is still the signer's.
    pub(super) fn verify_copies_unlocked(
        &self,
        signed: &SignedRequest,
        copies: &[MessageEnvelope],
        chat_id: &str,
        authorize: impl Fn(&Connection) -> Result<(), BrokerError>,
    ) -> Result<String, BrokerError> {
        let (signing_key, retired) = {
            let connection = self.connection();
            ensure_active_device(&connection, &signed.account_id, &signed.device_id)?;
            authorize(&connection)?;
            (
                account_on(&connection, &signed.account_id)?.signing_public_key,
                super::rotation::envelope_retired_keys_on(
                    &connection,
                    &signed.account_id,
                    crate::clock::unix_millis(),
                )?,
            )
        };
        for (index, copy) in copies.iter().enumerate() {
            #[cfg(test)]
            if index == 0 {
                self.copy_check_gate.pass();
            }
            let _ = index;
            verify_envelope_with_key(copy, &signing_key, &retired, Some(chat_id))?;
        }
        Ok(signing_key)
    }

    /// Stores the checked copies of one message of a shared chat (We, a group) within the caller's
    /// transaction: each for a member that is not frozen, under the chat's id; the rest come back
    /// refused. `missing_account_ids` is left for the caller, who knows who should have a copy.
    pub(super) fn store_copies_on(
        &self,
        transaction: &Connection,
        copies: Vec<MessageEnvelope>,
        chat_id: &str,
        members: &BTreeMap<String, ChatMember>,
        not_a_member: &str,
    ) -> Result<(WeSendResponse, Vec<WeDelivery>), BrokerError> {
        let mut accepted = Vec::new();
        let mut rejected = Vec::new();
        let mut deliveries = Vec::new();
        for copy in copies {
            match members.get(&copy.recipient_account_id) {
                None => {
                    rejected.push(rejected_copy(&copy, not_a_member));
                    continue;
                }
                Some(member) if member.frozen => {
                    rejected.push(rejected_copy(&copy, FROZEN));
                    continue;
                }
                Some(_) => {}
            }
            // A message's id names one author in a chat: another member's message under the same
            // id would let this sender's deletion take it (docs/protocol.md "Deleting Messages").
            if let Some(client_message_id) = copy.client_message_id.as_deref()
                && client_message_id_taken_on(
                    transaction,
                    client_message_id,
                    chat_id,
                    &copy.sender_account_id,
                )?
            {
                rejected.push(rejected_copy(&copy, DIFFERENT_ENVELOPE));
                continue;
            }
            let stored_before = message_on(transaction, &copy.message_id)?.is_some();
            let response = match self.store_verified_message_on(
                transaction,
                copy.clone(),
                None,
                false,
                Some(chat_id),
            ) {
                Ok(response) => response,
                Err(BrokerError::MessageConflict) => {
                    rejected.push(rejected_copy(&copy, DIFFERENT_ENVELOPE));
                    continue;
                }
                Err(error) => return Err(error),
            };
            accepted.push(WeCopyAccepted {
                message_id: copy.message_id.clone(),
                recipient_account_id: copy.recipient_account_id.clone(),
                server_sequence: response.server_sequence,
                accepted_at_ms: response.accepted_at_ms,
            });
            if !stored_before {
                // What a device receives carries the broker's claims, never the sender's.
                let mut envelope = copy;
                envelope.delegated_by = None;
                envelope.chat_id = Some(chat_id.to_string());
                deliveries.push(WeDelivery { envelope, response });
            }
        }
        Ok((
            WeSendResponse {
                accepted,
                rejected,
                missing_account_ids: Vec::new(),
            },
            deliveries,
        ))
    }
}

/// Whether a message of the chat already carries this `client_message_id` from another sender.
fn client_message_id_taken_on(
    connection: &Connection,
    client_message_id: &str,
    chat_id: &str,
    sender_account_id: &str,
) -> Result<bool, BrokerError> {
    connection
        .query_row(
            "SELECT EXISTS (SELECT 1 FROM encrypted_messages
                WHERE client_message_id = ?1 AND chat_id = ?2 AND sender_account_id <> ?3)",
            (client_message_id, chat_id, sender_account_id),
            |row| row.get(0),
        )
        .map_err(storage_error)
}

/// The shape of one message's copies, before anything is looked up: 1 to 1,000 of them, each the
/// signer's, one per recipient. Answers the recipients.
pub(super) fn check_copies(
    signed: &SignedRequest,
    copies: &[MessageEnvelope],
    chat: &str,
) -> Result<BTreeSet<String>, BrokerError> {
    if copies.is_empty() || copies.len() > WE_COPIES_MAX {
        return Err(BrokerError::InvalidInput(format!(
            "{chat} takes 1 to {WE_COPIES_MAX} copies per request"
        )));
    }
    let mut recipients = BTreeSet::new();
    for copy in copies {
        if copy.sender_account_id != signed.account_id || copy.sender_device_id != signed.device_id {
            return Err(BrokerError::InvalidInput(
                "signed sender and every copy's sender must match".to_string(),
            ));
        }
        if !recipients.insert(copy.recipient_account_id.clone()) {
            return Err(BrokerError::InvalidInput(format!(
                "{chat} takes one copy per recipient"
            )));
        }
    }
    Ok(recipients)
}

/// The key the copies were checked with is still the signer's: it did not change while the
/// database was unlocked.
pub(super) fn ensure_signing_key_on(
    connection: &Connection,
    account_id: &str,
    signing_key: &str,
) -> Result<(), BrokerError> {
    if account_on(connection, account_id)?.signing_public_key == signing_key {
        Ok(())
    } else {
        Err(BrokerError::Crypto(CryptoError::InvalidSignature))
    }
}

fn ensure_member(connection: &Connection, account_id: &str) -> Result<(), BrokerError> {
    if is_member_on(connection, account_id)? {
        Ok(())
    } else {
        Err(BrokerError::WeMembershipRequired)
    }
}

pub(super) fn is_member_on(connection: &Connection, account_id: &str) -> Result<bool, BrokerError> {
    connection
        .query_row(queries::WE_CHAT_MEMBER, [account_id], |_| Ok(()))
        .optional()
        .map(|found| found.is_some())
        .map_err(storage_error)
}

fn members_on(connection: &Connection) -> Result<Vec<WeChatMember>, BrokerError> {
    let mut statement = connection
        .prepare(queries::WE_CHAT_MEMBERS)
        .map_err(storage_error)?;
    statement
        .query_map([], |row| {
            let account_id: String = row.get(0)?;
            Ok(WeChatMember {
                key_chain: super::rotation::key_chain_rows(connection, &account_id)?,
                account_id,
                display_name: row.get(1)?,
                signing_public_key: row.get(2)?,
                encryption_public_key: row.get(3)?,
                added_at: row.get(4)?,
                key_bundle: key_bundle_from_columns(row.get(5)?, row.get(6)?, row.get(7)?),
                frozen: row.get(8)?,
            })
        })
        .map_err(storage_error)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage_error)
}

fn rejected_copy(copy: &MessageEnvelope, error: &str) -> WeCopyRejected {
    WeCopyRejected {
        message_id: copy.message_id.clone(),
        recipient_account_id: copy.recipient_account_id.clone(),
        error: error.to_string(),
    }
}

/// `GET /v1/we` on a connection the caller holds.
fn we_chat_on(
    broker: &Broker,
    connection: &Connection,
    account_id: &str,
) -> Result<WeChatResponse, BrokerError> {
    let member = is_member_on(connection, account_id)?;
    let admin = broker.admin_on(connection)?;
    let manager = admin
        .as_ref()
        .is_some_and(|admin| admin.account_id == account_id);
    let stored = latest_document_on(connection)?;
    // docs/protocol.md "Handing over to a new admin": an earlier server admin that signed the latest
    // list hands it over to this one.
    let hand_over = admin.is_some()
        && !manager
        && stored
            .as_ref()
            .is_some_and(|(document, _)| document.admin_account_id == account_id);
    let latest = if member || manager || hand_over { stored } else { None };
    Ok(WeChatResponse {
        chat_id: WE_CHAT_ID.to_string(),
        member,
        members: if member {
            members_on(connection)?
        } else {
            Vec::new()
        },
        after_sequence: latest.as_ref().map(|(_, after_sequence)| *after_sequence),
        document: latest.map(|(document, _)| document),
        admin: if member || manager || hand_over {
            admin.map(group_account)
        } else {
            None
        },
        manager,
        list: if manager {
            Some(super::server_admin::members_on(connection)?)
        } else {
            None
        },
        hand_over,
    })
}

/// Every We document as signed, oldest first, each with its `after_sequence`.
fn all_documents_on(connection: &Connection) -> Result<Vec<GroupRevisionEntry>, BrokerError> {
    let mut statement = connection
        .prepare("SELECT document_json, after_sequence FROM we_documents ORDER BY revision")
        .map_err(storage_error)?;
    statement
        .query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?)))
        .map_err(storage_error)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage_error)?
        .into_iter()
        .map(|(json, after_sequence)| {
            Ok(GroupRevisionEntry {
                document: parse_stored(&json)?,
                after_sequence,
            })
        })
        .collect()
}

/// Whether `document` is a stored hand-over the signer made: the list before it was the signer's.
fn we_handed_over_before_on(
    connection: &Connection,
    document: &GroupDocument,
    signer: &str,
) -> Result<bool, BrokerError> {
    if document.revision < 2 {
        return Ok(false);
    }
    let (Some(stored), Some(before)) = (
        document_on(connection, document.revision)?,
        document_on(connection, document.revision - 1)?,
    ) else {
        return Ok(false);
    };
    Ok(stored == *document && before.admin_account_id == signer && stored.admin_account_id != signer)
}

/// The latest We document and the `after_sequence` it was accepted at; none before the first.
pub(super) fn latest_document_on(
    connection: &Connection,
) -> Result<Option<(GroupDocument, i64)>, BrokerError> {
    let row: Option<(String, i64)> = connection
        .query_row(
            "SELECT document_json, after_sequence FROM we_documents ORDER BY revision DESC LIMIT 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(storage_error)?;
    row.map(|(json, after_sequence)| Ok((parse_stored(&json)?, after_sequence)))
        .transpose()
}

fn document_on(connection: &Connection, revision: i64) -> Result<Option<GroupDocument>, BrokerError> {
    let json: Option<String> = connection
        .query_row(
            "SELECT document_json FROM we_documents WHERE revision = ?1",
            [revision],
            |row| row.get(0),
        )
        .optional()
        .map_err(storage_error)?;
    json.map(|json| parse_stored(&json)).transpose()
}

/// What a We document must look like before its signature is checked: a group document with the
/// id `we`, titled `We`, never archived, without a bot; it may list nobody.
fn check_we_document_shape(document: &GroupDocument) -> Result<(), BrokerError> {
    let invalid = |message: &str| Err(BrokerError::InvalidInput(message.to_string()));
    if document.group_id != WE_CHAT_ID {
        return invalid("the We document's group_id is we");
    }
    if document.title != WE_TITLE {
        return invalid("the We document's title is We");
    }
    if document.archived {
        return invalid("We is never archived");
    }
    if document.bot_account_id.is_some() {
        return invalid("We has no bot");
    }
    check_document_body(document, true)
}
