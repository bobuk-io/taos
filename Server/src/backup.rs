//! `GET /v1/admin/backup` (docs/protocol.md "Backup"): the broker's state as one uncompressed tar
//! stream, made while the broker keeps running — a manifest, a consistent snapshot of the SQLite
//! store and every file of the file store as it is on disk.
//!
//! The snapshot is `VACUUM INTO` on a read-only connection of its own, so the broker's connection
//! (and every request waiting on it) is never held: in WAL mode a reader does not stop the writer.
//! The work runs on the blocking pool, and the archive goes out through a small channel, so neither
//! the snapshot nor the files are ever in memory whole.

use std::fs::File;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::task::{Context, Poll};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::body::{Body, Bytes};
use axum::http::{HeaderValue, header};
use axum::response::{IntoResponse, Response};
use futures_core::Stream;
use ring::rand::{SecureRandom, SystemRandom};
use rusqlite::{Connection, OpenFlags};
use serde::Serialize;
use tokio::sync::mpsc;

use crate::store::{Broker, BrokerError};

/// The archive's layout version, `format` in the manifest.
pub const FORMAT: u32 = 1;
pub const MANIFEST_ENTRY: &str = "manifest.json";
/// The snapshot's name in the archive, whatever `TAO_DB` calls the live database.
pub const DATABASE_ENTRY: &str = "tao-silence.sqlite3";
/// The file store's files go under this folder, by their path below the store's root.
pub const FILES_FOLDER: &str = "files/";
/// Bytes per chunk of the response.
const CHUNK_BYTES: usize = 256 * 1024;
/// Chunks waiting for a slow client: at most this many times `CHUNK_BYTES` are held in memory.
const CHANNEL_CHUNKS: usize = 8;
const BLOCK: usize = 512;
/// How long the snapshot's connection waits for a lock (only WAL recovery takes one from a reader).
const SNAPSHOT_BUSY_TIMEOUT: Duration = Duration::from_secs(30);

/// One backup at a time: `try_start` hands out the only `Running`, and the next one only after it
/// is dropped — by the response body and the thread that writes it, whichever lets go last.
#[derive(Debug, Default)]
pub struct BackupGate(AtomicBool);

impl BackupGate {
    pub fn try_start(self: &Arc<Self>) -> Option<Arc<Running>> {
        self.0
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .ok()?;
        Some(Arc::new(Running(Arc::clone(self))))
    }

