use super::{
    Broker, BrokerError, bot_record_on, ensure_account_exists, ensure_active_device,
    has_accepted_subscription, queries, storage_error, we,
};
use crate::crypto::sha256_hex;
use crate::protocol::{
    FILES_REPORT_LIST_MAX, FileUploadRequest, FileUploadResponse, FilesReport, FilesReportFile,
    SignedRequest, WE_CHAT_ID, is_group_id,
};
use std::collections::HashSet;
use ring::rand::{SecureRandom, SystemRandom};
use rusqlite::{OptionalExtension, params};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

const MAX_FILE_BYTES: usize = 64 * 1024 * 1024;

pub(super) fn vault_id_from_env() -> Option<String> {
    std::env::var("TAO_FILE_VAULT_ACCOUNT_ID")
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
}
pub(super) fn vault_label_from_env() -> String {
    std::env::var("TAO_FILE_VAULT_LABEL")
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "server".into())
}
/// The account's switch as it counts: an `outer` account has no file vault, whatever it stored
/// before it became one (docs/protocol.md "Account circles").
pub(super) fn vault_enabled_on(
    connection: &rusqlite::Connection,
    account_id: &str,
) -> Result<bool, BrokerError> {
    Ok(connection
        .query_row(
            queries::FILE_VAULT_ENABLED,
            [account_id],
            |r| r.get::<_, bool>(0),
        )
        .optional()
        .map_err(storage_error)?
        .unwrap_or(false))
}

fn positive_env(name: &str, default: u64) -> u64 {
    std::env::var(name)
        .ok()
        .and_then(|v| v.trim().parse().ok())
        .filter(|v| *v > 0)
        .unwrap_or(default)
}
pub(super) fn max_bytes_from_env() -> usize {
    positive_env("TAO_FILE_MAX_BYTES", MAX_FILE_BYTES as u64).min(MAX_FILE_BYTES as u64) as usize
}
/// TAO_FILE_OWNER_QUOTA_BYTES; unset or `0` is no quota (schema 27; it was 2 GiB).
pub(super) fn quota_from_env() -> u64 {
    positive_env("TAO_FILE_OWNER_QUOTA_BYTES", 0)
}
/// At most this many `file_ids` on one envelope (docs/protocol.md "Messages").
pub(super) const FILE_IDS_MAX: usize = 32;
/// A tracked file nobody points at is reported once it is this old: its message may still be on
/// the way (docs/protocol.md "Orphan files").
const ORPHAN_MIN_AGE_MS: i64 = 24 * 60 * 60 * 1000;

/// Every `.enc` blob under `root` with its size; uploads still being written (`*.tmp`) and anything
/// else are skipped.
fn collect_blobs(root: &Path, found: &mut Vec<(PathBuf, u64)>) {
    let Ok(entries) = std::fs::read_dir(root) else {
        return;
    };
    for entry in entries.flatten() {
        let Ok(kind) = entry.file_type() else {
            continue;
        };
        let path = entry.path();
        if kind.is_dir() {
            collect_blobs(&path, found);
        } else if kind.is_file() && path.extension().is_some_and(|extension| extension == "enc") {
            let size = entry.metadata().map(|metadata| metadata.len()).unwrap_or(0);
            found.push((path, size));
        }
    }
}
/// Removes every `*.tmp` file under `root` and answers how many went.
fn remove_temporary_files(root: &Path) -> usize {
    let Ok(entries) = std::fs::read_dir(root) else {
        return 0;
    };
    let mut removed = 0;
    for entry in entries.flatten() {
        let Ok(kind) = entry.file_type() else {
            continue;
        };
        let path = entry.path();
        if kind.is_dir() {
            removed += remove_temporary_files(&path);
        } else if kind.is_file()
            && path.extension().is_some_and(|extension| extension == "tmp")
            && std::fs::remove_file(&path).is_ok()
        {
            removed += 1;
        }
    }
    removed
}

fn random_id() -> String {
    let mut bytes = [0u8; 16];
    SystemRandom::new().fill(&mut bytes).expect("OS randomness");
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
pub(super) fn file_root(database: Option<&Path>) -> PathBuf {
    std::env::var_os("TAO_FILE_DIRECTORY")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| match database {
            Some(path) => path.parent().unwrap_or(Path::new(".")).join("files"),
            None => std::env::temp_dir().join(format!("tao-files-{}", random_id())),
        })
}
fn io_error(error: std::io::Error) -> BrokerError {
    BrokerError::Storage(error.to_string())
}
/// File ids are exactly 32 lowercase hex digits.
pub(super) fn is_file_id(value: &str) -> bool {
    value.len() == 32
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
/// Raw uploads stream here (`Broker::staging_directory`), under the file root; the orphan scan
/// skips its `*.tmp` files like every upload still being written.
pub(super) const STAGING_DIRECTORY: &str = ".incoming";

/// An encrypted file's bytes as an upload hands them over.
#[derive(Clone, Copy)]
pub enum Ciphertext<'a> {
    /// Held in memory (the JSON route, which decodes base64).
    Bytes(&'a [u8]),
    /// Already written and synced to `path` in `Broker::staging_directory` (a raw upload streamed
    /// there, hashed on the way): stored as a hard link to it. The caller deletes `path` after.
    Staged {
        path: &'a Path,
        size: usize,
        sha256: &'a str,
    },
}

impl Ciphertext<'_> {
    fn size(&self) -> usize {
        match self {
            Self::Bytes(bytes) => bytes.len(),
            Self::Staged { size, .. } => *size,
        }
    }
}

/// A new file only its owner reads (`0600` on Unix); never one that exists.
pub fn create_private(path: &Path) -> Result<std::fs::File, BrokerError> {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path).map_err(io_error)
}

/// Raw uploads a crash left half-written in the staging directory: nobody will finish them.
pub(super) fn clear_staging(root: &Path) {
    let Ok(entries) = std::fs::read_dir(root.join(STAGING_DIRECTORY)) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().is_some_and(|extension| extension == "tmp") {
            let _ = std::fs::remove_file(path);
        }
    }
}

/// After the rows: a blob left behind is unreachable, so a failure is only logged.
pub(super) fn remove_blobs(blobs: &[PathBuf]) {
    for blob in blobs {
        if let Err(error) = std::fs::remove_file(blob)
            && error.kind() != std::io::ErrorKind::NotFound
        {
            eprintln!("could not delete the file {}: {error}", blob.display());
        }
    }
}

impl Broker {
    /// At start-up, before any request: uploads a broker stopped in the middle of left `*.tmp`
    /// files in the file store, which nothing would ever read or remove. Answers how many went.
    pub fn sweep_temporary_files(&self) -> usize {
        let removed = remove_temporary_files(&self.file_root);
        if removed > 0 {
            eprintln!("removed {removed} unfinished upload(s) (*.tmp) from the file store");
        }
        removed
    }

    pub(super) fn configured_vault_on(
        &self,
        connection: &rusqlite::Connection,
    ) -> Result<Option<crate::protocol::FileVaultInfo>, BrokerError> {
        if let Some(id) = &self.file_vault_account_id
            && super::account_exists(connection, id)? {
                return Ok(Some(crate::protocol::FileVaultInfo {
                    account_id: id.clone(),
                    label: self.file_vault_label.clone(),
                }));
            }
        Ok(None)
    }

    pub fn file_vault_info(&self) -> Result<Option<crate::protocol::FileVaultInfo>, BrokerError> {
        self.configured_vault_on(&self.connection())
    }

    pub fn file_vault_switch(
        &self,
        signed: &SignedRequest,
        enabled: Option<bool>,
    ) -> Result<crate::protocol::FileVaultSwitch, BrokerError> {
        let connection = self.connection();
        ensure_active_device(&connection, &signed.account_id, &signed.device_id)?;
        if self.configured_vault_on(&connection)?.is_none() {
            return Err(BrokerError::FileNotFound);
        }
        if enabled == Some(true) && super::invites::is_outer_on(&connection, &signed.account_id)? {
            return Err(BrokerError::Forbidden(
                "outer accounts cannot use the file vault".to_string(),
            ));
        }
        if let Some(enabled) = enabled {
            connection.execute("INSERT INTO account_file_vault_settings (account_id, enabled) VALUES (?1, ?2) ON CONFLICT(account_id) DO UPDATE SET enabled=excluded.enabled", params![signed.account_id, enabled]).map_err(storage_error)?;
        }
        Ok(crate::protocol::FileVaultSwitch {
            enabled: vault_enabled_on(&connection, &signed.account_id)?,
        })
    }

