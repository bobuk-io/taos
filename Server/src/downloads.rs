//! The app builds an invitation's landing page offers (docs/protocol.md "Invites", "Downloads").
//!
//! TAO_DOWNLOADS_DIR is a directory laid out the way scripts/publish-download.sh writes it:
//! `<platform>/info.json` and the one file it names, for the platforms `mac`, `windows` and
//! `android`. The broker only reads it. A platform is one of those three names and nothing else, the
//! file's name comes only from its `info.json` and must be a plain name inside that platform's
//! folder, and neither may be a symbolic link: no request can reach any other file.

use std::path::{Path, PathBuf};

use axum::body::Body;
use axum::http::{HeaderMap, HeaderName, HeaderValue, StatusCode, header};
use axum::response::{IntoResponse, Response};
use serde_json::Value;
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use tokio_util::io::ReaderStream;

use crate::file_response::{ByteRange, byte_range};

/// The platforms, in the order the lookup lists them.
pub const PLATFORMS: [&str; 3] = ["mac", "windows", "android"];
/// An `info.json` is a line of JSON; anything much bigger is not one.
const INFO_MAX_BYTES: u64 = 64 * 1024;
const FILE_NAME_MAX_LENGTH: usize = 128;
const VALUE_MAX_LENGTH: usize = 64;
/// Bytes read from disk per chunk of the response.
const CHUNK_BYTES: usize = 256 * 1024;

/// TAO_DOWNLOADS_DIR; `None` when unset or empty. A directory that is missing (a volume not mounted
/// yet) is logged and lists nothing until it appears.
pub fn downloads_dir_from_env() -> Option<PathBuf> {
    let value = std::env::var("TAO_DOWNLOADS_DIR").ok()?;
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    let dir = PathBuf::from(value);
    if !dir.is_dir() {
        eprintln!("TAO_DOWNLOADS_DIR is not a directory (yet): {value}");
    }
    Some(dir)
}

/// One platform's build, as its `info.json` describes it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Download {
    pub platform: &'static str,
    /// The file's plain name, as `info.json` names it.
    pub file: String,
    pub path: PathBuf,
    pub version: String,
    pub build: Option<String>,
    pub published_at: Option<String>,
    /// The file's size on disk now.
    pub size: u64,
    /// Lowercase hex, as `info.json` says; `None` when it says nothing usable.
    pub sha256: Option<String>,
}

/// The fixed name of `platform`, or `None` for anything else.
pub fn platform(name: &str) -> Option<&'static str> {
    PLATFORMS.into_iter().find(|platform| *platform == name)
}

/// A file name of letters, digits, `.`, `_`, `-` and `+` that does not start with a dot: no
/// separator, no `..`, nothing hidden.
fn plain_file_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= FILE_NAME_MAX_LENGTH
        && !name.starts_with('.')
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-' | b'+'))
}