    pub fn is_running(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

#[derive(Debug)]
pub struct Running(Arc<BackupGate>);

impl Drop for Running {
    fn drop(&mut self) {
        (self.0).0.store(false, Ordering::Release);
    }
}

/// The archive's first entry. `files` and `files_bytes` count what the file store held when it was
/// listed; a file deleted after that is left out of the archive.
#[derive(Debug, Serialize)]
pub struct Manifest {
    pub format: u32,
    pub created_at_ms: i64,
    pub schema: i64,
    pub db_bytes: u64,
    pub files: u64,
    pub files_bytes: u64,
}

/// The database snapshot on disk next to the live database, removed when dropped: once it has been
/// streamed, when making or streaming it fails, or when the client goes away.
#[derive(Debug)]
struct Snapshot {
    path: PathBuf,
}

impl Drop for Snapshot {
    fn drop(&mut self) {
        if let Err(error) = std::fs::remove_file(&self.path)
            && error.kind() != io::ErrorKind::NotFound
        {
            eprintln!(
                "backup: could not delete the snapshot {}: {error}",
                self.path.display()
            );
        }
    }
}

#[derive(Debug)]
struct StoreFile {
    /// Its name in the archive, `files/<path below the store's root>`.
    name: String,
    path: PathBuf,
    size: u64,
    modified: u64,
}

/// A backup ready to stream: the snapshot is made and the file store listed.
#[derive(Debug)]
pub struct Prepared {
    manifest: Manifest,
    snapshot: Snapshot,
    files: Vec<StoreFile>,
}

impl Prepared {
    pub fn manifest(&self) -> &Manifest {
        &self.manifest
    }
}

fn storage(error: impl std::fmt::Display) -> BrokerError {
    BrokerError::Storage(format!("backup: {error}"))
}

fn random_hex() -> String {
    let mut bytes = [0u8; 8];
    SystemRandom::new().fill(&mut bytes).expect("OS randomness");
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// Snapshots the database and lists the file store; blocking, so it runs on the blocking pool. The
/// database goes first: a file uploaded after the snapshot is in the archive without its row, which
/// is harmless, while a row whose file was listed before the upload would point at nothing.
pub fn prepare(broker: &Broker) -> Result<Prepared, BrokerError> {
    let database = broker
        .database_path()
        .ok_or_else(|| storage("this broker keeps no database file"))?;
    let created_at_ms = crate::clock::unix_millis();
    let snapshot = snapshot_database(database)?;
    let schema = schema_version(&snapshot.path)?;
    let db_bytes = std::fs::metadata(&snapshot.path).map_err(storage)?.len();
    let files = list_files(broker.file_root())?;
    Ok(Prepared {
        manifest: Manifest {
            format: FORMAT,
            created_at_ms,
            schema,
            db_bytes,
            files: files.len() as u64,
            files_bytes: files.iter().map(|file| file.size).sum(),
        },
        snapshot,
        files,
    })
}

/// The prefix of snapshot files next to `database`: `<database name>.backup-`.
fn snapshot_prefix(database: &Path) -> Result<String, BrokerError> {
    let name = database
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or_else(|| storage("the database path has no file name"))?;
    Ok(format!("{name}.backup-"))
}

/// `VACUUM INTO` a new file beside the database (the same volume), from a read-only connection of
/// its own. Snapshots a broker that stopped mid-backup left behind are removed first: only one
/// backup runs at a time, so any that exists is stale.
fn snapshot_database(database: &Path) -> Result<Snapshot, BrokerError> {
    let folder = database
        .parent()
        .filter(|folder| !folder.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let prefix = snapshot_prefix(database)?;
    remove_stale_snapshots(folder, &prefix);
    let snapshot = Snapshot {
        path: folder.join(format!("{prefix}{}.tmp", random_hex())),
    };
    let target = snapshot
        .path
        .to_str()
        .ok_or_else(|| storage("the database path is not UTF-8"))?;
    // Made empty and owner-only first, whatever the umask: `VACUUM INTO` fills an empty file and
    // keeps its mode, and the snapshot holds everything the database does.
    create_private_file(&snapshot.path).map_err(storage)?;
    let source = Connection::open_with_flags(
        database,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(storage)?;
    source
        .busy_timeout(SNAPSHOT_BUSY_TIMEOUT)
        .map_err(storage)?;
    source
        .execute("VACUUM INTO ?1", [target])
        .map_err(storage)?;
    Ok(snapshot)
}

/// A new, empty file only its owner reads and writes (0600 on Unix).
fn create_private_file(path: &Path) -> io::Result<()> {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path).map(drop)
}

fn remove_stale_snapshots(folder: &Path, prefix: &str) {
    let Ok(entries) = std::fs::read_dir(folder) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        if name.starts_with(prefix) && name.contains(".tmp") {
            match std::fs::remove_file(entry.path()) {
                Ok(()) => eprintln!("backup: removed the stale snapshot {name}"),
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => {
                    eprintln!("backup: could not remove the stale snapshot {name}: {error}")
                }
            }
        }
    }
}

/// The snapshot's `user_version`, read from its header (bytes 60..64, big-endian), which also
/// checks that the file is an SQLite database.
fn schema_version(path: &Path) -> Result<i64, BrokerError> {
    let mut head = [0u8; 100];
    File::open(path)
        .and_then(|mut file| file.read_exact(&mut head))
        .map_err(storage)?;
    if &head[..16] != b"SQLite format 3\0" {
        return Err(storage("the snapshot is not an SQLite database"));
    }
    Ok(i64::from(i32::from_be_bytes([
        head[60], head[61], head[62], head[63],
    ])))
}

/// Every regular file below `root`, by name. Files still being uploaded (`*.tmp`, published by a
/// hard link once complete) and symbolic links are left out; an entry that vanishes while the
/// store is walked is skipped. A store that does not exist yet is empty.
fn list_files(root: &Path) -> Result<Vec<StoreFile>, BrokerError> {
    let vanished = |error: &io::Error| error.kind() == io::ErrorKind::NotFound;
    let mut files = Vec::new();
    let mut folders = vec![(root.to_path_buf(), String::new())];
    while let Some((folder, relative)) = folders.pop() {
        let entries = match std::fs::read_dir(&folder) {
            Ok(entries) => entries,
            Err(error) if vanished(&error) => continue,
            Err(error) => return Err(storage(format!("{}: {error}", folder.display()))),
        };
        for entry in entries {
            let entry = match entry {
                Ok(entry) => entry,
                Err(error) if vanished(&error) => continue,
                Err(error) => return Err(storage(error)),
            };
            let file_name = entry.file_name();
            let Some(name) = file_name.to_str() else {
                eprintln!(
                    "backup: skipped a file whose name is not UTF-8: {:?}",
                    entry.path()
                );
                continue;
            };
            let path = if relative.is_empty() {
                name.to_string()
            } else {
                format!("{relative}/{name}")
            };
            let kind = match entry.file_type() {
                Ok(kind) => kind,
                Err(error) if vanished(&error) => continue,
                Err(error) => return Err(storage(error)),
            };
            if kind.is_dir() {
                folders.push((entry.path(), path));
            } else if kind.is_file() && !name.ends_with(".tmp") {
                let metadata = match entry.metadata() {
                    Ok(metadata) => metadata,
                    Err(error) if vanished(&error) => continue,
                    Err(error) => return Err(storage(error)),
                };
                files.push(StoreFile {
                    name: format!("{FILES_FOLDER}{path}"),
                    path: entry.path(),
                    size: metadata.len(),
                    modified: metadata.modified().map(unix_seconds).unwrap_or(0),
                });
            }
        }
    }
    files.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(files)
}

fn unix_seconds(time: SystemTime) -> u64 {
    time.duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

/// The `200` response: the archive streams from a blocking thread through a bounded channel.
/// `running` is held by both ends, so the next backup may start only when the body is done (sent
/// or dropped with its client) and the thread has stopped writing.
pub fn response(prepared: Prepared, running: Arc<Running>) -> Response {
    let (sender, receiver) = mpsc::channel(CHANNEL_CHUNKS);
    let filename = format!("tao-silence-backup-{}.tar", prepared.manifest.created_at_ms);
    let writer_running = Arc::clone(&running);
    tokio::task::spawn_blocking(move || {
        let _running = writer_running;
        let started = Instant::now();
        let (db_bytes, listed) = (prepared.manifest.db_bytes, prepared.manifest.files);
        let mut out = ChannelWriter {
            sender,
            buffer: Vec::with_capacity(CHUNK_BYTES),
        };
        match write_archive(prepared, &mut out) {
            Ok(written) => println!(
                "backup: sent {db_bytes} bytes of database and {written} of {listed} files in {:.1}s",
                started.elapsed().as_secs_f64()
            ),
            Err(error) if error.kind() == io::ErrorKind::BrokenPipe => {
                eprintln!("backup: the client went away");
            }
            Err(error) => {
                eprintln!("backup: failed: {error}");
                // The body ends with an error, which aborts the response: the client never takes a
                // cut-short archive for a complete one.
                let _ = out.sender.blocking_send(Err(error));
            }
        }
    });
    let mut response = Body::from_stream(Chunks {
        receiver,
        _running: running,
    })
    .into_response();
    let headers = response.headers_mut();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/x-tar"),
    );
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    if let Ok(value) = HeaderValue::from_str(&format!("attachment; filename=\"{filename}\"")) {
        headers.insert(header::CONTENT_DISPOSITION, value);
    }
    response
}

/// The response body: the chunks the writing thread sends.
struct Chunks {
    receiver: mpsc::Receiver<io::Result<Bytes>>,
    _running: Arc<Running>,
}

impl Stream for Chunks {
    type Item = io::Result<Bytes>;

    fn poll_next(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        self.receiver.poll_recv(context)
    }
}

/// Collects writes into `CHUNK_BYTES` chunks and hands each to the response; the write fails with
/// `BrokenPipe` once the response has been dropped.
struct ChannelWriter {
    sender: mpsc::Sender<io::Result<Bytes>>,
    buffer: Vec<u8>,
}

impl ChannelWriter {
    fn send(&mut self) -> io::Result<()> {
        let chunk = std::mem::replace(&mut self.buffer, Vec::with_capacity(CHUNK_BYTES));
        self.sender
            .blocking_send(Ok(Bytes::from(chunk)))
            .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "the client went away"))
    }
}

impl Write for ChannelWriter {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        let taken = (CHUNK_BYTES - self.buffer.len()).min(data.len());
        self.buffer.extend_from_slice(&data[..taken]);
        if self.buffer.len() == CHUNK_BYTES {
            self.send()?;
        }
        Ok(taken)
    }

