//! Serving an encrypted file (docs/protocol.md "Opaque file transport"): streamed from disk
//! rather than read into memory first, with single byte ranges so a client resumes a broken
//! download instead of starting over.

use std::io::SeekFrom;
use std::pin::Pin;
use std::task::{Context, Poll};

use axum::body::{Body, Bytes};
use axum::http::{HeaderMap, HeaderValue, StatusCode, header};
use axum::response::{IntoResponse, Response};
use futures_core::Stream;
use sha2::{Digest, Sha256};
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use tokio_util::io::ReaderStream;

use crate::store::StoredFile;

/// Bytes read from disk per chunk of the response.
const CHUNK_BYTES: usize = 256 * 1024;

/// What a `Range` header asks of a file of `size` bytes.
#[derive(Debug, PartialEq, Eq)]
pub enum ByteRange {
    /// No range, or one the server ignores (several ranges, another unit, a malformed header).
    Whole,
    /// Bytes `start..=end`, both within the file.
    Part { start: u64, end: u64 },
    /// A range that starts past the end: `416`.
    Unsatisfiable,
}

/// Parses one `Range` header value for a file of `size` bytes (RFC 9110 §14.1.2): `bytes=a-b`,
/// `bytes=a-` and the suffix form `bytes=-n`. Anything else is ignored and the whole file is sent.
pub fn byte_range(value: Option<&str>, size: u64) -> ByteRange {
    let Some(value) = value else {
        return ByteRange::Whole;
    };
    let Some((unit, spec)) = value.trim().split_once('=') else {
        return ByteRange::Whole;
    };
    if !unit.trim().eq_ignore_ascii_case("bytes") || spec.contains(',') {
        return ByteRange::Whole;
    }
    let Some((first, last)) = spec.trim().split_once('-') else {
        return ByteRange::Whole;
    };
    let number = |text: &str| -> Option<u64> {
        (!text.is_empty() && text.bytes().all(|b| b.is_ascii_digit()))
            .then(|| text.parse().ok())
            .flatten()
    };
    let (first, last) = (first.trim(), last.trim());
    if first.is_empty() {
        // `bytes=-n`: the last n bytes.
        return match number(last) {
            None => ByteRange::Whole,
            Some(0) => ByteRange::Unsatisfiable,
            Some(_) if size == 0 => ByteRange::Unsatisfiable,
            Some(suffix) => ByteRange::Part {
                start: size.saturating_sub(suffix),
                end: size - 1,
            },
        };
    }
    let Some(start) = number(first) else {
        return ByteRange::Whole;
    };
    let end = match (last.is_empty(), number(last)) {
        (true, _) => None,
        (false, Some(end)) => Some(end),
        (false, None) => return ByteRange::Whole,
    };
    if start >= size {
        return ByteRange::Unsatisfiable;
    }
    match end {
        Some(end) if end < start => ByteRange::Whole,
        Some(end) => ByteRange::Part {
            start,
            end: end.min(size - 1),
        },
        None => ByteRange::Part {
            start,
            end: size - 1,
        },
    }
}