    pub fn add_file_reader(
        &self,
        signed: &SignedRequest,
        file_id: &str,
        account_id: &str,
    ) -> Result<crate::protocol::FileReadersResponse, BrokerError> {
        if !is_file_id(file_id) {
            return Err(BrokerError::FileNotFound);
        }
        let connection = self.connection();
        ensure_active_device(&connection, &signed.account_id, &signed.device_id)?;
        let owned = connection
            .query_row(
                "SELECT 1 FROM encrypted_files WHERE file_id=?1 AND owner_account_id=?2",
                params![file_id, signed.account_id],
                |_| Ok(()),
            )
            .optional()
            .map_err(storage_error)?
            .is_some();
        if !owned {
            return Err(BrokerError::FileNotFound);
        }
        if !self
            .configured_vault_on(&connection)?
            .is_some_and(|v| v.account_id == account_id)
            || !vault_enabled_on(&connection, &signed.account_id)?
        {
            return Err(BrokerError::SubscriptionRequired);
        }
        connection
            .execute(
                "INSERT OR IGNORE INTO encrypted_file_readers VALUES (?1, ?2, ?3)",
                params![file_id, account_id, crate::clock::unix_millis()],
            )
            .map_err(storage_error)?;
        let mut statement = connection.prepare("SELECT account_id FROM encrypted_file_readers WHERE file_id=?1 ORDER BY account_id").map_err(storage_error)?;
        let readers = statement
            .query_map([file_id], |r| r.get(0))
            .map_err(storage_error)?
            .collect::<Result<Vec<String>, _>>()
            .map_err(storage_error)?;
        Ok(crate::protocol::FileReadersResponse {
            file_id: file_id.into(),
            readers,
        })
    }

    pub fn file_body_limit(&self) -> usize {
        self.file_max_bytes.div_ceil(3) * 4 + 4096
    }

    /// Where a file's blob lives: under its owner, in `we` for a We file, `group` for a group's,
    /// `saved` for one the owner keeps for itself, `chat` for one sent to someone else.
    pub(super) fn file_path(
        &self,
        owner: &str,
        recipient: &str,
        chat_id: Option<&str>,
        file_id: &str,
    ) -> PathBuf {
        let folder = match chat_id {
            Some(WE_CHAT_ID) => "we",
            Some(chat_id) if is_group_id(chat_id) => "group",
            _ if owner == recipient => "saved",
            _ => "chat",
        };
        self.file_root
            .join(owner)
            .join(folder)
            .join(format!("{file_id}.enc"))
    }

    pub fn upload_file(
        &self,
        signed: &SignedRequest,
        request: FileUploadRequest,
    ) -> Result<FileUploadResponse, BrokerError> {
        let (recipient, chat_id) = upload_target(&request, true)?;
        let data = self.decode_ciphertext(&request.ciphertext)?;
        self.store_ciphertext(
            &signed.account_id,
            &signed.device_id,
            recipient,
            chat_id,
            Ciphertext::Bytes(&data),
        )
    }

    pub fn upload_bot_file(
        &self,
        account_id: &str,
        request: FileUploadRequest,
    ) -> Result<FileUploadResponse, BrokerError> {
        let (recipient, chat_id) = upload_target(&request, false)?;
        let data = self.decode_ciphertext(&request.ciphertext)?;
        let device_id = bot_record_on(&self.connection(), account_id)?.bot_device_id;
        self.store_ciphertext(account_id, &device_id, recipient, chat_id, Ciphertext::Bytes(&data))
    }

    /// `POST /v1/files/raw/{recipient}`: the body is the ciphertext itself, no JSON or base64.
    /// `recipient` is an account id, `we` for a We file, or a group's id for a group's file.
    pub fn upload_raw_file(
        &self,
        signed: &SignedRequest,
        recipient: &str,
        data: Ciphertext<'_>,
    ) -> Result<FileUploadResponse, BrokerError> {
        let (recipient, chat_id) = match recipient {
            WE_CHAT_ID => (None, Some(WE_CHAT_ID)),
            group if is_group_id(group) => (None, Some(group)),
            account => (Some(account), None),
        };
        self.store_ciphertext(
            &signed.account_id,
            &signed.device_id,
            recipient,
            chat_id,
            data,
        )
    }

    /// `POST /v1/bot-api/files/raw/{recipient}`: a bot's files are for one account, never We or a
    /// group.
    pub fn upload_raw_bot_file(
        &self,
        account_id: &str,
        recipient: &str,
        data: Ciphertext<'_>,
    ) -> Result<FileUploadResponse, BrokerError> {
        if recipient == WE_CHAT_ID || is_group_id(recipient) {
            return Err(BrokerError::InvalidInput(
                "name the file's recipient_account_id".to_string(),
            ));
        }
        let device_id = bot_record_on(&self.connection(), account_id)?.bot_device_id;
        self.store_ciphertext(account_id, &device_id, Some(recipient), None, data)
    }

    /// The raw route's body limit: the ciphertext itself, nothing around it.
    pub fn raw_file_body_limit(&self) -> usize {
        self.file_max_bytes
    }

    /// A smaller TAO_FILE_MAX_BYTES, for the tests of the limit.
    #[cfg(test)]
    pub(crate) fn with_file_max_bytes(mut self, max: usize) -> Self {
        self.file_max_bytes = max;
        self
    }

    /// Where a raw upload's body is streamed while it arrives: inside the file root, so a stored
    /// blob is a hard link to it. Created when missing.
    pub fn staging_directory(&self) -> Result<PathBuf, BrokerError> {
        let directory = self.file_root.join(STAGING_DIRECTORY);
        std::fs::create_dir_all(&directory).map_err(io_error)?;
        Ok(directory)
    }

    fn decode_ciphertext(&self, ciphertext: &str) -> Result<Vec<u8>, BrokerError> {
        if ciphertext.len() > self.file_max_bytes.div_ceil(3) * 4 {
            return Err(BrokerError::FileTooLarge);
        }
        use base64::{
            Engine, alphabet,
            engine::{DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig},
        };
        let decoder = GeneralPurpose::new(
            &alphabet::URL_SAFE,
            GeneralPurposeConfig::new().with_decode_padding_mode(DecodePaddingMode::Indifferent),
        );
        decoder
            .decode(ciphertext)
            .map_err(|_| BrokerError::InvalidInput("invalid ciphertext base64url".into()))
    }