    fn flush(&mut self) -> io::Result<()> {
        if !self.buffer.is_empty() {
            self.send()?;
        }
        Ok(())
    }
}

/// Writes the whole archive and returns how many store files it holds. The snapshot is deleted as
/// soon as it has been copied out (or on the first error).
fn write_archive(prepared: Prepared, out: &mut impl Write) -> io::Result<u64> {
    let Prepared {
        manifest,
        snapshot,
        files,
    } = prepared;
    let created_at = u64::try_from(manifest.created_at_ms / 1000).unwrap_or(0);
    let json = serde_json::to_vec(&manifest).map_err(io::Error::other)?;
    write_entry(
        out,
        MANIFEST_ENTRY,
        &mut json.as_slice(),
        json.len() as u64,
        created_at,
    )?;
    let mut database = File::open(&snapshot.path)?;
    write_entry(
        out,
        DATABASE_ENTRY,
        &mut database,
        manifest.db_bytes,
        created_at,
    )?;
    drop(database);
    drop(snapshot);
    let mut written = 0;
    for file in files {
        let mut disk = match File::open(&file.path) {
            Ok(disk) => disk,
            // Deleted since the store was listed.
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        write_entry(out, &file.name, &mut disk, file.size, file.modified)?;
        written += 1;
    }
    out.write_all(&[0u8; 2 * BLOCK])?;
    out.flush()?;
    Ok(written)
}

/// One archive entry of `size` bytes from `content`. Content shorter than `size` (a file truncated
/// since it was listed) is padded with zeros, so the archive stays readable.
fn write_entry(
    out: &mut impl Write,
    name: &str,
    content: &mut impl Read,
    size: u64,
    modified: u64,
) -> io::Result<()> {
    write_header(out, name, size, modified)?;
    let copied = io::copy(&mut content.take(size), out)?;
    if copied < size {
        eprintln!("backup: {name} is shorter than when it was listed; padded with zeros");
        io::copy(&mut io::repeat(0).take(size - copied), out)?;
    }
    write_padding(out, size)
}

fn write_padding(out: &mut impl Write, size: u64) -> io::Result<()> {
    let padding = (BLOCK - (size % BLOCK as u64) as usize) % BLOCK;
    out.write_all(&[0u8; BLOCK][..padding])
}

/// A ustar header for a regular file; a path ustar cannot hold (over 100 bytes after splitting off
/// a prefix of up to 155) is carried by a pax extended header before it.
fn write_header(out: &mut impl Write, name: &str, size: u64, modified: u64) -> io::Result<()> {
    let (prefix, short) = match split_path(name) {
        Some(split) => split,
        None => {
            let record = pax_record("path", name);
            let pax_name = format!(
                "PaxHeaders/{}",
                truncated(name.rsplit('/').next().unwrap_or(name), 89)
            );
            out.write_all(&header_block(
                "",
                &pax_name,
                record.len() as u64,
                modified,
                b'x',
            ))?;
            out.write_all(&record)?;
            write_padding(out, record.len() as u64)?;
            ("", truncated(name, 100))
        }
    };
    out.write_all(&header_block(prefix, short, size, modified, b'0'))
}

/// `(prefix, name)` for ustar's two path fields, when the path fits them.
fn split_path(path: &str) -> Option<(&str, &str)> {
    if path.len() <= 100 {
        return Some(("", path));
    }
    path.match_indices('/')
        .map(|(at, _)| (&path[..at], &path[at + 1..]))
        .find(|(prefix, name)| prefix.len() <= 155 && !name.is_empty() && name.len() <= 100)
}

/// At most `bytes` bytes of `text`, cut at a character boundary.
fn truncated(text: &str, bytes: usize) -> &str {
    let mut end = text.len().min(bytes);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

/// One pax record, `"<length> <key>=<value>\n"`, whose length counts itself.
fn pax_record(key: &str, value: &str) -> Vec<u8> {
    let body = format!(" {key}={value}\n");
    let mut length = body.len() + 1;
    while length != body.len() + length.to_string().len() {
        length = body.len() + length.to_string().len();
    }
    format!("{length}{body}").into_bytes()
}

fn header_block(prefix: &str, name: &str, size: u64, modified: u64, kind: u8) -> [u8; BLOCK] {
    let mut block = [0u8; BLOCK];
    block[..name.len()].copy_from_slice(name.as_bytes());
    octal(&mut block[100..108], 0o644);
    octal(&mut block[108..116], 0);
    octal(&mut block[116..124], 0);
    if size < 1 << 33 {
        octal(&mut block[124..136], size);
    } else {
        // Over 11 octal digits: base-256, which GNU tar, bsdtar and Python read.
        block[124] = 0x80;
        block[128..136].copy_from_slice(&size.to_be_bytes());
    }
    octal(&mut block[136..148], modified.min((1 << 33) - 1));
    block[148..156].fill(b' ');
    block[156] = kind;
    block[257..263].copy_from_slice(b"ustar\0");
    block[263..265].copy_from_slice(b"00");
    block[345..345 + prefix.len()].copy_from_slice(prefix.as_bytes());
    let checksum: u32 = block.iter().map(|&byte| u32::from(byte)).sum();
    block[148..156].copy_from_slice(format!("{checksum:06o}\0 ").as_bytes());
    block
}

/// A NUL-terminated octal number filling `field`.
fn octal(field: &mut [u8], value: u64) {
    let digits = field.len() - 1;
    field[..digits].copy_from_slice(format!("{value:0digits$o}").as_bytes());
    field[digits] = 0;
}

/// The entries of an uncompressed tar, in order, as `(path, content)`; panics on anything this
/// module would not write. For the tests here and in `crate::http`.
#[cfg(test)]
pub(crate) fn read_tar(archive: &[u8]) -> Vec<(String, Vec<u8>)> {
    fn text(field: &[u8]) -> String {
        let end = field
            .iter()
            .position(|&byte| byte == 0)
            .unwrap_or(field.len());
        String::from_utf8(field[..end].to_vec()).expect("UTF-8 path")
    }
    fn number(field: &[u8]) -> u64 {
        if field[0] & 0x80 != 0 {
            return field[1..]
                .iter()
                .fold(0, |value, &byte| (value << 8) | u64::from(byte));
        }
        u64::from_str_radix(text(field).trim(), 8).expect("octal number")
    }
    assert_eq!(archive.len() % BLOCK, 0, "the archive is whole blocks");
    let mut entries = Vec::new();
    let mut pax_path = None;
    let mut at = 0;
    loop {
        let block = &archive[at..at + BLOCK];
        at += BLOCK;
        if block.iter().all(|&byte| byte == 0) {
            assert!(
                archive[at..at + BLOCK].iter().all(|&byte| byte == 0),
                "two zero blocks end it"
            );
            assert_eq!(at + BLOCK, archive.len(), "nothing after the end");
            return entries;
        }
        let checksum: u32 = block
            .iter()
            .enumerate()
            .map(|(index, &byte)| {
                u32::from(if (148..156).contains(&index) {
                    b' '
                } else {
                    byte
                })
            })
            .sum();
        assert_eq!(
            number(&block[148..156]),
            u64::from(checksum),
            "header checksum"
        );
        assert_eq!(&block[257..265], b"ustar\x0000", "ustar magic and version");
        let size = number(&block[124..136]) as usize;
        let content = archive[at..at + size].to_vec();
        at += size.div_ceil(BLOCK) * BLOCK;
        match block[156] {
            b'x' => {
                let record = String::from_utf8(content).unwrap();
                let (length, rest) = record.split_once(' ').unwrap();
                assert_eq!(length.parse::<usize>().unwrap(), record.len());
                let path = rest
                    .strip_prefix("path=")
                    .unwrap()
                    .strip_suffix('\n')
                    .unwrap();
                pax_path = Some(path.to_string());
            }
            b'0' => {
                let prefix = text(&block[345..500]);
                let name = text(&block[..100]);
                let path = pax_path.take().unwrap_or(if prefix.is_empty() {
                    name
                } else {
                    format!("{prefix}/{name}")
                });
                entries.push((path, content));
            }
            other => panic!("unexpected entry type {other}"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn folder(name: &str) -> PathBuf {
        let folder = std::env::temp_dir().join(format!("tao-backup-{name}-{}", random_hex()));
        std::fs::create_dir_all(&folder).unwrap();
        folder
    }

    fn archive_of(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut archive = Vec::new();
        for (name, content) in entries {
            write_entry(
                &mut archive,
                name,
                &mut &content[..],
                content.len() as u64,
                1_700_000_000,
            )
            .unwrap();
        }
        archive.extend_from_slice(&[0u8; 2 * BLOCK]);
        archive
    }

    #[test]
    fn tar_entries_round_trip_with_long_paths() {
        let deep = format!("files/{}/{}", "a".repeat(140), "b".repeat(90));
        let endless = format!("files/{}", "c".repeat(300));
        let unicode = format!("files/{}", "é".repeat(80));
        let block_sized = vec![7u8; BLOCK];
        let entries: Vec<(&str, &[u8])> = vec![
            ("manifest.json", b"{}"),
            ("files/a/saved/0123.enc", &[]),
            (&deep, b"deep"),
            (&endless, b"endless"),
            (&unicode, b"unicode"),
            ("block", &block_sized),
        ];
        let archive = archive_of(&entries);
        let read = read_tar(&archive);
        assert_eq!(read.len(), entries.len());
        for ((name, content), (read_name, read_content)) in entries.iter().zip(&read) {
            assert_eq!(read_name, name);
            assert_eq!(read_content.as_slice(), *content);
        }
        // The deep path fits ustar's prefix and name; the endless one needs pax.
        assert_eq!(split_path(&deep).unwrap().1, "b".repeat(90));
        assert!(split_path(&endless).is_none());
    }

    #[test]
    fn pax_records_count_their_own_length() {
        for value in ["", "x", &"y".repeat(85), &"z".repeat(1000)] {
            let record = pax_record("path", value);
            let text = String::from_utf8(record.clone()).unwrap();
            let (length, _) = text.split_once(' ').unwrap();
            assert_eq!(length.parse::<usize>().unwrap(), record.len(), "{value:?}");
        }
    }

    #[test]
    fn sizes_over_eight_gib_are_base_256() {
        let size = 10 * (1u64 << 30);
        let block = header_block("", "big", size, 0, b'0');
        assert_eq!(block[124], 0x80);
        assert_eq!(&block[128..136], &size.to_be_bytes());
        let small = header_block("", "small", 0o777, 0, b'0');
        assert_eq!(&small[124..136], b"00000000777\0");
    }

    #[test]
    fn listing_skips_uploads_in_progress_and_a_missing_store_is_empty() {
        let root = folder("list");
        assert!(list_files(&root.join("nothing")).unwrap().is_empty());
        std::fs::create_dir_all(root.join("acct/saved")).unwrap();
        std::fs::write(root.join("acct/saved/one.enc"), [1; 10]).unwrap();
        std::fs::write(root.join("acct/saved/two.enc.0123.tmp"), [2; 5]).unwrap();
        std::fs::write(root.join("top"), [3; 3]).unwrap();
        let files = list_files(&root).unwrap();
        let names: Vec<_> = files
            .iter()
            .map(|file| (file.name.as_str(), file.size))
            .collect();
        assert_eq!(names, [("files/acct/saved/one.enc", 10), ("files/top", 3)]);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn the_snapshot_is_deleted_when_the_client_goes_away_and_stale_ones_on_the_next_backup() {
        let root = folder("snapshot");
        let database = root.join("tao.sqlite3");
        let broker = Broker::new_persistent(&database).unwrap();
        let stale = root.join("tao.sqlite3.backup-dead.tmp");
        std::fs::write(&stale, b"left by a crash").unwrap();
        let snapshots = || {
            std::fs::read_dir(&root)
                .unwrap()
                .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
                .filter(|name| name.contains(".backup-"))
                .collect::<Vec<_>>()
        };

        let prepared = prepare(&broker).unwrap();
        assert!(!stale.exists());
        assert_eq!(snapshots().len(), 1);
        // The snapshot holds everything the database does: only the broker's user reads it.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt as _;
            let mode = std::fs::metadata(root.join(&snapshots()[0])).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600, "{mode:o}");
        }
        let live: i64 = Connection::open(&database)
            .unwrap()
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .unwrap();
        assert_eq!(prepared.manifest().schema, live);
        let (sender, receiver) = mpsc::channel(1);
        drop(receiver);
        let mut out = ChannelWriter {
            sender,
            buffer: Vec::new(),
        };
        let error = write_archive(prepared, &mut out).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::BrokenPipe);
        assert!(snapshots().is_empty());

        // Never sent at all: dropping it deletes the snapshot too.
        drop(prepare(&broker).unwrap());
        assert!(snapshots().is_empty());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn the_gate_lets_one_backup_run_until_every_holder_lets_go() {
        let gate = Arc::new(BackupGate::default());
        let running = gate.try_start().unwrap();
        assert!(gate.try_start().is_none());
        let writer = Arc::clone(&running);
        drop(running);
        assert!(gate.is_running());
        drop(writer);
        assert!(!gate.is_running());
        assert!(gate.try_start().is_some());
    }
}