/// The response for `GET /v1/files/{id}` once the caller may read `file`: the whole file (`200`),
/// one range of it (`206`) or `416`. A whole file is hashed as it streams and the response is cut
/// short if the bytes on disk no longer match their digest, so a client never receives a complete
/// body that differs from what was uploaded; a range is checked against the stored size only,
/// and the client checks the assembled file's digest and authentication tag.
pub async fn file_response(file: StoredFile, request_headers: &HeaderMap) -> Response {
    let range = byte_range(
        request_headers
            .get(header::RANGE)
            .and_then(|value| value.to_str().ok()),
        file.size,
    );
    let mut headers = HeaderMap::new();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/octet-stream"),
    );
    headers.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-store"),
    );
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    headers.insert(header::ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    if range == ByteRange::Unsatisfiable {
        headers.insert(
            header::CONTENT_RANGE,
            HeaderValue::from_str(&format!("bytes */{}", file.size)).expect("content range"),
        );
        return (StatusCode::RANGE_NOT_SATISFIABLE, headers).into_response();
    }
    let mut disk = match tokio::fs::File::open(&file.path).await {
        Ok(disk) => disk,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return crate::http::file_error(crate::store::BrokerError::FileNotFound);
        }
        Err(error) => {
            return crate::http::file_error(crate::store::BrokerError::Storage(error.to_string()));
        }
    };
    let (status, start, length) = match range {
        ByteRange::Part { start, end } => (StatusCode::PARTIAL_CONTENT, start, end - start + 1),
        _ => (StatusCode::OK, 0, file.size),
    };
    if start > 0
        && let Err(error) = disk.seek(SeekFrom::Start(start)).await
    {
        return crate::http::file_error(crate::store::BrokerError::Storage(error.to_string()));
    }
    headers.insert(header::CONTENT_LENGTH, HeaderValue::from(length));
    if status == StatusCode::PARTIAL_CONTENT {
        headers.insert(
            header::CONTENT_RANGE,
            HeaderValue::from_str(&format!(
                "bytes {start}-{}/{}",
                start + length - 1,
                file.size
            ))
            .expect("content range"),
        );
    }
    let chunks = ReaderStream::with_capacity(disk.take(length), CHUNK_BYTES);
    let body = if status == StatusCode::OK {
        Body::from_stream(Verified {
            chunks,
            hasher: Some(Sha256::new()),
            expected: file.sha256,
            remaining: length,
        })
    } else {
        Body::from_stream(chunks)
    };
    (status, headers, body).into_response()
}

/// A whole file's chunks, hashed on the way. The chunk that completes the file is held back until
/// the digest matches; a mismatch (or a file shorter than its size) ends the stream with an error,
/// which aborts the response before its declared length.
struct Verified<S> {
    chunks: S,
    hasher: Option<Sha256>,
    expected: String,
    remaining: u64,
}

impl<S> Stream for Verified<S>
where
    S: Stream<Item = std::io::Result<Bytes>> + Unpin,
{
    type Item = std::io::Result<Bytes>;

    fn poll_next(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        let this = &mut *self;
        match Pin::new(&mut this.chunks).poll_next(context) {
            Poll::Ready(Some(Ok(chunk))) => {
                this.remaining = this.remaining.saturating_sub(chunk.len() as u64);
                if let Some(hasher) = this.hasher.as_mut() {
                    hasher.update(&chunk);
                }
                if this.remaining == 0
                    && let Some(hasher) = this.hasher.take()
                {
                    let digest: String = hasher
                        .finalize()
                        .iter()
                        .map(|byte| format!("{byte:02x}"))
                        .collect();
                    if digest != this.expected {
                        eprintln!("encrypted file integrity check failed while serving it");
                        return Poll::Ready(Some(Err(std::io::Error::other(
                            "encrypted file integrity check failed",
                        ))));
                    }
                }
                Poll::Ready(Some(Ok(chunk)))
            }
            Poll::Ready(None) if this.remaining > 0 => {
                this.remaining = 0;
                Poll::Ready(Some(Err(std::io::Error::other(
                    "encrypted file is shorter than stored",
                ))))
            }
            other => other,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn byte_ranges() {
        let size = 100;
        for (value, expected) in [
            (None, ByteRange::Whole),
            (Some("bytes=0-9"), ByteRange::Part { start: 0, end: 9 }),
            (Some("bytes=10-"), ByteRange::Part { start: 10, end: 99 }),
            (Some("bytes=90-500"), ByteRange::Part { start: 90, end: 99 }),
            (Some("bytes=-10"), ByteRange::Part { start: 90, end: 99 }),
            (Some("bytes=-500"), ByteRange::Part { start: 0, end: 99 }),
            (Some("Bytes = 5 - 6"), ByteRange::Part { start: 5, end: 6 }),
            (Some("bytes=100-"), ByteRange::Unsatisfiable),
            (Some("bytes=-0"), ByteRange::Unsatisfiable),
            (Some("bytes=9-3"), ByteRange::Whole),
            (Some("bytes=0-1,5-6"), ByteRange::Whole),
            (Some("items=0-1"), ByteRange::Whole),
            (Some("bytes=a-b"), ByteRange::Whole),
            (Some("bytes=1-x"), ByteRange::Whole),
            (Some("bytes=-"), ByteRange::Whole),
            (Some("bytes"), ByteRange::Whole),
            (Some("bytes=+1-2"), ByteRange::Whole),
        ] {
            assert_eq!(byte_range(value, size), expected, "{value:?}");
        }
    }
}