    /// Stores one ciphertext for `recipient`, or for We or a group when `chat_id` names it (such a
    /// file's recipient is its uploader). The bytes are written and synced to a temporary file with the
    /// database unlocked — a 64 MiB fsync must not hold up every other request. Only the checks,
    /// the quota, the atomic publication and the row run under the lock, which still serializes
    /// one owner's concurrent uploads against its quota.
    fn store_ciphertext(
        &self,
        account_id: &str,
        device_id: &str,
        recipient: Option<&str>,
        chat_id: Option<&str>,
        data: Ciphertext<'_>,
    ) -> Result<FileUploadResponse, BrokerError> {
        let size = data.size();
        if size > self.file_max_bytes {
            return Err(BrokerError::FileTooLarge);
        }
        if size < 28 {
            return Err(BrokerError::InvalidInput(
                "encrypted file must contain at least 28 bytes".into(),
            ));
        }
        let recipient_account_id = recipient.unwrap_or(account_id);
        let authorize = |connection: &rusqlite::Connection| {
            ensure_active_device(connection, account_id, device_id)?;
            if let Some(group_id) = chat_id.filter(|chat_id| is_group_id(chat_id)) {
                // docs/protocol.md "Groups": a member uploads, once for the whole group.
                self.ensure_writer_on(connection, group_id, account_id, super::groups::Writing::Send)?;
            } else if chat_id.is_some() {
                if !we::is_member_on(connection, account_id)? {
                    return Err(BrokerError::WeMembershipRequired);
                }
            } else {
                ensure_account_exists(connection, recipient_account_id)?;
                super::blocks::ensure_reachable(connection, recipient_account_id, account_id)?;
                if !has_accepted_subscription(connection, account_id, recipient_account_id)? {
                    return Err(BrokerError::SubscriptionRequired);
                }
            }
            Ok(())
        };
        // Refused uploads never reach the disk; the same checks run again under the lock below.
        authorize(&self.connection())?;
        let result = FileUploadResponse {
            file_id: random_id(),
            sha256: match data {
                Ciphertext::Bytes(bytes) => sha256_hex(bytes),
                Ciphertext::Staged { sha256, .. } => sha256.to_string(),
            },
            size_bytes: size,
            created_at: crate::clock::unix_millis(),
        };
        let path = self.file_path(account_id, recipient_account_id, chat_id, &result.file_id);
        std::fs::create_dir_all(path.parent().unwrap()).map_err(io_error)?;
        // Bytes in memory are written to a temporary file of our own; a staged body already is
        // one, written and synced as it streamed in, and its owner deletes it.
        let temporary = match data {
            Ciphertext::Bytes(_) => path.with_extension(format!("{}.tmp", random_id())),
            Ciphertext::Staged { path, .. } => path.to_path_buf(),
        };
        let stored = (|| -> Result<(), BrokerError> {
            if let Ciphertext::Bytes(bytes) = data {
                let mut file = create_private(&temporary)?;
                file.write_all(bytes).map_err(io_error)?;
                file.sync_all().map_err(io_error)?;
                drop(file);
            }

            let mut connection = self.connection();
            authorize(&connection)?;
            let transaction = connection.transaction().map_err(storage_error)?;
            let used: u64 = transaction
                .query_row(
                    "SELECT COALESCE(SUM(size_bytes), 0) FROM encrypted_files WHERE owner_account_id = ?1",
                    [account_id],
                    |row| row.get(0),
                )
                .map_err(storage_error)?;
            if self.file_owner_quota_bytes > 0
                && used.saturating_add(size as u64) > self.file_owner_quota_bytes
            {
                return Err(BrokerError::FileQuotaExceeded);
            }
            // Atomic publication of complete content, never overwrite an existing blob.
            std::fs::hard_link(&temporary, &path).map_err(io_error)?;
            let inserted = transaction
                .execute(
                    "INSERT INTO encrypted_files (
                        file_id, owner_account_id, recipient_account_id, sha256, size_bytes,
                        created_at, chat_id, refs_tracked
                     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1)",
                    params![
                        result.file_id,
                        account_id,
                        recipient_account_id,
                        result.sha256,
                        result.size_bytes as i64,
                        result.created_at,
                        chat_id
                    ],
                )
                .map_err(storage_error)
                .and_then(|_| transaction.commit().map_err(storage_error));
            if inserted.is_err() {
                let _ = std::fs::remove_file(&path);
            }
            inserted
        })();
        if matches!(data, Ciphertext::Bytes(_)) {
            let _ = std::fs::remove_file(&temporary);
        }
        stored.map(|()| result)
    }

    /// docs/protocol.md "Orphan files": walks the tables and the file store and keeps the result as
    /// the latest report. Deletes nothing. One scan at a time (`FilesScanRunning`); the database is
    /// locked only to read the rows, not while the disk is walked.
    pub fn scan_files(&self) -> Result<FilesReport, BrokerError> {
        use std::sync::atomic::Ordering;
        if self
            .files_scan_running
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return Err(BrokerError::FilesScanRunning);
        }
        let result = self.scan_files_now();
        self.files_scan_running.store(false, Ordering::Release);
        let report = result?;
        *self
            .files_report
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(report.clone());
        Ok(report)
    }

    /// Makes a scan look as if one ran already (`true`), for the tests of "one at a time".
    #[cfg(test)]
    pub(crate) fn hold_files_scan(&self, held: bool) {
        self.files_scan_running
            .store(held, std::sync::atomic::Ordering::Release);
    }

    /// The latest scan since the broker started, `None` before the first.
    pub fn files_report(&self) -> Option<FilesReport> {
        self.files_report
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone()
    }

    fn scan_files_now(&self) -> Result<FilesReport, BrokerError> {
        let now = crate::clock::unix_millis();
        let rows: Vec<(FilesReportFile, bool, bool)> = {
            let connection = self.connection();
            let mut statement = connection
                .prepare(queries::FILES_SCAN_ROWS)
                .map_err(storage_error)?;
            statement
                .query_map([], |row| {
                    Ok((
                        FilesReportFile {
                            file_id: row.get(0)?,
                            owner_account_id: row.get(1)?,
                            recipient_account_id: row.get(2)?,
                            chat_id: row.get(3)?,
                            size_bytes: row.get(4)?,
                            created_at: row.get(5)?,
                        },
                        row.get::<_, bool>(6)?,
                        row.get::<_, bool>(7)?,
                    ))
                })
                .map_err(storage_error)?
                .collect::<Result<_, _>>()
                .map_err(storage_error)?
        };
        let mut report = FilesReport {
            scanned_at: now,
            ..FilesReport::default()
        };
        let mut expected: HashSet<PathBuf> = HashSet::with_capacity(rows.len());
        let mut missing = Vec::new();
        for (file, tracked, referenced) in rows {
            let path = self.file_path(
                &file.owner_account_id,
                &file.recipient_account_id,
                file.chat_id.as_deref(),
                &file.file_id,
            );
            if !path.is_file() {
                missing.push(file.clone());
            }
            expected.insert(path);
            if !tracked {
                report.untracked.count += 1;
                report.untracked.bytes += file.size_bytes;
            } else if !referenced && file.created_at < now - ORPHAN_MIN_AGE_MS {
                report.unreferenced.count += 1;
                report.unreferenced.bytes += file.size_bytes;
                if report.unreferenced.files.len() < FILES_REPORT_LIST_MAX {
                    report.unreferenced.files.push(file);
                }
            }
        }
        let mut stray = Vec::new();
        collect_blobs(&self.file_root, &mut stray);
        stray.retain(|(path, _)| !expected.contains(path));
        // What changed while the disk was walked: an upload that landed since the rows were read is
        // not a stray, a file deleted since is not missing.
        let (stray, missing) = {
            let connection = self.connection();
            let exists = |file_id: &str| -> Result<bool, BrokerError> {
                connection
                    .query_row(
                        "SELECT 1 FROM encrypted_files WHERE file_id = ?1",
                        [file_id],
                        |_| Ok(()),
                    )
                    .optional()
                    .map(|found| found.is_some())
                    .map_err(storage_error)
            };
            let mut kept_stray = Vec::new();
            for (path, size) in stray {
                let known = match path.file_stem().and_then(|stem| stem.to_str()) {
                    Some(file_id) if is_file_id(file_id) => exists(file_id)?,
                    _ => false,
                };
                if !known {
                    kept_stray.push((path, size));
                }
            }
            let mut kept_missing = Vec::new();
            for file in missing {
                if exists(&file.file_id)? {
                    kept_missing.push(file);
                }
            }
            (kept_stray, kept_missing)
        };
        report.missing_blobs.count = missing.len();
        report.missing_blobs.files = missing.into_iter().take(FILES_REPORT_LIST_MAX).collect();
        report.stray_blobs.count = stray.len();
        for (path, size) in stray {
            report.stray_blobs.bytes += size as i64;
            if report.stray_blobs.paths.len() < FILES_REPORT_LIST_MAX {
                let relative = path.strip_prefix(&self.file_root).unwrap_or(&path);
                report.stray_blobs.paths.push(
                    relative
                        .components()
                        .map(|part| part.as_os_str().to_string_lossy().into_owned())
                        .collect::<Vec<_>>()
                        .join("/"),
                );
            }
        }
        report.stray_blobs.paths.sort();
        Ok(report)
    }

    /// The file `signed` may read, located under the database lock and checked against its
    /// stored size with the lock released; the caller reads (or streams) the bytes itself.
    pub fn open_file(
        &self,
        signed: &SignedRequest,
        file_id: &str,
    ) -> Result<StoredFile, BrokerError> {
        self.open_file_for_device(&signed.account_id, &signed.device_id, file_id)
    }

    pub fn open_bot_file(
        &self,
        account_id: &str,
        file_id: &str,
    ) -> Result<StoredFile, BrokerError> {
        let device_id = bot_record_on(&self.connection(), account_id)?.bot_device_id;
        self.open_file_for_device(account_id, &device_id, file_id)
    }

    /// The whole file, its digest checked: for callers that want the bytes in memory.
    pub fn download_file(
        &self,
        signed: &SignedRequest,
        file_id: &str,
    ) -> Result<Vec<u8>, BrokerError> {
        self.open_file(signed, file_id)?.read_verified()
    }

    pub fn download_bot_file(
        &self,
        account_id: &str,
        file_id: &str,
    ) -> Result<Vec<u8>, BrokerError> {
        self.open_bot_file(account_id, file_id)?.read_verified()
    }

    fn open_file_for_device(
        &self,
        account_id: &str,
        device_id: &str,
        file_id: &str,
    ) -> Result<StoredFile, BrokerError> {
        if !is_file_id(file_id) {
            return Err(BrokerError::FileNotFound);
        }
        let (owner, recipient, sha256, size, chat_id) = {
            let connection = self.connection();
            ensure_active_device(&connection, account_id, device_id)?;
            // A We file: its uploader and whoever is in We now. A group's file: its uploader and the
            // group's members now (docs/protocol.md "Groups").
            connection.query_row(
                "SELECT owner_account_id, recipient_account_id, sha256, size_bytes, chat_id FROM encrypted_files
                 WHERE file_id = ?1 AND (owner_account_id = ?2 OR recipient_account_id = ?2 OR EXISTS
                 (SELECT 1 FROM encrypted_file_readers r WHERE r.file_id=encrypted_files.file_id AND r.account_id=?2)
                 OR (chat_id = ?3 AND EXISTS (SELECT 1 FROM we_participants m WHERE m.account_id=?2))
                 OR EXISTS (SELECT 1 FROM group_participants p
                            WHERE p.group_id = encrypted_files.chat_id AND p.account_id = ?2))",
                params![file_id, account_id, WE_CHAT_ID], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?, row.get::<_, u64>(3)?, row.get::<_, Option<String>>(4)?)))
                .optional().map_err(storage_error)?
                .ok_or(BrokerError::FileNotFound)?
        };
        let path = self.file_path(&owner, &recipient, chat_id.as_deref(), file_id);
        let stored = std::fs::metadata(&path).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                BrokerError::FileNotFound
            } else {
                io_error(e)
            }
        })?;
        if stored.len() != size {
            return Err(integrity_error());
        }
        Ok(StoredFile { path, size, sha256 })
    }
}