/// A short value the page shows (a version, a build, a time): the characters publish-download.sh
/// allows, and `:` for a time.
fn plain_value(value: Option<&Value>) -> Option<String> {
    let text = value?.as_str()?.trim();
    (!text.is_empty()
        && text.len() <= VALUE_MAX_LENGTH
        && text
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-' | b'+' | b':')))
    .then(|| text.to_string())
}

fn sha256_value(value: Option<&Value>) -> Option<String> {
    let text = value?.as_str()?.trim().to_ascii_lowercase();
    (text.len() == 64 && text.bytes().all(|byte| byte.is_ascii_hexdigit())).then_some(text)
}

/// A regular file (not a link, not a folder) and its size.
fn regular_file_size(path: &Path) -> Option<u64> {
    let metadata = std::fs::symlink_metadata(path).ok()?;
    metadata.file_type().is_file().then_some(metadata.len())
}

/// The build of `platform` in `dir`, when its `info.json` is readable, names a plain file that is
/// there, and has a version. Anything else is simply no build.
pub fn find(dir: &Path, platform_name: &str) -> Option<Download> {
    let platform = platform(platform_name)?;
    let folder = dir.join(platform);
    let info_path = folder.join("info.json");
    if regular_file_size(&info_path)? > INFO_MAX_BYTES {
        return None;
    }
    let info: Value = serde_json::from_slice(&std::fs::read(&info_path).ok()?).ok()?;
    let file = info.get("file")?.as_str()?.to_string();
    if !plain_file_name(&file) {
        return None;
    }
    let path = folder.join(&file);
    let size = regular_file_size(&path)?;
    Some(Download {
        platform,
        version: plain_value(info.get("version"))?,
        build: plain_value(info.get("build")),
        published_at: plain_value(info.get("published_at")),
        sha256: sha256_value(info.get("sha256")),
        size,
        path,
        file,
    })
}

/// Every platform's build in `dir`, in [`PLATFORMS`] order.
pub fn list(dir: &Path) -> Vec<Download> {
    PLATFORMS
        .into_iter()
        .filter_map(|platform| find(dir, platform))
        .collect()
}

/// By the file's extension; anything unknown is plain bytes.
pub fn content_type(file: &str) -> &'static str {
    let extension = file
        .rsplit_once('.')
        .map(|(_, extension)| extension.to_ascii_lowercase())
        .unwrap_or_default();
    match extension.as_str() {
        "zip" => "application/zip",
        "apk" => "application/vnd.android.package-archive",
        "dmg" => "application/x-apple-diskimage",
        "msix" => "application/msix",
        _ => "application/octet-stream",
    }
}

