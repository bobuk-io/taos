//! Groups (docs/protocol.md "Groups", docs/group-chats.md): chats whose members the server admin
//! signs.
//!
//! The admin's client signs every revision of a group's document with the admin's account key, and
//! a member signs its own leave statement. After `TAO_ADMIN_ACCOUNT_ID` changes, a group stays its
//! previous admin's until that admin's client hands it over: the next revision, naming the server
//! admin and signed by the previous one (docs/protocol.md "Handing over to a new admin"). The broker checks both signatures before it keeps
//! anything, so what it stores is what the clients check, and it delivers a group's copies only to
//! the group's members now. Sending is We's: one sealed copy per member in one request, stored and
//! delivered without being read; the copies' signatures are checked with the database unlocked.

use std::collections::{BTreeMap, BTreeSet};

use rusqlite::{Connection, OptionalExtension, params};

use super::we::{ChatMember, WeDelivery};
use super::{
    Account, Broker, BrokerError, account_on, ensure_active_device, storage_error,
};
use crate::crypto::{sha256_hex, verify_ed25519};
use crate::protocol::{
    GROUP_TITLE_MAX_CHARS, GroupAccount, GroupBotInfo, GroupDocument, GroupLeaveEntry,
    GroupLeaveRequest, GroupLeaveStatement, GroupPutRequest, GroupRevisionEntry,
    GroupRevisionsResponse, GroupView, GroupsResponse, ServerAdminHandOver,
    ServerAdminPendingChat, SignedRequest, WeSendRequest, WeSendResponse,
    canonical_group_document, canonical_group_leave, is_group_id,
};

const NOT_A_MEMBER: &str = "not a member of this group";
const REVISION_CONFLICT: &str = "group revision conflict";
const ONLY_THE_ADMIN: &str = "only the server admin manages groups";
/// docs/protocol.md "Handing over to a new admin": a hand-over moves the group, nothing else.
pub(super) const HAND_OVER_CHANGES_ONLY_THE_ADMIN: &str =
    "a hand-over changes only the admin and moves nobody in";

/// TAO_GROUP_BOT_ACCOUNT_ID: the one bot a group may have.
pub(super) fn group_bot_account_id_from_env() -> Option<String> {
    std::env::var("TAO_GROUP_BOT_ACCOUNT_ID")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

/// How much of a group an account sees: up to `revision`, the latest for the server admin and for
/// whoever the latest revision lists, the one that stopped listing a former member. A former member
/// sees no leave statement against that revision: they came after it was gone.
#[derive(Clone, Copy)]
struct Sight {
    revision: i64,
    former: bool,
}

impl Sight {
    /// The newest revision whose leave statements the account sees.
    fn leaves_until(self) -> i64 {
        if self.former { self.revision - 1 } else { self.revision }
    }
}

/// A group's latest revision, as the `groups` row keeps it.
struct GroupRow {
    group_id: String,
    admin_account_id: String,
    revision: i64,
    archived: bool,
}

/// What an account may do with a group's messages and files.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Writing {
    /// Send to it: a member of a group that is not archived.
    Send,
    /// Act on what is there already (delete its own messages): a member, archived or not.
    Member,
}

/// Account changes whose `account_group_state` went up, with the new revision: the live frames to
/// send once the transaction commits.
pub type GroupsChanged = Vec<(String, i64)>;

impl Broker {
    #[cfg(test)]
    pub(crate) fn with_group_bot_account_id(mut self, account_id: Option<&str>) -> Self {
        self.group_bot_account_id = account_id.map(str::to_string);
        self
    }

    /// TAO_GROUP_BOT_ACCOUNT_ID as set, whether or not it names a bot that counts.
    pub fn group_bot_account_id(&self) -> Option<&str> {
        self.group_bot_account_id.as_deref()
    }

    /// `server-info`'s `group_bot`: TAO_GROUP_BOT_ACCOUNT_ID while it names an end-to-end bot.
    pub fn group_bot(&self) -> Option<GroupBotInfo> {
        let account_id = self.group_bot_account_id.as_deref()?;
        let connection = self.connection();
        let account = account_on(&connection, account_id).ok()?;
        is_e2e_bot(&account).then_some(GroupBotInfo {
            account_id: account.account_id,
            display_name: account.display_name,
        })
    }