/// A readable file's blob: where it is, its ciphertext size and SHA-256 (lowercase hex).
#[derive(Debug, Clone)]
pub struct StoredFile {
    pub path: PathBuf,
    pub size: u64,
    pub sha256: String,
}

impl StoredFile {
    fn read_verified(&self) -> Result<Vec<u8>, BrokerError> {
        let file = std::fs::File::open(&self.path).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                BrokerError::FileNotFound
            } else {
                io_error(e)
            }
        })?;
        let mut data = Vec::new();
        file.take(MAX_FILE_BYTES as u64 + 1)
            .read_to_end(&mut data)
            .map_err(io_error)?;
        if data.len() as u64 != self.size || sha256_hex(&data) != self.sha256 {
            return Err(integrity_error());
        }
        Ok(data)
    }
}

fn integrity_error() -> BrokerError {
    BrokerError::Storage("encrypted file integrity check failed".into())
}

/// Where a JSON upload goes: `(recipient, chat_id)`. A We or group file names the chat instead of
/// a recipient; `allows_we` is whether the route takes one (a bot's does not).
fn upload_target(
    request: &FileUploadRequest,
    allows_we: bool,
) -> Result<(Option<&str>, Option<&str>), BrokerError> {
    match (
        request.recipient_account_id.as_deref(),
        request.chat_id.as_deref(),
    ) {
        (Some(recipient), None) => Ok((Some(recipient), None)),
        (None, Some(WE_CHAT_ID)) if allows_we => Ok((None, Some(WE_CHAT_ID))),
        (None, Some(group)) if allows_we && is_group_id(group) => Ok((None, Some(group))),
        _ if allows_we => Err(BrokerError::InvalidInput(format!(
            "name the file's recipient_account_id, chat_id \"{WE_CHAT_ID}\" or a group's id"
        ))),
        _ => Err(BrokerError::InvalidInput(
            "name the file's recipient_account_id".to_string(),
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crypto::encode_b64;
    use crate::protocol::{
        AccountRegistration, DeviceRegistration, SubscriptionAccept, SubscriptionRequest,
        SubscriptionRevoke, canonical_key_bundle,
    };
    use ring::signature::{Ed25519KeyPair, KeyPair};

    #[test]
    fn unfinished_uploads_are_swept_at_start_up_and_blobs_stay() {
        let broker = Broker::new();
        let folder = broker.file_root.join("account").join("chat");
        std::fs::create_dir_all(&folder).unwrap();
        let blob = folder.join(format!("{}.enc", "a".repeat(32)));
        std::fs::write(&blob, b"kept").unwrap();
        for name in ["next.0123.tmp", "other.tmp"] {
            std::fs::write(folder.join(name), b"half").unwrap();
        }
        std::fs::write(broker.file_root.join("top.tmp"), b"half").unwrap();
        assert_eq!(broker.sweep_temporary_files(), 3);
        assert!(blob.exists());
        assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 1);
        assert_eq!(broker.sweep_temporary_files(), 0);
        let _ = std::fs::remove_dir_all(&broker.file_root);
    }

    fn identity(broker: &Broker) -> SignedRequest {
        identity_with_keys(broker).0
    }
    fn identity_with_keys(broker: &Broker) -> (SignedRequest, Ed25519KeyPair) {
        let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
        let pair = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
        let public_key = encode_b64(pair.public_key().as_ref());
        let mut registration = AccountRegistration {
            display_name: None,
            signing_public_key: public_key.clone(),
            encryption_public_key: public_key,
            key_bundle_signature: String::new(),
            key_bundle: None,
            invite_code: None,
        };
        registration.key_bundle_signature = encode_b64(
            pair.sign(canonical_key_bundle(&registration).as_bytes())
                .as_ref(),
        );
        let account_id = broker.register_account(registration).unwrap().account_id;
        broker
            .add_device(
                &account_id,
                DeviceRegistration { device_key: None,
                    device_id: "writer".into(),
                    label: "Writer".into(),
                },
            )
            .unwrap();
        (
            SignedRequest {
                v2_query: None,
                v3: None,
                account_id,
                device_id: "writer".into(),
                timestamp: crate::clock::unix_seconds(),
                nonce: "test".into(),
                signature: String::new(),
            },
            pair,
        )
    }
    fn request(recipient: &str, bytes: usize) -> FileUploadRequest {
        FileUploadRequest {
            recipient_account_id: Some(recipient.into()),
            chat_id: None,
            ciphertext: encode_b64(&vec![7; bytes]),
        }
    }
    fn test_broker() -> Broker {
        let mut broker = Broker::new();
        broker.file_root = std::env::temp_dir().join(format!("tao-file-test-{}", random_id()));
        broker.file_max_bytes = 32;
        broker.file_owner_quota_bytes = 64;
        broker
    }

    #[tokio::test]
    async fn file_vault_switch_readers_wire_acl_and_advertising() {
        use axum::{
            body::{Body, to_bytes},
            http::{Request, StatusCode},
        };
        use serde_json::{Value, json};
        use tower::ServiceExt;
        fn signed_request(
            signed: &SignedRequest,
            pair: &Ed25519KeyPair,
            method: &str,
            path: &str,
            body: &str,
        ) -> Request<Body> {
            let timestamp = crate::clock::unix_seconds();
            let nonce = random_id();
            let canonical = crate::protocol::canonical_request(
                method,
                path,
                timestamp,
                &nonce,
                body.as_bytes(),
                &signed.account_id,
                &signed.device_id,
            );
            Request::builder()
                .method(method)
                .uri(path)
                .header("content-type", "application/json")
                .header("x-tao-account-id", &signed.account_id)
                .header("x-tao-device-id", &signed.device_id)
                .header("x-tao-timestamp", timestamp.to_string())
                .header("x-tao-nonce", nonce)
                .header(
                    "x-tao-signature",
                    encode_b64(pair.sign(canonical.as_bytes()).as_ref()),
                )
                .body(Body::from(body.to_string()))
                .unwrap()
        }
        async fn call(router: &axum::Router, request: Request<Body>) -> (StatusCode, Value) {
            let response = router.clone().oneshot(request).await.unwrap();
            let status = response.status();
            let bytes = to_bytes(response.into_body(), 8192).await.unwrap();
            (
                status,
                serde_json::from_slice(&bytes).unwrap_or(Value::Null),
            )
        }
        let mut broker = test_broker();
        let (alice, pair) = identity_with_keys(&broker);
        let (vault, vault_pair) = identity_with_keys(&broker);
        let outsider = identity(&broker);
        broker.file_vault_account_id = Some(vault.account_id.clone());
        broker.file_vault_label = "House".into();
        let file = broker
            .upload_file(&alice, request(&alice.account_id, 32))
            .unwrap();
        let broker = std::sync::Arc::new(broker);
        let router = crate::http::router_with_broker(broker.clone());
        let switch = "/v1/accounts/me/file-vault";
        let (_, info) = call(
            &router,
            Request::get("/v1/server-info").body(Body::empty()).unwrap(),
        )
        .await;
        assert_eq!(
            info["file_vault"],
            json!({"account_id":vault.account_id,"label":"House"})
        );
        assert!(
            info["capabilities"]
                .as_array()
                .unwrap()
                .contains(&json!("file-vault"))
        );
        assert_eq!(
            call(&router, signed_request(&alice, &pair, "GET", switch, ""))
                .await
                .1,
            json!({"enabled":false})
        );
        for body in [
            r#"{"enabled":1}"#,
            r#"{"enabled":"true"}"#,
            r#"{"enabled":null}"#,
        ] {
            assert_eq!(
                call(&router, signed_request(&alice, &pair, "PUT", switch, body))
                    .await
                    .0,
                StatusCode::BAD_REQUEST
            );
        }
        let readers = format!("/v1/files/{}/readers", file.file_id);
        let body = json!({"account_id":vault.account_id}).to_string();
        assert_eq!(
            call(
                &router,
                signed_request(&alice, &pair, "POST", &readers, &body)
            )
            .await
            .0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            call(
                &router,
                signed_request(&alice, &pair, "PUT", switch, r#"{"enabled":true}"#)
            )
            .await
            .1,
            json!({"enabled":true})
        );
        assert!(!broker.file_vault_switch(&vault, None).unwrap().enabled);
        for id in [
            "unknown",
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            "00000000000000000000000000000000",
        ] {
            assert_eq!(
                call(
                    &router,
                    signed_request(
                        &alice,
                        &pair,
                        "POST",
                        &format!("/v1/files/{id}/readers"),
                        &body
                    )
                )
                .await
                .0,
                StatusCode::NOT_FOUND
            );
        }
        assert_eq!(
            call(
                &router,
                signed_request(&vault, &vault_pair, "POST", &readers, &body)
            )
            .await
            .0,
            StatusCode::NOT_FOUND
        );
        assert!(matches!(
            broker.add_file_reader(&alice, &file.file_id, &outsider.account_id),
            Err(BrokerError::SubscriptionRequired)
        ));
        for _ in 0..2 {
            assert_eq!(
                call(
                    &router,
                    signed_request(&alice, &pair, "POST", &readers, &body)
                )
                .await
                .1,
                json!({"file_id":file.file_id,"readers":[vault.account_id]})
            );
        }
        let first_created: i64 = broker
            .connection()
            .query_row("SELECT created_at FROM encrypted_file_readers", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert!(first_created > 100_000_000_000);
        broker.file_vault_switch(&alice, Some(false)).unwrap();
        assert!(matches!(
            broker.add_file_reader(&alice, &file.file_id, &vault.account_id),
            Err(BrokerError::SubscriptionRequired)
        ));
        broker
            .request_subscription(
                &alice.account_id,
                SubscriptionRequest {
                    target_account_id: vault.account_id.clone(),
                    bundle_code: None,
                },
            )
            .unwrap();
        broker
            .accept_subscription(
                &vault.account_id,
                SubscriptionAccept {
                    requester_account_id: alice.account_id.clone(),
                },
            )
            .unwrap();
        broker
            .revoke_subscription(
                &alice.account_id,
                SubscriptionRevoke {
                    other_account_id: vault.account_id.clone(),
                },
            )
            .unwrap();
        let response = router
            .clone()
            .oneshot(signed_request(
                &vault,
                &vault_pair,
                "GET",
                &format!("/v1/files/{}", file.file_id),
                "",
            ))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            to_bytes(response.into_body(), 64).await.unwrap().as_ref(),
            &[7; 32]
        );
        assert!(matches!(
            broker.download_file(&outsider, &file.file_id),
            Err(BrokerError::FileNotFound)
        ));
        broker
            .connection()
            .execute(
                "UPDATE devices SET active=0 WHERE account_id=?1",
                [&alice.account_id],
            )
            .unwrap();
        assert_eq!(
            call(&router, signed_request(&alice, &pair, "GET", switch, ""))
                .await
                .0,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            call(
                &router,
                signed_request(&alice, &pair, "PUT", switch, r#"{"enabled":true}"#)
            )
            .await
            .0,
            StatusCode::NOT_FOUND
        );
        broker
            .connection()
            .execute(
                "DELETE FROM encrypted_files WHERE file_id=?1",
                [&file.file_id],
            )
            .unwrap();
        assert_eq!(
            broker
                .connection()
                .query_row("SELECT COUNT(*) FROM encrypted_file_readers", [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
        std::fs::remove_dir_all(&broker.file_root).unwrap();

        for configured in [None, Some("missing".to_string())] {
            let mut broker = test_broker();
            let user = identity(&broker);
            broker.file_vault_account_id = configured;
            assert!(matches!(
                broker.file_vault_switch(&user, None),
                Err(BrokerError::FileNotFound)
            ));
            assert!(matches!(
                broker.file_vault_switch(&user, Some(true)),
                Err(BrokerError::FileNotFound)
            ));
            let router = crate::http::router_with_broker(std::sync::Arc::new(broker));
            let (_, info) = call(
                &router,
                Request::get("/v1/server-info").body(Body::empty()).unwrap(),
            )
            .await;
            assert!(info.get("file_vault").is_none());
            assert!(
                !info["capabilities"]
                    .as_array()
                    .unwrap()
                    .contains(&json!("file-vault"))
            );
        }
    }

    #[test]
    fn file_vault_messaging_exception_is_one_way_suppress_only_and_switch_gated() {
        use crate::protocol::{MessageEnvelope, PushBehavior, canonical_message};
        fn envelope(
            signed: &SignedRequest,
            pair: &Ed25519KeyPair,
            recipient: &str,
            behavior: PushBehavior,
        ) -> MessageEnvelope {
            let mut envelope = MessageEnvelope {
                version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
                message_id: random_id(),
                sender_account_id: signed.account_id.clone(),
                sender_device_id: signed.device_id.clone(),
                recipient_account_id: recipient.into(),
                sent_at: crate::clock::unix_millis(),
                nonce: encode_b64(&[1; 12]),
                ciphertext: encode_b64(&[2; 32]),
                envelope_signature: String::new(),
                push_behavior: Some(behavior),
                push_preview: None,
                push_image_url: None,
                server_sequence: None,
                delegated_by: None,
                accepted_at_ms: None,
                chat_id: None,
                client_message_id: None,
                target_client_message_id: None,
                thread_root_id: None,
                file_ids: None,
                supersede: None,
            };
            envelope.envelope_signature =
                encode_b64(pair.sign(canonical_message(&envelope).as_bytes()).as_ref());
            envelope
        }
        let mut broker = test_broker();
        let (alice, pair) = identity_with_keys(&broker);
        let (vault, vault_pair) = identity_with_keys(&broker);
        let other = identity(&broker);
        broker.file_vault_account_id = Some(vault.account_id.clone());
        assert!(matches!(
            broker.send_message(
                &alice,
                envelope(&alice, &pair, &vault.account_id, PushBehavior::Suppress)
            ),
            Err(BrokerError::SubscriptionRequired)
        ));
        broker.file_vault_switch(&alice, Some(true)).unwrap();
        let grant = envelope(&alice, &pair, &vault.account_id, PushBehavior::Suppress);
        assert!(!grant.should_send_push_notification());
        assert_eq!(
            broker
                .send_message(&alice, grant.clone())
                .unwrap()
                .delivered_device_ids,
            vec!["writer"]
        );
        assert!(matches!(
            broker.send_message(
                &alice,
                envelope(&alice, &pair, &vault.account_id, PushBehavior::Notify)
            ),
            Err(BrokerError::SubscriptionRequired)
        ));
        assert!(matches!(
            broker.send_message(
                &alice,
                envelope(&alice, &pair, &other.account_id, PushBehavior::Suppress)
            ),
            Err(BrokerError::SubscriptionRequired)
        ));
        assert!(matches!(
            broker.send_message(
                &vault,
                envelope(
                    &vault,
                    &vault_pair,
                    &alice.account_id,
                    PushBehavior::Suppress
                )
            ),
            Err(BrokerError::SubscriptionRequired)
        ));
        assert_eq!(
            broker
                .connection()
                .query_row("SELECT COUNT(*) FROM subscriptions", [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            broker
                .connection()
                .query_row("SELECT COUNT(*) FROM roster_entries", [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
        broker.file_vault_switch(&alice, Some(false)).unwrap();
        assert!(matches!(
            broker.send_message(
                &alice,
                envelope(&alice, &pair, &vault.account_id, PushBehavior::Suppress)
            ),
            Err(BrokerError::SubscriptionRequired)
        ));
        // Existing exact retries retain normal idempotent semantics even after disabling.
        assert!(broker.send_message(&alice, grant).is_ok());
        broker.file_vault_switch(&alice, Some(true)).unwrap();
        broker.file_vault_account_id = Some("missing".into());
        assert!(matches!(
            broker.send_message(
                &alice,
                envelope(&alice, &pair, &vault.account_id, PushBehavior::Suppress)
            ),
            Err(BrokerError::SubscriptionRequired)
        ));
    }

    #[test]
    fn outer_accounts_have_no_file_vault() {
        use crate::protocol::{MessageEnvelope, PushBehavior, canonical_message};
        let mut broker = test_broker();
        let (alice, pair) = identity_with_keys(&broker);
        let vault = identity(&broker);
        let guest = identity(&broker);
        broker.file_vault_account_id = Some(vault.account_id.clone());

        // An outer account cannot turn it on; turning it off is fine.
        broker.set_account_circle(&guest.account_id, "outer").unwrap();
        assert!(matches!(
            broker.file_vault_switch(&guest, Some(true)),
            Err(BrokerError::Forbidden(message)) if message == "outer accounts cannot use the file vault"
        ));
        assert!(!broker.file_vault_switch(&guest, Some(false)).unwrap().enabled);

        // A member with the switch on who becomes outer: it reads off, and nothing it allowed works.
        broker.file_vault_switch(&alice, Some(true)).unwrap();
        let file = broker.upload_file(&alice, request(&alice.account_id, 32)).unwrap();
        broker.set_account_circle(&alice.account_id, "outer").unwrap();
        assert!(!broker.file_vault_switch(&alice, None).unwrap().enabled);
        assert!(matches!(
            broker.add_file_reader(&alice, &file.file_id, &vault.account_id),
            Err(BrokerError::SubscriptionRequired)
        ));
        let mut envelope = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: random_id(),
            sender_account_id: alice.account_id.clone(),
            sender_device_id: alice.device_id.clone(),
            recipient_account_id: vault.account_id.clone(),
            sent_at: crate::clock::unix_millis(),
            nonce: encode_b64(&[1; 12]),
            ciphertext: encode_b64(&[2; 32]),
            envelope_signature: String::new(),
            push_behavior: Some(PushBehavior::Suppress),
            push_preview: None,
            push_image_url: None,
            server_sequence: None,
            delegated_by: None,
            accepted_at_ms: None,
            chat_id: None,
            client_message_id: None,
            target_client_message_id: None,
            thread_root_id: None,
            file_ids: None,
            supersede: None,
        };
        envelope.envelope_signature =
            encode_b64(pair.sign(canonical_message(&envelope).as_bytes()).as_ref());
        assert!(matches!(
            broker.send_message(&alice, envelope.clone()),
            Err(BrokerError::SubscriptionRequired)
        ));

        // Its stored switch is kept, not erased: a member again, it counts once more.
        broker.set_account_circle(&alice.account_id, "member").unwrap();
        assert!(broker.file_vault_switch(&alice, None).unwrap().enabled);
        assert!(broker.send_message(&alice, envelope).is_ok());
    }

    #[tokio::test]
    async fn token_files_routes_share_acl_quota_storage_active_device_and_revocation() {
        use axum::{
            Router,
            body::{Body, to_bytes},
            http::{Request, StatusCode},
        };
        use serde_json::{Value, json};
        use tower::ServiceExt;
        async fn call(
            router: &Router,
            method: &str,
            path: &str,
            token: Option<&str>,
            body: Value,
        ) -> (StatusCode, axum::http::HeaderMap, Vec<u8>) {
            let mut request = Request::builder()
                .method(method)
                .uri(path)
                .header("content-type", "application/json");
            if let Some(token) = token {
                request = request.header("authorization", format!("Bearer {token}"));
            }
            let response = router
                .clone()
                .oneshot(request.body(Body::from(body.to_string())).unwrap())
                .await
                .unwrap();
            let status = response.status();
            let headers = response.headers().clone();
            let body = to_bytes(response.into_body(), 8192).await.unwrap().to_vec();
            (status, headers, body)
        }
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7; 32])) };
        let mut broker = test_broker();
        let alice = identity(&broker);
        let bot = broker.create_bot(Some("Token bot".into())).unwrap();
        let outsider = broker.create_bot(Some("Other bot".into())).unwrap();
        broker.file_vault_account_id = Some(bot.account_id.clone());
        let broker = std::sync::Arc::new(broker);
        let router = crate::http::router_with_broker(broker.clone());
        let own_body = json!({"recipient_account_id":bot.account_id,"ciphertext":encode_b64(&[7;28]), "owner_account_id":alice.account_id});
        assert_eq!(
            call(&router, "POST", "/v1/bot-api/files", None, own_body.clone())
                .await
                .0,
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            call(
                &router,
                "POST",
                "/v1/bot-api/files",
                Some("invalid"),
                own_body.clone()
            )
            .await
            .0,
            StatusCode::UNAUTHORIZED
        );
        let peer_body = json!({"recipient_account_id":alice.account_id,"ciphertext":encode_b64(&[8;32]), "owner_account_id":alice.account_id});
        assert_eq!(
            call(
                &router,
                "POST",
                "/v1/bot-api/files",
                Some(&bot.token),
                peer_body.clone()
            )
            .await
            .0,
            StatusCode::FORBIDDEN
        );
        let (status, _, own) = call(
            &router,
            "POST",
            "/v1/bot-api/files",
            Some(&bot.token),
            own_body.clone(),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let own: Value = serde_json::from_slice(&own).unwrap();
        let own_id = own["file_id"].as_str().unwrap();
        assert_eq!(own["size_bytes"], 28);
        assert!(
            broker
                .file_root
                .join(&bot.account_id)
                .join("saved")
                .join(format!("{own_id}.enc"))
                .exists()
        );
        assert!(matches!(
            broker.download_file(&alice, own_id),
            Err(BrokerError::FileNotFound)
        ));
        broker
            .request_subscription(
                &alice.account_id,
                SubscriptionRequest {
                    target_account_id: bot.account_id.clone(),
                    bundle_code: None,
                },
            )
            .unwrap();
        let native = broker
            .upload_file(&alice, request(&bot.account_id, 32))
            .unwrap();
        let native_path = format!("/v1/bot-api/files/{}", native.file_id);
        let (status, headers, data) =
            call(&router, "GET", &native_path, Some(&bot.token), Value::Null).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(data, vec![7; 32]);
        assert_eq!(headers["content-type"], "application/octet-stream");
        assert_eq!(headers["cache-control"], "private, no-store");
        assert_eq!(headers["x-content-type-options"], "nosniff");
        let (status, _, reply) = call(
            &router,
            "POST",
            "/v1/bot-api/files",
            Some(&bot.token),
            peer_body.clone(),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let reply: Value = serde_json::from_slice(&reply).unwrap();
        let reply_id = reply["file_id"].as_str().unwrap();
        assert!(
            broker
                .file_root
                .join(&bot.account_id)
                .join("chat")
                .join(format!("{reply_id}.enc"))
                .exists()
        );
        assert_eq!(broker.download_file(&alice, reply_id).unwrap(), vec![8; 32]);
        assert_eq!(
            call(
                &router,
                "POST",
                "/v1/bot-api/files",
                Some(&bot.token),
                own_body.clone()
            )
            .await
            .0,
            StatusCode::PAYLOAD_TOO_LARGE
        );
        assert_eq!(
            call(
                &router,
                "GET",
                &native_path,
                Some(&outsider.token),
                Value::Null
            )
            .await
            .0,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            call(&router, "GET", &native_path, Some("invalid"), Value::Null)
                .await
                .0,
            StatusCode::UNAUTHORIZED
        );
        for file_id in [
            "unknown",
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            "00000000000000000000000000000000",
            "..%2Fescape",
        ] {
            assert_eq!(
                call(
                    &router,
                    "GET",
                    &format!("/v1/bot-api/files/{file_id}"),
                    Some(&bot.token),
                    Value::Null
                )
                .await
                .0,
                StatusCode::NOT_FOUND
            );
        }
        for (ciphertext, status) in [
            (encode_b64(&[1; 27]), StatusCode::BAD_REQUEST),
            (encode_b64(&[1; 33]), StatusCode::PAYLOAD_TOO_LARGE),
            ("!invalid".into(), StatusCode::BAD_REQUEST),
        ] {
            assert_eq!(
                call(
                    &router,
                    "POST",
                    "/v1/bot-api/files",
                    Some(&bot.token),
                    json!({"recipient_account_id":bot.account_id,"ciphertext":ciphertext})
                )
                .await
                .0,
                status
            );
        }
        let oversized = Request::post("/v1/bot-api/files")
            .body(Body::from(vec![b'x'; broker.file_body_limit() + 1]))
            .unwrap();
        assert_eq!(
            router.clone().oneshot(oversized).await.unwrap().status(),
            StatusCode::PAYLOAD_TOO_LARGE
        );
        broker
            .revoke_subscription(
                &alice.account_id,
                SubscriptionRevoke {
                    other_account_id: bot.account_id.clone(),
                },
            )
            .unwrap();
        assert_eq!(
            call(
                &router,
                "POST",
                "/v1/bot-api/files",
                Some(&bot.token),
                peer_body
            )
            .await
            .0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            call(&router, "GET", &native_path, Some(&bot.token), Value::Null)
                .await
                .2,
            vec![7; 32]
        );
        // A saved file is neither addressed to nor uploaded by the bot: reader ACL alone
        // permits both auth routes, even with no subscription and after the switch is off.
        broker.file_vault_switch(&alice, Some(true)).unwrap();
        let saved_for_reader = broker
            .upload_file(&alice, request(&alice.account_id, 28))
            .unwrap();
        broker
            .add_file_reader(&alice, &saved_for_reader.file_id, &bot.account_id)
            .unwrap();
        broker.file_vault_switch(&alice, Some(false)).unwrap();
        let reader_path = format!("/v1/bot-api/files/{}", saved_for_reader.file_id);
        assert_eq!(
            call(&router, "GET", &reader_path, Some(&bot.token), Value::Null)
                .await
                .2,
            vec![7; 28]
        );
        let bot_device = bot_record_on(&broker.connection(), &bot.account_id)
            .unwrap()
            .bot_device_id;
        let signed_bot = SignedRequest {
            v2_query: None,
            v3: None,
            account_id: bot.account_id.clone(),
            device_id: bot_device,
            ..alice.clone()
        };
        assert_eq!(
            broker
                .download_file(&signed_bot, &saved_for_reader.file_id)
                .unwrap(),
            vec![7; 28]
        );
        assert_eq!(
            call(
                &router,
                "POST",
                &format!("{reader_path}/readers"),
                Some(&bot.token),
                json!({"account_id":bot.account_id})
            )
            .await
            .0,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            call(
                &router,
                "PUT",
                "/v1/bot-api/accounts/me/file-vault",
                Some(&bot.token),
                json!({"enabled":true})
            )
            .await
            .0,
            StatusCode::NOT_FOUND
        );
        broker
            .connection()
            .execute(
                "UPDATE devices SET active=0 WHERE account_id=?1",
                [&bot.account_id],
            )
            .unwrap();
        assert_eq!(
            call(&router, "GET", &native_path, Some(&bot.token), Value::Null)
                .await
                .0,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            call(
                &router,
                "POST",
                "/v1/bot-api/files",
                Some(&bot.token),
                own_body.clone()
            )
            .await
            .0,
            StatusCode::NOT_FOUND
        );
        broker
            .connection()
            .execute(
                "UPDATE devices SET active=1 WHERE account_id=?1",
                [&bot.account_id],
            )
            .unwrap();
        broker
            .revoke_bot_token(&bot.account_id, &sha256_hex(bot.token.as_bytes()))
            .unwrap();
        assert_eq!(
            call(&router, "GET", &native_path, Some(&bot.token), Value::Null)
                .await
                .0,
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            call(
                &router,
                "POST",
                "/v1/bot-api/files",
                Some(&bot.token),
                own_body
            )
            .await
            .0,
            StatusCode::UNAUTHORIZED
        );
        std::fs::remove_dir_all(&broker.file_root).unwrap();
    }

    #[tokio::test]
    async fn encrypted_file_route_bounds_body_before_authentication_or_decode() {
        use axum::{
            body::Body,
            http::{Request, StatusCode},
        };
        use tower::ServiceExt;
        let broker = test_broker();
        let limit = broker.file_body_limit();
        let router = crate::http::router_with_broker(std::sync::Arc::new(broker));
        let response = router
            .clone()
            .oneshot(
                Request::post("/v1/files")
                    .body(Body::from(vec![b'x'; limit + 1]))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::PAYLOAD_TOO_LARGE);
        let response = router
            .oneshot(Request::post("/v1/files").body(Body::from("{}")).unwrap())
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
    }

    #[test]
    fn encrypted_files_acl_bounds_quota_integrity_and_cleanup() {
        let broker = test_broker();
        let alice = identity(&broker);
        let bob = identity(&broker);
        let outsider = identity(&broker);
        assert!(matches!(
            broker.upload_file(&alice, request(&bob.account_id, 32)),
            Err(BrokerError::SubscriptionRequired)
        ));
        for (value, too_large) in [
            (encode_b64(&[7; 27]), false),
            (encode_b64(&[7; 33]), true),
            ("a".repeat(5000), true),
            ("!".into(), false),
            ("ab+c".into(), false),
            ("A".into(), false),
        ] {
            let result = broker.upload_file(
                &alice,
                FileUploadRequest {
                    recipient_account_id: Some(alice.account_id.clone()),
                    chat_id: None,
                    ciphertext: value,
                },
            );
            if too_large {
                assert!(matches!(result, Err(BrokerError::FileTooLarge)));
            } else {
                assert!(matches!(result, Err(BrokerError::InvalidInput(_))));
            }
        }
        let own = broker
            .upload_file(&alice, request(&alice.account_id, 32))
            .unwrap();
        assert!(own.created_at > 100_000_000_000);
        assert_eq!(own.sha256, sha256_hex(&[7; 32]));
        assert_eq!(own.size_bytes, 32);
        assert!(
            broker
                .file_path(&alice.account_id, &alice.account_id, None, &own.file_id)
                .ends_with(format!("saved/{}.enc", own.file_id))
        );
        assert_eq!(
            broker.download_file(&alice, &own.file_id).unwrap(),
            vec![7; 32]
        );
        assert!(matches!(
            broker.download_file(&bob, &own.file_id),
            Err(BrokerError::FileNotFound)
        ));
        broker
            .request_subscription(
                &alice.account_id,
                SubscriptionRequest {
                    target_account_id: bob.account_id.clone(),
                    bundle_code: None,
                },
            )
            .unwrap();
        broker
            .accept_subscription(
                &bob.account_id,
                SubscriptionAccept {
                    requester_account_id: alice.account_id.clone(),
                },
            )
            .unwrap();
        let peer = broker
            .upload_file(&alice, request(&bob.account_id, 32))
            .unwrap();
        let peer_path = broker.file_path(&alice.account_id, &bob.account_id, None, &peer.file_id);
        assert!(peer_path.ends_with(format!("chat/{}.enc", peer.file_id)));
        assert!(matches!(
            broker.upload_file(&alice, request(&alice.account_id, 29)),
            Err(BrokerError::FileQuotaExceeded)
        ));
        broker
            .revoke_subscription(
                &alice.account_id,
                SubscriptionRevoke {
                    other_account_id: bob.account_id.clone(),
                },
            )
            .unwrap();
        assert_eq!(
            broker.download_file(&bob, &peer.file_id).unwrap(),
            vec![7; 32]
        );
        assert!(matches!(
            broker.upload_file(&alice, request(&bob.account_id, 29)),
            Err(BrokerError::SubscriptionRequired)
        ));
        assert!(matches!(
            broker.download_file(&outsider, &peer.file_id),
            Err(BrokerError::FileNotFound)
        ));
        for id in [
            "../secret",
            "",
            "000",
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            "gggggggggggggggggggggggggggggggg",
            "00000000000000000000000000000000",
        ] {
            assert!(matches!(
                broker.download_file(&alice, id),
                Err(BrokerError::FileNotFound)
            ));
        }
        std::fs::write(&peer_path, [8; 32]).unwrap();
        assert!(matches!(
            broker.download_file(&bob, &peer.file_id),
            Err(BrokerError::Storage(_))
        ));
        std::fs::write(&peer_path, [7; 31]).unwrap();
        assert!(matches!(
            broker.download_file(&bob, &peer.file_id),
            Err(BrokerError::Storage(_))
        ));
        let columns: Vec<String> = broker
            .connection()
            .prepare("PRAGMA table_info(encrypted_files)")
            .unwrap()
            .query_map([], |r| r.get(1))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap();
        assert_eq!(
            columns,
            [
                "file_id",
                "owner_account_id",
                "recipient_account_id",
                "sha256",
                "size_bytes",
                "created_at",
                "chat_id",
                "refs_tracked"
            ]
        );
        std::fs::remove_dir_all(&broker.file_root).unwrap();
    }

    #[test]
    fn encrypted_files_accept_zero_plaintext_combined_size_28() {
        let broker = test_broker();
        let alice = identity(&broker);
        let result = broker
            .upload_file(&alice, request(&alice.account_id, 28))
            .unwrap();
        assert_eq!(result.size_bytes, 28);
        assert_eq!(
            broker.download_file(&alice, &result.file_id).unwrap(),
            vec![7; 28]
        );
        std::fs::remove_dir_all(&broker.file_root).unwrap();
    }

    #[test]
    fn encrypted_files_database_failure_removes_published_blob() {
        let broker = test_broker();
        let alice = identity(&broker);
        broker.connection().execute_batch("CREATE TRIGGER fail_files BEFORE INSERT ON encrypted_files BEGIN SELECT RAISE(ABORT, 'test'); END").unwrap();
        assert!(matches!(
            broker.upload_file(&alice, request(&alice.account_id, 32)),
            Err(BrokerError::Storage(_))
        ));
        assert_eq!(
            std::fs::read_dir(broker.file_root.join(&alice.account_id).join("saved"))
                .unwrap()
                .count(),
            0
        );
        assert_eq!(
            broker
                .connection()
                .query_row("SELECT COUNT(*) FROM encrypted_files", [], |r| r
                    .get::<_, usize>(0))
                .unwrap(),
            0
        );
        std::fs::remove_dir_all(&broker.file_root).unwrap();
    }

    #[test]
    fn encrypted_files_quota_serializes_concurrent_uploads() {
        let broker = std::sync::Arc::new(test_broker());
        let alice = identity(&broker);
        let jobs: Vec<_> = (0..4)
            .map(|_| {
                let broker = broker.clone();
                let alice = alice.clone();
                std::thread::spawn(move || {
                    broker
                        .upload_file(&alice, request(&alice.account_id, 32))
                        .is_ok()
                })
            })
            .collect();
        assert_eq!(
            jobs.into_iter()
                .map(|job| usize::from(job.join().unwrap()))
                .sum::<usize>(),
            2
        );
        std::fs::remove_dir_all(&broker.file_root).unwrap();
    }

    /// `POST /v1/files/raw/{recipient}` and its bot twin take the ciphertext as the body; `GET`
    /// streams the file, serves single ranges and cuts a whole response short when the bytes on
    /// disk no longer match their digest.
    #[tokio::test]
    async fn raw_uploads_ranges_and_streamed_integrity() {
        use axum::{
            body::{Body, to_bytes},
            http::{Request, StatusCode},
        };
        use serde_json::Value;
        use tower::ServiceExt;
        fn signed(
            who: &SignedRequest,
            pair: &Ed25519KeyPair,
            method: &str,
            path: &str,
            body: &[u8],
            range: Option<&str>,
        ) -> Request<Body> {
            let timestamp = crate::clock::unix_seconds();
            let nonce = random_id();
            let canonical = crate::protocol::canonical_request(
                method,
                path,
                timestamp,
                &nonce,
                body,
                &who.account_id,
                &who.device_id,
            );
            let mut request = Request::builder()
                .method(method)
                .uri(path)
                .header("content-type", "application/octet-stream")
                .header("x-tao-account-id", &who.account_id)
                .header("x-tao-device-id", &who.device_id)
                .header("x-tao-timestamp", timestamp.to_string())
                .header("x-tao-nonce", nonce)
                .header(
                    "x-tao-signature",
                    encode_b64(pair.sign(canonical.as_bytes()).as_ref()),
                );
            if let Some(range) = range {
                request = request.header("range", range);
            }
            request.body(Body::from(body.to_vec())).unwrap()
        }
        async fn send(
            router: &axum::Router,
            request: Request<Body>,
        ) -> (StatusCode, axum::http::HeaderMap, Result<Vec<u8>, String>) {
            let response = router.clone().oneshot(request).await.unwrap();
            let status = response.status();
            let headers = response.headers().clone();
            let body = to_bytes(response.into_body(), 1 << 20)
                .await
                .map(|bytes| bytes.to_vec())
                .map_err(|error| error.to_string());
            (status, headers, body)
        }
        let json = |body: &Result<Vec<u8>, String>| -> Value {
            serde_json::from_slice(body.as_ref().unwrap()).unwrap_or(Value::Null)
        };
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7; 32])) };
        let mut broker = test_broker();
        broker.file_max_bytes = 100;
        broker.file_owner_quota_bytes = 1000;
        let root = broker.file_root.clone();
        let (alice, pair) = identity_with_keys(&broker);
        let (bob, bob_pair) = identity_with_keys(&broker);
        let bot = broker.create_bot(Some("Raw bot".into())).unwrap();
        let broker = std::sync::Arc::new(broker);
        let router = crate::http::router_with_broker(broker.clone());

        let (_, _, info) = send(
            &router,
            Request::get("/v1/server-info").body(Body::empty()).unwrap(),
        )
        .await;
        assert!(
            json(&info)["capabilities"]
                .as_array()
                .unwrap()
                .contains(&Value::from("raw-file-upload"))
        );

        let bytes: Vec<u8> = (0..100).collect();
        let own_path = format!("/v1/files/raw/{}", alice.account_id);
        let mut tampered = signed(&alice, &pair, "POST", &own_path, &bytes, None);
        *tampered.body_mut() = Body::from(vec![1_u8; 100]);
        assert_eq!(send(&router, tampered).await.0, StatusCode::UNAUTHORIZED);
        for (body, status) in [
            (vec![1_u8; 27], StatusCode::BAD_REQUEST),
            (vec![1_u8; 101], StatusCode::PAYLOAD_TOO_LARGE),
        ] {
            assert_eq!(
                send(
                    &router,
                    signed(&alice, &pair, "POST", &own_path, &body, None)
                )
                .await
                .0,
                status
            );
        }
        let to_bob = format!("/v1/files/raw/{}", bob.account_id);
        assert_eq!(
            send(
                &router,
                signed(&alice, &pair, "POST", &to_bob, &bytes, None)
            )
            .await
            .0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            send(
                &router,
                signed(&alice, &pair, "POST", "/v1/files/raw/we", &bytes, None)
            )
            .await
            .0,
            StatusCode::FORBIDDEN
        );
        // Refused uploads leave nothing on disk.
        assert!(!root.join(&alice.account_id).exists());

        let (status, _, receipt) = send(
            &router,
            signed(&alice, &pair, "POST", &own_path, &bytes, None),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let receipt = json(&receipt);
        assert_eq!(receipt["size_bytes"], 100);
        assert_eq!(receipt["sha256"], sha256_hex(&bytes));
        let file_id = receipt["file_id"].as_str().unwrap().to_string();
        let path = format!("/v1/files/{file_id}");

        let (status, headers, body) =
            send(&router, signed(&alice, &pair, "GET", &path, b"", None)).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(headers["content-type"], "application/octet-stream");
        assert_eq!(headers["cache-control"], "private, no-store");
        assert_eq!(headers["x-content-type-options"], "nosniff");
        assert_eq!(headers["accept-ranges"], "bytes");
        assert_eq!(headers["content-length"], "100");
        assert_eq!(body.unwrap(), bytes);

        for (range, start, end) in [
            ("bytes=10-", 10, 99),
            ("bytes=0-0", 0, 0),
            ("bytes=-5", 95, 99),
            ("bytes=40-49", 40, 49),
        ] {
            let (status, headers, body) = send(
                &router,
                signed(&alice, &pair, "GET", &path, b"", Some(range)),
            )
            .await;
            assert_eq!(status, StatusCode::PARTIAL_CONTENT, "{range}");
            assert_eq!(headers["content-range"], format!("bytes {start}-{end}/100"));
            assert_eq!(headers["content-length"], (end - start + 1).to_string());
            assert_eq!(body.unwrap(), bytes[start..=end].to_vec());
        }
        let (status, headers, _) = send(
            &router,
            signed(&alice, &pair, "GET", &path, b"", Some("bytes=100-")),
        )
        .await;
        assert_eq!(status, StatusCode::RANGE_NOT_SATISFIABLE);
        assert_eq!(headers["content-range"], "bytes */100");
        assert_eq!(
            send(
                &router,
                signed(&bob, &bob_pair, "GET", &path, b"", Some("bytes=0-9"))
            )
            .await
            .0,
            StatusCode::NOT_FOUND
        );

        // Same size, other bytes: the whole response stops short; a range only checks the size.
        let blob = broker.file_path(&alice.account_id, &alice.account_id, None, &file_id);
        std::fs::write(&blob, vec![9_u8; 100]).unwrap();
        let (status, _, body) = send(&router, signed(&alice, &pair, "GET", &path, b"", None)).await;
        assert_eq!(status, StatusCode::OK);
        assert!(body.is_err(), "a tampered file must not arrive whole");
        assert!(matches!(
            broker.download_file(&alice, &file_id),
            Err(BrokerError::Storage(_))
        ));
        let (status, _, body) = send(
            &router,
            signed(&alice, &pair, "GET", &path, b"", Some("bytes=0-9")),
        )
        .await;
        assert_eq!(status, StatusCode::PARTIAL_CONTENT);
        assert_eq!(body.unwrap(), vec![9_u8; 10]);
        std::fs::write(&blob, vec![9_u8; 99]).unwrap();
        assert_eq!(
            send(&router, signed(&alice, &pair, "GET", &path, b"", None))
                .await
                .0,
            StatusCode::INTERNAL_SERVER_ERROR
        );
        std::fs::remove_file(&blob).unwrap();
        assert_eq!(
            send(&router, signed(&alice, &pair, "GET", &path, b"", None))
                .await
                .0,
            StatusCode::NOT_FOUND
        );

        // The bot's raw route: its own account, never We; then a whole and a ranged read.
        let bot_post = |path: &str, body: Vec<u8>| {
            Request::post(path)
                .header("authorization", format!("Bearer {}", bot.token))
                .header("content-type", "application/octet-stream")
                .body(Body::from(body))
                .unwrap()
        };
        assert_eq!(
            send(&router, bot_post("/v1/bot-api/files/raw/we", bytes.clone()))
                .await
                .0,
            StatusCode::BAD_REQUEST
        );
        let (status, _, receipt) = send(
            &router,
            bot_post(
                &format!("/v1/bot-api/files/raw/{}", bot.account_id),
                bytes.clone(),
            ),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let bot_file = json(&receipt)["file_id"].as_str().unwrap().to_string();
        let (status, _, body) = send(
            &router,
            Request::get(format!("/v1/bot-api/files/{bot_file}"))
                .header("authorization", format!("Bearer {}", bot.token))
                .header("range", "bytes=90-")
                .body(Body::empty())
                .unwrap(),
        )
        .await;
        assert_eq!(status, StatusCode::PARTIAL_CONTENT);
        assert_eq!(body.unwrap(), bytes[90..].to_vec());
        std::fs::remove_dir_all(&root).unwrap();
    }
}