/// The build, streamed from disk: the whole file (`200`) or one range of it (`206`), so a broken
/// download of a hundred megabytes resumes. It goes out as an attachment that nobody caches, with
/// no referrer and nothing a browser could run.
pub async fn response(download: &Download, request_headers: &HeaderMap) -> Response {
    let not_found = || {
        (
            StatusCode::NOT_FOUND,
            axum::Json(serde_json::json!({ "error": "not found" })),
        )
            .into_response()
    };
    let mut disk = match tokio::fs::File::open(&download.path).await {
        Ok(disk) => disk,
        Err(_) => return not_found(),
    };
    // The size now, not the listing's: a new build may have replaced the file in between.
    let size = match disk.metadata().await {
        Ok(metadata) if metadata.is_file() => metadata.len(),
        _ => return not_found(),
    };
    let mut headers = HeaderMap::new();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static(content_type(&download.file)),
    );
    // A plain file name (see `plain_file_name`) is a valid quoted header value as it is.
    if let Ok(disposition) =
        HeaderValue::from_str(&format!("attachment; filename=\"{}\"", download.file))
    {
        headers.insert(header::CONTENT_DISPOSITION, disposition);
    }
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    headers.insert(header::REFERRER_POLICY, HeaderValue::from_static("no-referrer"));
    headers.insert(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    headers.insert(
        HeaderName::from_static("content-security-policy"),
        HeaderValue::from_static("sandbox; default-src 'none'"),
    );
    headers.insert(header::ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    let range = byte_range(
        request_headers
            .get(header::RANGE)
            .and_then(|value| value.to_str().ok()),
        size,
    );
    let (status, start, length) = match range {
        ByteRange::Unsatisfiable => {
            headers.insert(
                header::CONTENT_RANGE,
                HeaderValue::from_str(&format!("bytes */{size}")).expect("content range"),
            );
            return (StatusCode::RANGE_NOT_SATISFIABLE, headers).into_response();
        }
        ByteRange::Part { start, end } => (StatusCode::PARTIAL_CONTENT, start, end - start + 1),
        ByteRange::Whole => (StatusCode::OK, 0, size),
    };
    if start > 0 && disk.seek(std::io::SeekFrom::Start(start)).await.is_err() {
        return not_found();
    }
    headers.insert(header::CONTENT_LENGTH, HeaderValue::from(length));
    if status == StatusCode::PARTIAL_CONTENT {
        headers.insert(
            header::CONTENT_RANGE,
            HeaderValue::from_str(&format!("bytes {start}-{}/{size}", start + length - 1))
                .expect("content range"),
        );
    }
    let body = Body::from_stream(ReaderStream::with_capacity(disk.take(length), CHUNK_BYTES));
    (status, headers, body).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "tao-downloads-{name}-{}",
            crate::clock::unix_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn publish(dir: &Path, platform: &str, file: &str, bytes: &[u8], info: &str) {
        let folder = dir.join(platform);
        std::fs::create_dir_all(&folder).unwrap();
        if !file.is_empty() {
            std::fs::write(folder.join(file), bytes).unwrap();
        }
        std::fs::write(folder.join("info.json"), info).unwrap();
    }

    #[test]
    fn file_names_are_plain_names_only() {
        for good in ["TaoS.app.zip", "TaoS.apk", "TaoS-Windows-x64.zip", "a+b_c-1.0"] {
            assert!(plain_file_name(good), "{good}");
        }
        for bad in [
            "", ".", "..", "../x", "x/y", "x\\y", ".hidden", "/etc/passwd", "a b", "a\0b",
            "a%2Fb", &"x".repeat(129),
        ] {
            assert!(!plain_file_name(bad), "{bad}");
        }
        assert_eq!(platform("mac"), Some("mac"));
        for bad in ["ios", "Mac", "../mac", "mac/", "", "linux"] {
            assert_eq!(platform(bad), None, "{bad}");
        }
    }

    #[test]
    fn a_published_build_is_found_and_a_broken_one_is_not() {
        let dir = temp_dir("find");
        let sha = "ab".repeat(32);
        publish(
            &dir,
            "mac",
            "TaoS.app.zip",
            b"zip bytes",
            &format!(
                r#"{{"file": "TaoS.app.zip", "version": "1.4", "build": "212", "revision": "abc",
                   "published_at": "2026-12-07T10:00:00Z", "size": 9, "sha256": "{sha}"}}"#
            ),
        );
        let found = find(&dir, "mac").unwrap();
        assert_eq!(found.file, "TaoS.app.zip");
        assert_eq!(found.version, "1.4");
        assert_eq!(found.build.as_deref(), Some("212"));
        assert_eq!(found.published_at.as_deref(), Some("2026-12-07T10:00:00Z"));
        assert_eq!(found.sha256.as_deref(), Some(sha.as_str()));
        assert_eq!(found.size, 9);
        assert_eq!(found.path, dir.join("mac").join("TaoS.app.zip"));

        // A name that leaves the folder, a missing file, no version, no info at all.
        std::fs::write(dir.join("secret.txt"), b"secret").unwrap();
        publish(&dir, "windows", "", b"", r#"{"file": "../secret.txt", "version": "1"}"#);
        assert_eq!(find(&dir, "windows"), None);
        publish(&dir, "android", "", b"", r#"{"file": "TaoS.apk", "version": "1"}"#);
        assert_eq!(find(&dir, "android"), None);
        publish(&dir, "android", "TaoS.apk", b"apk", r#"{"file": "TaoS.apk"}"#);
        assert_eq!(find(&dir, "android"), None);
        publish(&dir, "android", "TaoS.apk", b"apk", "not json");
        assert_eq!(find(&dir, "android"), None);
        assert_eq!(find(&dir, "../mac"), None);
        assert_eq!(list(&dir).len(), 1);
        assert_eq!(list(&dir.join("missing")), Vec::new());

        // A link is not a file, even to one inside the folder.
        #[cfg(unix)]
        {
            publish(&dir, "windows", "", b"", r#"{"file": "TaoS.zip", "version": "1"}"#);
            std::os::unix::fs::symlink(dir.join("secret.txt"), dir.join("windows").join("TaoS.zip"))
                .unwrap();
            assert_eq!(find(&dir, "windows"), None);
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn content_types_by_extension() {
        assert_eq!(content_type("TaoS.app.zip"), "application/zip");
        assert_eq!(content_type("TaoS.apk"), "application/vnd.android.package-archive");
        assert_eq!(content_type("TaoS"), "application/octet-stream");
        assert_eq!(content_type("TaoS.exe"), "application/octet-stream");
    }
}