    /// `GET /v1/groups`: the groups the account is or was in, every group for the server admin.
    pub fn groups(&self, signed: &SignedRequest) -> Result<GroupsResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_device(&connection, &signed.account_id, &signed.device_id)?;
        let admin = self.admin_on(&connection)?;
        let manager = admin
            .as_ref()
            .is_some_and(|admin| admin.account_id == signed.account_id);
        // The server admin's: all of them. Anyone else's: those it is or was in, and those it still
        // manages from an earlier time as the server admin (to hand them over).
        let group_ids: Vec<String> = {
            let mut statement = connection
                .prepare(
                    "SELECT chat.group_id FROM groups AS chat
                     WHERE ?2 OR chat.admin_account_id = ?1
                        OR EXISTS (SELECT 1 FROM group_members AS member
                                   WHERE member.group_id = chat.group_id AND member.account_id = ?1)
                     ORDER BY chat.created_at, chat.group_id",
                )
                .map_err(storage_error)?;
            statement
                .query_map(params![signed.account_id, manager], |row| row.get(0))
                .map_err(storage_error)?
                .collect::<Result<_, _>>()
                .map_err(storage_error)?
        };
        let mut groups = Vec::with_capacity(group_ids.len());
        let mut hand_over = Vec::new();
        for group_id in group_ids {
            let Some(group) = group_on(&connection, &group_id)? else {
                continue;
            };
            if let Some(sight) = self.sight_on(&connection, &group, &signed.account_id)? {
                groups.push(view_on(&connection, &group, &signed.account_id, sight)?);
            }
            if admin.is_some() && !manager && group.admin_account_id == signed.account_id {
                hand_over.push(group.group_id);
            }
        }
        Ok(GroupsResponse {
            revision: groups_revision_on(&connection, &signed.account_id)?,
            admin: admin.map(group_account),
            manager,
            groups,
            hand_over,
        })
    }

    /// The account's groups revision, 0 before its first change.
    pub fn groups_revision(&self, account_id: &str) -> Result<i64, BrokerError> {
        groups_revision_on(&self.connection(), account_id)
    }

    /// `GET /v1/groups/{group_id}`.
    pub fn group(&self, signed: &SignedRequest, group_id: &str) -> Result<GroupView, BrokerError> {
        let connection = self.connection();
        ensure_active_device(&connection, &signed.account_id, &signed.device_id)?;
        let (group, sight) = self.visible_group_on(&connection, group_id, &signed.account_id)?;
        view_on(&connection, &group, &signed.account_id, sight)
    }

    /// `GET /v1/groups/{group_id}/revisions`: every revision and leave statement the account may
    /// see, oldest first, each with the `after_sequence` it was accepted at.
    pub fn group_revisions(
        &self,
        signed: &SignedRequest,
        group_id: &str,
    ) -> Result<GroupRevisionsResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_device(&connection, &signed.account_id, &signed.device_id)?;
        let (group, sight) = self.visible_group_on(&connection, group_id, &signed.account_id)?;
        let revisions = {
            let mut statement = connection
                .prepare(
                    "SELECT document_json, after_sequence FROM group_revisions
                     WHERE group_id = ?1 AND revision <= ?2 ORDER BY revision",
                )
                .map_err(storage_error)?;
            statement
                .query_map(params![group.group_id, sight.revision], |row| {
                    Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
                })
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
                .collect::<Result<Vec<_>, BrokerError>>()?
        };
        let leaves = {
            let mut statement = connection
                .prepare(
                    "SELECT statement_json, after_sequence FROM group_leaves
                     WHERE group_id = ?1 AND revision <= ?2 ORDER BY after_sequence, accepted_at, account_id",
                )
                .map_err(storage_error)?;
            statement
                .query_map(params![group.group_id, sight.leaves_until()], |row| {
                    Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
                })
                .map_err(storage_error)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(storage_error)?
                .into_iter()
                .map(|(json, after_sequence)| {
                    Ok(GroupLeaveEntry {
                        statement: parse_stored(&json)?,
                        after_sequence,
                    })
                })
                .collect::<Result<Vec<_>, BrokerError>>()?
        };
        Ok(GroupRevisionsResponse { revisions, leaves })
    }

    /// `PUT /v1/groups/{group_id}`: the server admin's next revision of a group, the first one
    /// making it. Answers the group as the admin now sees it, and whose groups changed.
    pub fn put_group(
        &self,
        signed: &SignedRequest,
        group_id: &str,
        request: GroupPutRequest,
    ) -> Result<(GroupView, GroupsChanged), BrokerError> {
        let document = request.document;
        check_document_shape(group_id, &document)?;
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_device(&transaction, &signed.account_id, &signed.device_id)?;
        let server_admin = self.admin_on(&transaction)?;
        let current = group_on(&transaction, group_id)?;
        // docs/protocol.md "Handing over to a new admin": the group's admin, no longer the server
        // admin, signs the revision that names the server admin.
        let hand_over = match (&server_admin, &current) {
            (Some(admin), Some(current)) => {
                admin.account_id != signed.account_id && current.admin_account_id == signed.account_id
            }
            _ => false,
        };
        if !hand_over
            && server_admin.as_ref().is_none_or(|admin| admin.account_id != signed.account_id)
            && let Some(current) = &current
            && let Some(view) = handed_over_before_on(&transaction, current, &document, &signed.account_id)?
        {
            // The previous admin's hand-over again (a retry), answered as it was.
            return Ok((view, Vec::new()));
        }
        let signer_key = if hand_over {
            let admin = server_admin.as_ref().expect("a hand-over has a server admin");
            if document.admin_account_id != admin.account_id {
                return Err(BrokerError::Forbidden(
                    "the group's admin_account_id must be the server admin".to_string(),
                ));
            }
            if !request.readd.is_empty() {
                return Err(BrokerError::InvalidInput(HAND_OVER_CHANGES_ONLY_THE_ADMIN.to_string()));
            }
            account_on(&transaction, &signed.account_id)?.signing_public_key
        } else {
            let admin = server_admin
                .as_ref()
                .filter(|admin| admin.account_id == signed.account_id)
                .ok_or_else(|| BrokerError::Forbidden(ONLY_THE_ADMIN.to_string()))?;
            if document.admin_account_id != admin.account_id {
                return Err(BrokerError::Forbidden(
                    "the group's admin_account_id must be the server admin".to_string(),
                ));
            }
            if current
                .as_ref()
                .is_some_and(|current| current.admin_account_id != admin.account_id)
            {
                return Err(BrokerError::Forbidden(
                    "another admin manages this group".to_string(),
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
        let readd: BTreeSet<&str> = request.readd.iter().map(String::as_str).collect();
        let listed_before: BTreeSet<String> = match &current {
            None if document.revision != 1 => return Err(BrokerError::GroupNotFound),
            None => BTreeSet::new(),
            Some(current) => {
                if document.revision <= current.revision {
                    // The same revision again (a retry) is answered as it was; anything else lost
                    // the race.
                    let (stored, _) = revision_on(&transaction, group_id, document.revision)?;
                    if stored == document {
                        let sight = Sight { revision: current.revision, former: false };
                        let view = view_on(&transaction, current, &signed.account_id, sight)?;
                        return Ok((view, Vec::new()));
                    }
                    return Err(BrokerError::GroupConflict(
                        if document.revision == 1 { "group exists" } else { REVISION_CONFLICT }
                            .to_string(),
                    ));
                }
                let (latest, _) = revision_on(&transaction, group_id, current.revision)?;
                let previous = sha256_hex(canonical_group_document(&latest).as_bytes());
                if document.revision != current.revision + 1 || document.previous != previous {
                    return Err(BrokerError::GroupConflict(REVISION_CONFLICT.to_string()));
                }
                if hand_over && !hands_over(&document, &latest) {
                    return Err(BrokerError::InvalidInput(HAND_OVER_CHANGES_ONLY_THE_ADMIN.to_string()));
                }
                // An account that left against the current revision comes back only when the
                // admin names it: a stale client must not undo a leave it has not seen.
                for account_id in left_against_on(&transaction, group_id, current.revision)? {
                    let listed = document.members.contains(&account_id)
                        || document.bot_account_id.as_deref() == Some(account_id.as_str());
                    if listed && !readd.contains(account_id.as_str()) {
                        return Err(BrokerError::GroupConflict(
                            "member left; list it in readd to add back".to_string(),
                        ));
                    }
                }
                listed_on(&transaction, group_id)?
            }
        };
        for member in &document.members {
            if account_on(&transaction, member)?.kind != "person" {
                return Err(BrokerError::InvalidInput(
                    "bots go in bot_account_id".to_string(),
                ));
            }
        }
        if let Some(bot) = &document.bot_account_id
            && !self.is_group_bot_on(&transaction, bot)?
        {
            return Err(BrokerError::InvalidInput(
                "only the group bot can join groups".to_string(),
            ));
        }

        let now = crate::clock::unix_millis();
        let after_sequence = max_sequence_on(&transaction)?;
        transaction
            .execute(
                "INSERT INTO groups (group_id, admin_account_id, revision, title, archived,
                     bot_account_id, created_at, updated_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7)
                 ON CONFLICT (group_id) DO UPDATE SET admin_account_id = excluded.admin_account_id,
                     revision = excluded.revision, title = excluded.title, archived = excluded.archived,
                     bot_account_id = excluded.bot_account_id, updated_at = excluded.updated_at",
                params![
                    group_id,
                    document.admin_account_id,
                    document.revision,
                    document.title,
                    document.archived,
                    document.bot_account_id,
                    now,
                ],
            )
            .map_err(storage_error)?;
        transaction
            .execute(
                "INSERT INTO group_revisions (group_id, revision, document_json, accepted_at, after_sequence)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                params![
                    group_id,
                    document.revision,
                    serde_json::to_string(&document)
                        .map_err(|error| BrokerError::Storage(error.to_string()))?,
                    now,
                    after_sequence,
                ],
            )
            .map_err(storage_error)?;
        let listed_now: BTreeMap<&str, bool> = document
            .members
            .iter()
            .map(|member| (member.as_str(), false))
            .chain(document.bot_account_id.iter().map(|bot| (bot.as_str(), true)))
            .collect();
        for account_id in listed_before
            .iter()
            .filter(|account_id| !listed_now.contains_key(account_id.as_str()))
        {
            transaction
                .execute(
                    "UPDATE group_members SET removed_revision = ?3
                     WHERE group_id = ?1 AND account_id = ?2",
                    params![group_id, account_id, document.revision],
                )
                .map_err(storage_error)?;
        }
        for (account_id, is_bot) in &listed_now {
            transaction
                .execute(
                    "INSERT INTO group_members (group_id, account_id, is_bot, removed_revision)
                     VALUES (?1, ?2, ?3, NULL)
                     ON CONFLICT (group_id, account_id) DO UPDATE SET is_bot = excluded.is_bot,
                         removed_revision = NULL",
                    params![group_id, account_id, is_bot],
                )
                .map_err(storage_error)?;
        }
        let mut affected = listed_before;
        affected.extend(listed_now.keys().map(|account_id| account_id.to_string()));
        affected.insert(server_admin_id);
        // The previous admin, who handed it over, hears of it too.
        affected.insert(signed.account_id.clone());
        let changed = bump_on(&transaction, &affected)?;
        let group = group_on(&transaction, group_id)?.ok_or(BrokerError::GroupNotFound)?;
        let sight = Sight { revision: group.revision, former: false };
        let view = view_on(&transaction, &group, &signed.account_id, sight)?;
        transaction.commit().map_err(storage_error)?;
        Ok((view, changed))
    }

    /// `POST /v1/groups/{group_id}/leave`: a member's own signed statement that it left. From then
    /// on it is not among the group's members, until a later revision names it again.
    pub fn leave_group(
        &self,
        signed: &SignedRequest,
        group_id: &str,
        request: GroupLeaveRequest,
    ) -> Result<(GroupView, GroupsChanged), BrokerError> {
        let statement = request.statement;
        if statement.group_id != group_id {
            return Err(BrokerError::InvalidInput(
                "the statement's group_id must be the route's".to_string(),
            ));
        }
        if statement.account_id != signed.account_id {
            return Err(BrokerError::InvalidInput(
                "a member signs its own leave statement".to_string(),
            ));
        }
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_device(&transaction, &signed.account_id, &signed.device_id)?;
        let (group, sight) = self.visible_group_on(&transaction, group_id, &signed.account_id)?;
        if group.admin_account_id == signed.account_id {
            return Err(BrokerError::InvalidInput(
                "the admin leaves with a revision without itself".to_string(),
            ));
        }
        let signer = account_on(&transaction, &signed.account_id)?;
        verify_ed25519(
            &signer.signing_public_key,
            canonical_group_leave(&statement).as_bytes(),
            &statement.signature,
        )?;
        if statement.revision != group.revision {
            return Err(BrokerError::GroupConflict(REVISION_CONFLICT.to_string()));
        }
        let left = left_against_on(&transaction, group_id, group.revision)?;
        if left.contains(&signed.account_id) {
            // Left already: answered as it was.
            let view = view_on(&transaction, &group, &signed.account_id, sight)?;
            return Ok((view, Vec::new()));
        }
        let mut affected: BTreeSet<String> = participants_on(&transaction, group_id)?
            .into_keys()
            .collect();
        if !affected.contains(&signed.account_id) {
            return Err(BrokerError::Forbidden(
                "only members can leave this group".to_string(),
            ));
        }
        let now = crate::clock::unix_millis();
        transaction
            .execute(
                "INSERT INTO group_leaves (group_id, account_id, revision, statement_json, accepted_at, after_sequence)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![
                    group_id,
                    signed.account_id,
                    statement.revision,
                    serde_json::to_string(&statement)
                        .map_err(|error| BrokerError::Storage(error.to_string()))?,
                    now,
                    max_sequence_on(&transaction)?,
                ],
            )
            .map_err(storage_error)?;
        affected.insert(group.admin_account_id.clone());
        if let Some(admin) = self.admin_on(&transaction)? {
            affected.insert(admin.account_id);
        }
        let changed = bump_on(&transaction, &affected)?;
        let view = view_on(&transaction, &group, &signed.account_id, sight)?;
        transaction.commit().map_err(storage_error)?;
        Ok((view, changed))
    }

    /// `POST /v1/groups/{group_id}/messages`: the copies of one message, as We takes them. A copy
    /// for an account outside the group or a frozen member is refused, not stored; a person in the
    /// group without a copy is named in `missing_account_ids`, the bot never (it gets only what
    /// is addressed to it).
    pub fn send_group(
        &self,
        signed: &SignedRequest,
        group_id: &str,
        request: WeSendRequest,
    ) -> Result<(WeSendResponse, Vec<WeDelivery>), BrokerError> {
        let recipients = super::we::check_copies(signed, &request.copies, "a group")?;
        let signing_key = self.verify_copies_unlocked(signed, &request.copies, group_id, |connection| {
            self.ensure_writer_on(connection, group_id, &signed.account_id, Writing::Send)
        })?;
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_device(&transaction, &signed.account_id, &signed.device_id)?;
        super::we::ensure_signing_key_on(&transaction, &signed.account_id, &signing_key)?;
        self.ensure_writer_on(&transaction, group_id, &signed.account_id, Writing::Send)?;
        let members = members_on(&transaction, group_id)?;
        let (mut response, deliveries) = self.store_copies_on(
            &transaction,
            request.copies,
            group_id,
            &members,
            NOT_A_MEMBER,
        )?;
        transaction.commit().map_err(storage_error)?;
        response.missing_account_ids = members
            .iter()
            .filter(|(account_id, member)| {
                !member.bot && !member.frozen && !recipients.contains(*account_id)
            })
            .map(|(account_id, _)| account_id.clone())
            .collect();
        Ok((response, deliveries))
    }

    /// The account may write to the group (`Writing::Send`) or act on its messages
    /// (`Writing::Member`): `404` if it never was in the group, else `403` if it is not now, or
    /// (for sending) the group is archived.
    pub(super) fn ensure_writer_on(
        &self,
        connection: &Connection,
        group_id: &str,
        account_id: &str,
        writing: Writing,
    ) -> Result<(), BrokerError> {
        let (group, _) = self.visible_group_on(connection, group_id, account_id)?;
        if !is_participant_on(connection, group_id, account_id)? {
            return Err(BrokerError::Forbidden(
                "only members can write to this group".to_string(),
            ));
        }
        if writing == Writing::Send && group.archived {
            return Err(BrokerError::Forbidden("group is archived".to_string()));
        }
        Ok(())
    }

    /// The group, if the account may see it, and how much of it.
    fn visible_group_on(
        &self,
        connection: &Connection,
        group_id: &str,
        account_id: &str,
    ) -> Result<(GroupRow, Sight), BrokerError> {
        let group = group_on(connection, group_id)?.ok_or(BrokerError::GroupNotFound)?;
        let sight = self
            .sight_on(connection, &group, account_id)?
            .ok_or(BrokerError::GroupNotFound)?;
        Ok((group, sight))
    }

    /// How much of the group the account sees; nothing for an account the group never listed,
    /// unless it is the server admin.
    fn sight_on(
        &self,
        connection: &Connection,
        group: &GroupRow,
        account_id: &str,
    ) -> Result<Option<Sight>, BrokerError> {
        let latest = Sight { revision: group.revision, former: false };
        // The server admin, and the group's own admin (an earlier server admin who has not handed
        // it over yet).
        if group.admin_account_id == account_id
            || self
                .admin_on(connection)?
                .is_some_and(|admin| admin.account_id == account_id)
        {
            return Ok(Some(latest));
        }
        let removed: Option<Option<i64>> = connection
            .query_row(
                "SELECT removed_revision FROM group_members WHERE group_id = ?1 AND account_id = ?2",
                params![group.group_id, account_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(storage_error)?;
        Ok(removed.map(|removed| match removed {
            Some(revision) => Sight { revision, former: true },
            None => latest,
        }))
    }

    fn is_group_bot_on(&self, connection: &Connection, account_id: &str) -> Result<bool, BrokerError> {
        if self.group_bot_account_id.as_deref() != Some(account_id) {
            return Ok(false);
        }
        match account_on(connection, account_id) {
            Ok(account) => Ok(is_e2e_bot(&account)),
            Err(BrokerError::AccountNotFound) => Ok(false),
            Err(error) => Err(error),
        }
    }
}

impl Broker {
    /// docs/protocol.md "Handing over to a new admin": what earlier server admins have not handed
    /// over yet — groups whose latest revision another admin signed, and We's latest signed list
    /// likewise. Empty without a server admin.
    pub fn pending_hand_overs(&self) -> Result<ServerAdminHandOver, BrokerError> {
        let connection = self.connection();
        let Some(admin) = self.admin_on(&connection)? else {
            return Ok(ServerAdminHandOver::default());
        };
        let rows: Vec<(String, String, i64, String)> = {
            let mut statement = connection
                .prepare(
                    "SELECT group_id, title, revision, admin_account_id FROM groups
                     WHERE admin_account_id <> ?1 ORDER BY created_at, group_id",
                )
                .map_err(storage_error)?;
            statement
                .query_map([&admin.account_id], |row| {
                    Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
                })
                .map_err(storage_error)?
                .collect::<Result<_, _>>()
                .map_err(storage_error)?
        };
        let mut groups = Vec::with_capacity(rows.len());
        for (group_id, title, revision, previous_admin) in rows {
            groups.push(pending_chat_on(&connection, group_id, title, revision, previous_admin)?);
        }
        let we = match super::we::latest_document_on(&connection)? {
            Some((document, _)) if document.admin_account_id != admin.account_id => Some(pending_chat_on(
                &connection,
                document.group_id,
                document.title,
                document.revision,
                document.admin_account_id,
            )?),
            _ => None,
        };
        Ok(ServerAdminHandOver { we, groups })
    }

    /// At start-up, after `TAO_ADMIN_ACCOUNT_ID` changed: the previous admins whose groups or We
    /// wait for their hand-over, and the server admin, read their groups again.
    pub fn note_pending_hand_overs(&self) -> Result<GroupsChanged, BrokerError> {
        let pending = self.pending_hand_overs()?;
        let mut affected: BTreeSet<String> = pending
            .groups
            .iter()
            .chain(pending.we.iter())
            .filter(|chat| !chat.admin_deleted)
            .map(|chat| chat.admin_account_id.clone())
            .collect();
        if affected.is_empty() {
            return Ok(Vec::new());
        }
        let connection = self.connection();
        if let Some(admin) = self.admin_on(&connection)? {
            affected.insert(admin.account_id);
        }
        bump_on(&connection, &affected)
    }
}

fn pending_chat_on(
    connection: &Connection,
    chat_id: String,
    title: String,
    revision: i64,
    admin_account_id: String,
) -> Result<ServerAdminPendingChat, BrokerError> {
    let (admin_display_name, admin_deleted) = match account_on(connection, &admin_account_id) {
        Ok(account) => (account.display_name, false),
        Err(BrokerError::AccountNotFound) => (None, true),
        Err(error) => return Err(error),
    };
    Ok(ServerAdminPendingChat {
        chat_id,
        title,
        revision,
        admin_account_id,
        admin_display_name,
        admin_deleted,
    })
}

/// Whether `document` hands `previous` over to a new admin (docs/protocol.md "Handing over to a
/// new admin"): the next revision, chained to `previous`, naming another admin, with the same
/// title, archive and bot (or the bot dropped) and none but `previous`'s people.
pub(super) fn hands_over(document: &GroupDocument, previous: &GroupDocument) -> bool {
    document.group_id == previous.group_id
        && document.admin_account_id != previous.admin_account_id
        && document.revision == previous.revision + 1
        && document.previous == sha256_hex(canonical_group_document(previous).as_bytes())
        && document.title == previous.title
        && document.archived == previous.archived
        && (document.bot_account_id.is_none() || document.bot_account_id == previous.bot_account_id)
        && document
            .members
            .iter()
            .all(|member| previous.members.contains(member))
}

/// The answer to a retried hand-over: `document` is a stored revision the signer handed over (the
/// revision before it is the signer's), answered as the group now stands.
fn handed_over_before_on(
    connection: &Connection,
    current: &GroupRow,
    document: &GroupDocument,
    signer: &str,
) -> Result<Option<GroupView>, BrokerError> {
    if document.revision < 2 || document.revision > current.revision {
        return Ok(None);
    }
    let (stored, _) = revision_on(connection, &current.group_id, document.revision)?;
    let (before, _) = revision_on(connection, &current.group_id, document.revision - 1)?;
    if stored != *document || before.admin_account_id != signer || stored.admin_account_id == signer {
        return Ok(None);
    }
    let sight = Sight { revision: current.revision, former: false };
    view_on(connection, current, signer, sight).map(Some)
}

/// Whether the account is or was in the group: a current or former member reads and marks its
/// chat (docs/protocol.md "Read State").
pub(super) fn was_member_on(
    connection: &Connection,
    group_id: &str,
    account_id: &str,
) -> Result<bool, BrokerError> {
    connection
        .query_row(
            "SELECT 1 FROM group_members WHERE group_id = ?1 AND account_id = ?2",
            params![group_id, account_id],
            |_| Ok(()),
        )
        .optional()
        .map(|found| found.is_some())
        .map_err(storage_error)
}

/// Every live group each person is in now, for the Server Admin snapshot: `(account id, group)`.
pub(super) fn chats_by_member_on(
    connection: &Connection,
) -> Result<Vec<(String, crate::protocol::ServerAdminGroupChat)>, BrokerError> {
    connection
        .prepare(
            "SELECT member.account_id, chat.group_id, chat.title
             FROM group_participants AS member JOIN groups AS chat ON chat.group_id = member.group_id
             WHERE member.is_bot = 0 AND chat.archived = 0
             ORDER BY member.account_id, lower(chat.title), chat.group_id",
        )
        .map_err(storage_error)?
        .query_map([], |row| {
            Ok((
                row.get(0)?,
                crate::protocol::ServerAdminGroupChat { chat_id: row.get(1)?, title: row.get(2)? },
            ))
        })
        .map_err(storage_error)?
        .collect::<Result<_, _>>()
        .map_err(storage_error)
}

/// The account's groups revision, 0 before its first change.
pub(super) fn groups_revision_on(connection: &Connection, account_id: &str) -> Result<i64, BrokerError> {
    connection
        .query_row(
            "SELECT COALESCE((SELECT revision FROM account_group_state WHERE account_id = ?1), 0)",
            [account_id],
            |row| row.get(0),
        )
        .map_err(storage_error)
}

/// docs/protocol.md "Groups", deleted accounts: the account leaves every group's members at once.
/// Everyone in its groups and the server admin learn of it through their groups revision; the
/// documents keep naming it until the admin's client issues revisions without it.
pub(super) fn account_deleted_on(
    connection: &Connection,
    account_id: &str,
    server_admin: Option<&str>,
) -> Result<(), BrokerError> {
    let mut affected: BTreeSet<String> = {
        let mut statement = connection
            .prepare(
                "SELECT DISTINCT other.account_id FROM group_participants AS own
                 JOIN group_participants AS other ON other.group_id = own.group_id
                 WHERE own.account_id = ?1 AND other.account_id <> ?1",
            )
            .map_err(storage_error)?;
        statement
            .query_map([account_id], |row| row.get(0))
            .map_err(storage_error)?
            .collect::<Result<_, _>>()
            .map_err(storage_error)?
    };
    if affected.is_empty() {
        return Ok(());
    }
    if let Some(admin) = server_admin.filter(|admin| *admin != account_id) {
        affected.insert(admin.to_string());
    }
    bump_on(connection, &affected)?;
    Ok(())
}

/// A group copy may go to these accounts: the group's members now, people and the bot.
fn members_on(
    connection: &Connection,
    group_id: &str,
) -> Result<BTreeMap<String, ChatMember>, BrokerError> {
    let mut statement = connection
        .prepare(
            "SELECT participant.account_id, participant.is_bot, account.frozen_at IS NOT NULL
             FROM group_participants AS participant
             JOIN accounts AS account ON account.account_id = participant.account_id
             WHERE participant.group_id = ?1",
        )
        .map_err(storage_error)?;
    statement
        .query_map([group_id], |row| {
            Ok((
                row.get::<_, String>(0)?,
                ChatMember {
                    bot: row.get(1)?,
                    frozen: row.get(2)?,
                },
            ))
        })
        .map_err(storage_error)?
        .collect::<Result<_, _>>()
        .map_err(storage_error)
}

/// The group's members now, by account, `true` for the bot.
fn participants_on(
    connection: &Connection,
    group_id: &str,
) -> Result<BTreeMap<String, bool>, BrokerError> {
    let mut statement = connection
        .prepare("SELECT account_id, is_bot FROM group_participants WHERE group_id = ?1")
        .map_err(storage_error)?;
    statement
        .query_map([group_id], |row| Ok((row.get(0)?, row.get(1)?)))
        .map_err(storage_error)?
        .collect::<Result<_, _>>()
        .map_err(storage_error)
}

pub(super) fn is_participant_on(
    connection: &Connection,
    group_id: &str,
    account_id: &str,
) -> Result<bool, BrokerError> {
    connection
        .query_row(
            "SELECT 1 FROM group_participants WHERE group_id = ?1 AND account_id = ?2",
            params![group_id, account_id],
            |_| Ok(()),
        )
        .optional()
        .map(|found| found.is_some())
        .map_err(storage_error)
}

/// Everyone the latest revision lists, deleted accounts and leavers included.
fn listed_on(connection: &Connection, group_id: &str) -> Result<BTreeSet<String>, BrokerError> {
    let mut statement = connection
        .prepare(
            "SELECT account_id FROM group_members WHERE group_id = ?1 AND removed_revision IS NULL",
        )
        .map_err(storage_error)?;
    statement
        .query_map([group_id], |row| row.get(0))
        .map_err(storage_error)?
        .collect::<Result<_, _>>()
        .map_err(storage_error)
}

/// The accounts with a leave statement against `revision`.
fn left_against_on(
    connection: &Connection,
    group_id: &str,
    revision: i64,
) -> Result<BTreeSet<String>, BrokerError> {
    let mut statement = connection
        .prepare("SELECT account_id FROM group_leaves WHERE group_id = ?1 AND revision = ?2")
        .map_err(storage_error)?;
    statement
        .query_map(params![group_id, revision], |row| row.get(0))
        .map_err(storage_error)?
        .collect::<Result<_, _>>()
        .map_err(storage_error)
}

fn group_on(connection: &Connection, group_id: &str) -> Result<Option<GroupRow>, BrokerError> {
    connection
        .query_row(
            "SELECT group_id, admin_account_id, revision, archived FROM groups WHERE group_id = ?1",
            [group_id],
            |row| {
                Ok(GroupRow {
                    group_id: row.get(0)?,
                    admin_account_id: row.get(1)?,
                    revision: row.get(2)?,
                    archived: row.get(3)?,
                })
            },
        )
        .optional()
        .map_err(storage_error)
}

/// A stored revision and the `after_sequence` it was accepted at.
fn revision_on(
    connection: &Connection,
    group_id: &str,
    revision: i64,
) -> Result<(GroupDocument, i64), BrokerError> {
    let (json, after_sequence): (String, i64) = connection
        .query_row(
            "SELECT document_json, after_sequence FROM group_revisions WHERE group_id = ?1 AND revision = ?2",
            params![group_id, revision],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(storage_error)?
        .ok_or(BrokerError::GroupNotFound)?;
    Ok((parse_stored(&json)?, after_sequence))
}

fn view_on(
    connection: &Connection,
    group: &GroupRow,
    account_id: &str,
    sight: Sight,
) -> Result<GroupView, BrokerError> {
    let (document, after_sequence) = revision_on(connection, &group.group_id, sight.revision)?;
    let leaves = {
        let mut statement = connection
            .prepare(
                "SELECT statement_json FROM group_leaves
                 WHERE group_id = ?1 AND revision = ?2 AND revision <= ?3
                 ORDER BY after_sequence, accepted_at, account_id",
            )
            .map_err(storage_error)?;
        statement
            .query_map(params![group.group_id, sight.revision, sight.leaves_until()], |row| {
                row.get::<_, String>(0)
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?
            .iter()
            .map(|json| parse_stored(json))
            .collect::<Result<Vec<GroupLeaveStatement>, _>>()?
    };
    // Whoever the document names, once each, with keys: members in its order, the bot, the
    // admin. A deleted account has no keys left and is not listed.
    let mut seen = BTreeSet::new();
    let mut members = Vec::new();
    for named in document
        .members
        .iter()
        .chain(document.bot_account_id.iter())
        .chain(std::iter::once(&document.admin_account_id))
    {
        if !seen.insert(named.as_str()) {
            continue;
        }
        match account_on(connection, named) {
            Ok(account) => members.push(group_account(account)),
            Err(BrokerError::AccountNotFound) => {}
            Err(error) => return Err(error),
        }
    }
    Ok(GroupView {
        group_id: group.group_id.clone(),
        member: is_participant_on(connection, &group.group_id, account_id)?,
        archived: document.archived,
        document,
        leaves,
        members,
        after_sequence,
    })
}

/// Takes the groups revision of each existing account one up, and answers the new ones.
pub(super) fn bump_on(
    connection: &Connection,
    accounts: &BTreeSet<String>,
) -> Result<GroupsChanged, BrokerError> {
    let mut changed = Vec::new();
    for account_id in accounts {
        let revision: Option<i64> = connection
            .query_row(
                "INSERT INTO account_group_state (account_id, revision)
                 SELECT ?1, 1 WHERE EXISTS (SELECT 1 FROM accounts WHERE account_id = ?1)
                 ON CONFLICT (account_id) DO UPDATE SET revision = revision + 1
                 RETURNING revision",
                [account_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(storage_error)?;
        if let Some(revision) = revision {
            changed.push((account_id.clone(), revision));
        }
    }
    Ok(changed)
}

pub(super) fn max_sequence_on(connection: &Connection) -> Result<i64, BrokerError> {
    connection
        .query_row(
            "SELECT COALESCE(MAX(server_sequence), 0) FROM encrypted_messages",
            [],
            |row| row.get(0),
        )
        .map_err(storage_error)
}

pub(super) fn parse_stored<T: serde::de::DeserializeOwned>(json: &str) -> Result<T, BrokerError> {
    serde_json::from_str(json).map_err(|error| BrokerError::Storage(format!("stored group: {error}")))
}

fn is_e2e_bot(account: &Account) -> bool {
    account.kind == "bot" && account.trust != "server"
}

pub(super) fn group_account(account: Account) -> GroupAccount {
    GroupAccount {
        account_id: account.account_id,
        display_name: account.display_name,
        kind: account.kind,
        signing_public_key: account.signing_public_key,
        encryption_public_key: account.encryption_public_key,
        key_bundle: account.key_bundle,
        frozen: account.frozen_at.is_some(),
    }
}

/// What a document must look like before its signature is checked: its route's id, a revision
/// chain that starts at 1, a title, sorted members, a bot apart from them.
fn check_document_shape(group_id: &str, document: &GroupDocument) -> Result<(), BrokerError> {
    if !is_group_id(group_id) {
        return Err(BrokerError::InvalidInput(
            "a group id is grp_ and 22 base62 characters".to_string(),
        ));
    }
    if document.group_id != group_id {
        return Err(BrokerError::InvalidInput(
            "the document's group_id must be the route's".to_string(),
        ));
    }
    check_document_body(document, false)
}

/// The rules every document shares, a group's and We's (docs/protocol.md "We's signed member
/// list"): a revision chain that starts at 1, a title, sorted members, a bot apart from them. Only
/// a group that is not archived must list somebody; We may list nobody.
pub(super) fn check_document_body(document: &GroupDocument, we: bool) -> Result<(), BrokerError> {
    let invalid = |message: &str| Err(BrokerError::InvalidInput(message.to_string()));
    if document.revision < 1 {
        return invalid("revision starts at 1");
    }
    if (document.revision == 1) != document.previous.is_empty() {
        return invalid("previous is empty for revision 1 only");
    }
    if !document.previous.is_empty()
        && (document.previous.len() != 64
            || !document
                .previous
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)))
    {
        return invalid("previous is the SHA-256 of the previous revision's canon, lowercase hex");
    }
    let title = document.title.trim();
    if title.is_empty()
        || title.chars().count() > GROUP_TITLE_MAX_CHARS
        || document.title.chars().any(char::is_control)
    {
        return invalid("title must be 1-120 characters, without control characters or line breaks");
    }
    let is_account_id = |value: &str| {
        !value.is_empty() && value.len() <= 200 && value.bytes().all(|byte| byte.is_ascii_alphanumeric())
    };
    if !document.members.iter().all(|member| is_account_id(member)) {
        return invalid("members are account ids");
    }
    if !document.members.windows(2).all(|pair| pair[0] < pair[1]) {
        return invalid("members must be sorted by bytes, without repeats");
    }
    if !we && !document.archived && document.members.is_empty() {
        return invalid("a group that is not archived has members");
    }
    if !is_account_id(&document.admin_account_id) {
        return invalid("admin_account_id is an account id");
    }
    if let Some(bot) = &document.bot_account_id
        && (!is_account_id(bot) || document.members.contains(bot))
    {
        return invalid("bots go in bot_account_id");
    }
    if document.issued_at <= 0 {
        return invalid("issued_at is in milliseconds");
    }
    Ok(())
}
