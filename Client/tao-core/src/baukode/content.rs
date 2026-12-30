//! What the bytes of a figure mean: any text, and a few links written shorter
//! (`Baukode/src/content.js`).

use sha2::{Digest, Sha256};

use super::BaukodeError;
use super::codec::{self, Decoded, Figure, Format, Sizing};

const CONTACT: u8 = 0;
const INVITE: u8 = 1;
const TRANSFER: u8 = 2;
const SAFETY: u8 = 3;
const TEXT: u8 = 4;
const SHORT: u8 = 5;

/// What a figure holds. It says how the text was written and nothing about who wrote it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Contact,
    Invite,
    Transfer,
    Safety,
    Text,
}

impl Kind {
    fn of(number: u8) -> Option<Self> {
        Some(match number {
            CONTACT => Self::Contact,
            INVITE => Self::Invite,
            TRANSFER => Self::Transfer,
            SAFETY => Self::Safety,
            TEXT | SHORT => Self::Text,
            _ => return None,
        })
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::Contact => "contact",
            Self::Invite => "invite",
            Self::Transfer => "transfer",
            Self::Safety => "safety",
            Self::Text => "text",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Content {
    pub kind: Kind,
    pub text: String,
    /// The server mark of a contact code.
    pub mark: Option<u8>,
}

// --- groups of six bits, and large numbers ---

const URL64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
const BASE62: &[u8] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
const DIGITS: &[u8] = b"0123456789";

fn place(alphabet: &[u8], byte: u8) -> Option<u8> {
    alphabet.iter().position(|&c| c == byte).map(|at| at as u8)
}

/// Values 0..63, the first in the highest bits; the last byte is filled with zeros.
fn pack_six(values: impl ExactSizeIterator<Item = u8>) -> Vec<u8> {
    let mut out = vec![0; (values.len() * 6).div_ceil(8)];
    for (i, value) in values.enumerate() {
        let (at, shifted) = (i * 6 / 8, u16::from(value) << (10 - (i * 6 % 8)));
        out[at] |= (shifted >> 8) as u8;
        if shifted & 255 != 0 {
            out[at + 1] |= shifted as u8;
        }
    }
    out
}

/// Bits behind the end of `bytes` are zeros.
fn unpack_six(bytes: &[u8], count: usize) -> impl Iterator<Item = u8> {
    let byte = |at: usize| u16::from(bytes.get(at).copied().unwrap_or(0));
    (0..count).map(move |i| {
        let at = i * 6 / 8;
        (((byte(at) << 8 | byte(at + 1)) >> (10 - (i * 6 % 8))) & 63) as u8
    })
}

/// Of base64url characters.
fn pack64(text: &[u8]) -> Vec<u8> {
    pack_six(text.iter().map(|&c| place(URL64, c).unwrap_or(0)))
}

fn unpack64(bytes: &[u8], length: usize) -> String {
    unpack_six(bytes, length).map(|v| char::from(URL64[v as usize])).collect()
}

/// A whole number written in the digits of `alphabet`, as `size` bytes, highest first; `None` if larger.
fn pack_number(text: &[u8], alphabet: &[u8], size: usize) -> Option<Vec<u8>> {
    let mut out = vec![0u8; size];
    for &digit in text {
        let mut carry = u32::from(place(alphabet, digit)?);
        for byte in out.iter_mut().rev() {
            carry += u32::from(*byte) * alphabet.len() as u32;
            *byte = carry as u8;
            carry >>= 8;
        }
        if carry != 0 {
            return None;
        }
    }
    Some(out)
}

pub(super) fn unpack_number(bytes: &[u8], alphabet: &[u8]) -> String {
    let mut number = bytes.to_vec();
    let mut out = Vec::new();
    while number.iter().any(|&byte| byte != 0) {
        let mut rest = 0;
        for byte in &mut number {
            rest = rest * 256 + usize::from(*byte);
            *byte = (rest / alphabet.len()) as u8;
            rest %= alphabet.len();
        }
        out.push(char::from(alphabet[rest]));
    }
    if out.is_empty() {
        out.push(char::from(alphabet[0]));
    }
    out.iter().rev().collect()
}

// --- parts of links ---

fn is_url64(text: &[u8]) -> bool {
    text.iter().all(|&c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
}

/// 1 to 64 base64url characters: a length byte and six bits a character. Bit 7 of the length says
/// that the bits behind the last whole byte are zeros and are left out.
fn pack_token(text: &[u8]) -> Option<Vec<u8>> {
    if !(1..=64).contains(&text.len()) || !is_url64(text) {
        return None;
    }
    let (packed, whole) = (pack64(text), text.len() * 6 / 8);
    let left_out = packed.get(whole).is_none_or(|&byte| byte == 0);
    let mut out = vec![text.len() as u8 | if left_out { 0x80 } else { 0 }];
    out.extend(if left_out { &packed[..whole] } else { &packed[..] });
    Some(out)
}

/// `http(s)://host[:port]` as scheme is http, host, port (0: none).
fn split_origin(origin: &[u8]) -> Option<(bool, &[u8], u16)> {
    let (http, rest) = match origin.strip_prefix(b"https://") {
        Some(rest) => (false, rest),
        None => (true, origin.strip_prefix(b"http://")?),
    };
    let end = if rest.first() == Some(&b'[') {
        let end = rest.iter().position(|&c| c == b']')?;
        if end < 2 || !rest[1..end].iter().all(|&c| c.is_ascii_hexdigit() || c == b':' || c == b'.') {
            return None;
        }
        end + 1
    } else {
        rest.iter().position(|&c| !(c.is_ascii_alphanumeric() || b"._-".contains(&c))).unwrap_or(rest.len())
    };
    let (host, port) = rest.split_at(end);
    if host.is_empty() {
        return None;
    }
    if port.is_empty() {
        return Some((http, host, 0));
    }
    let digits = port.strip_prefix(b":")?;
    if !(1..=5).contains(&digits.len()) || digits[0] == b'0' || !digits.iter().all(u8::is_ascii_digit) {
        return None;
    }
    let port = digits.iter().fold(0u32, |sum, &c| sum * 10 + u32::from(c - b'0'));
    Some((http, host, u16::try_from(port).ok()?))
}

/// An origin: form * 64 + length, then the name. Form 0: https, host; 1: https, host, port; 2: http,
/// host, port (0: none); 3: the whole origin in ASCII. In forms 0-2 the host's characters take six
/// bits each, `_` standing for `.`; the port two bytes. `None` when the origin has no short form.
fn pack_origin(origin: &[u8]) -> Option<Vec<u8>> {
    let (http, host, port) = split_origin(origin)?;
    let plain = host.iter().all(|&c| c.is_ascii_alphanumeric() || c == b'.' || c == b'-');
    let name = if plain { host } else { origin };
    if name.len() > 63 {
        return None;
    }
    let length = name.len() as u8;
    if !plain {
        return Some([&[192 | length], name].concat());
    }
    let form = if http { 2 } else { u8::from(port != 0) };
    let mut out = vec![(form << 6) | length];
    out.extend(pack64(&host.iter().map(|&c| if c == b'.' { b'_' } else { c }).collect::<Vec<_>>()));
    if form != 0 {
        out.extend(port.to_be_bytes());
    }
    Some(out)
}

fn percent(text: &[u8]) -> String {
    let mut out = String::new();
    for &c in text {
        if c.is_ascii_alphanumeric() || b"._~-".contains(&c) {
            out.push(char::from(c));
        } else {
            out.push_str(&format!("%{c:02X}"));
        }
    }
    out
}

fn unpercent(text: &[u8]) -> Vec<u8> {
    let digit = |at: usize| text.get(at).and_then(|&c| char::from(c).to_digit(16));
    let mut out = Vec::new();
    let mut at = 0;
    while at < text.len() {
        if let (b'%', Some(high), Some(low)) = (text[at], digit(at + 1), digit(at + 2)) {
            out.push((high * 16 + low) as u8);
            at += 3;
        } else {
            out.push(text[at]);
            at += 1;
        }
    }
    out
}

/// The parts of a link that match one of the four patterns, packed; `None` when none does.
fn link_parts(text: &str, mark: u8) -> Option<(u8, Vec<u8>)> {
    let link = text.strip_prefix("taos://")?;
    let bytes_32 = |text: &str| (text.len() == 43 && is_url64(text.as_bytes())).then(|| pack64(text.as_bytes())[..32].to_vec());
    if let Some(code) = link.strip_prefix("contact-bundle/") {
        return (code.len() == 16 && is_url64(code.as_bytes())).then(|| (CONTACT, [vec![mark], pack64(code.as_bytes())].concat()));
    }
    if let Some(query) = link.strip_prefix("invite?server=") {
        let (server, code) = query.split_once('&')?;
        let parts = [pack_origin(&unpercent(server.as_bytes()))?, pack_token(code.strip_prefix("code=")?.as_bytes())?];
        return Some((INVITE, parts.concat()));
    }
    if let Some(query) = link.strip_prefix("link-device?v=2&server=") {
        let mut parts = query.split('&');
        let server = parts.next()?;
        let mut value = |name: &str| parts.next().and_then(|part| part.strip_prefix(name));
        let (id, secret, key) = (value("t=")?, value("s=")?, value("k=")?);
        if parts.next().is_some() {
            return None;
        }
        let parts = [pack_origin(&unpercent(server.as_bytes()))?, pack_token(id.as_bytes())?, bytes_32(secret)?, bytes_32(key)?];
        return Some((TRANSFER, parts.concat()));
    }
    let mut parts = link.strip_prefix("safety-code/")?.split('/');
    let (first, second, digits) = (parts.next()?, parts.next()?, parts.next()?);
    let account = |id: &str| if (1..=43).contains(&id.len()) { pack_number(id.as_bytes(), BASE62, 32) } else { None };
    if parts.next().is_some() || digits.len() != 60 {
        return None;
    }
    Some((SAFETY, [account(first)?, account(second)?, pack_number(digits.as_bytes(), DIGITS, 25)?].concat()))
}

/// The short form of a TaoS link, or `None` when the text is not one or would come back changed.
fn pack_link(text: &str, mark: u8) -> Option<(u8, Vec<u8>)> {
    let (kind, bytes) = link_parts(text, mark)?;
    (unpack_link(kind, &bytes)?.0 == text).then_some((kind, bytes))
}

/// The text and the mark.
fn unpack_link(kind: u8, bytes: &[u8]) -> Option<(String, Option<u8>)> {
    let mut rest = bytes;
    let mut take = |count: usize| {
        let (part, left) = rest.split_at_checked(count)?;
        rest = left;
        Some(part)
    };
    match kind {
        CONTACT => {
            let mark = take(1)?[0];
            Some((format!("taos://contact-bundle/{}", unpack64(take(12)?, 16)), Some(mark)))
        }
        INVITE => {
            let server = unpack_origin(&mut take)?;
            Some((format!("taos://invite?server={}&code={}", percent(&server), unpack_token(&mut take)?), None))
        }
        TRANSFER => {
            let (server, id) = (unpack_origin(&mut take)?, unpack_token(&mut take)?);
            let (secret, key) = (unpack64(take(32)?, 43), unpack64(take(32)?, 43));
            Some((format!("taos://link-device?v=2&server={}&t={id}&s={secret}&k={key}", percent(&server)), None))
        }
        SAFETY => {
            let (first, second) = (unpack_number(take(32)?, BASE62), unpack_number(take(32)?, BASE62));
            Some((format!("taos://safety-code/{first}/{second}/{:0>60}", unpack_number(take(25)?, DIGITS)), None))
        }
        _ => None,
    }
}

fn unpack_token<'a>(take: &mut impl FnMut(usize) -> Option<&'a [u8]>) -> Option<String> {
    let head = take(1)?[0];
    let length = usize::from(head & 127);
    Some(unpack64(take(if head & 128 != 0 { length * 6 / 8 } else { (length * 6).div_ceil(8) })?, length))
}

fn unpack_origin<'a>(take: &mut impl FnMut(usize) -> Option<&'a [u8]>) -> Option<Vec<u8>> {
    let head = take(1)?[0];
    let (form, length) = (head >> 6, usize::from(head & 63));
    if form == 3 {
        return take(length).map(<[u8]>::to_vec);
    }
    let host = unpack64(take((length * 6).div_ceil(8))?, length).replace('_', ".");
    let port = if form != 0 { take(2).map(|p| u16::from_be_bytes([p[0], p[1]]))? } else { 0 };
    let scheme = if form == 2 { "http" } else { "https" };
    Some(if port != 0 { format!("{scheme}://{host}:{port}") } else { format!("{scheme}://{host}") }.into_bytes())
}

// --- any text ---

/// Short text: six bits a character. 0 ends the text, 1-61 are the characters below, 62 is
/// "https://", 63 makes the next letter a capital.
const COMMON: &[u8; 62] = b"\0abcdefghijklmnopqrstuvwxyz0123456789 .,-_/:?&=%#+@!'\"();*~$\n|";
const HTTPS: u8 = 62;
const CAPITAL: u8 = 63;

fn pack_short(text: &str) -> Option<Vec<u8>> {
    let mut values = Vec::new();
    let mut rest = text.as_bytes();
    while let Some((&first, after)) = rest.split_first() {
        if let Some(after) = rest.strip_prefix(b"https://") {
            values.push(HTTPS);
            rest = after;
            continue;
        }
        if first.is_ascii_uppercase() {
            values.push(CAPITAL);
        }
        values.push(place(COMMON, first.to_ascii_lowercase()).filter(|&v| v > 0)?);
        rest = after;
    }
    Some(pack_six(values.into_iter()))
}

fn unpack_short(bytes: &[u8]) -> String {
    let mut out = String::new();
    let mut capital = false;
    for value in unpack_six(bytes, bytes.len() * 8 / 6) {
        match value {
            0 => break,
            CAPITAL => {
                capital = true;
                continue;
            }
            HTTPS => out.push_str("https://"),
            _ => {
                let c = COMMON[value as usize];
                out.push(char::from(if capital { c.to_ascii_uppercase() } else { c }));
            }
        }
        capital = false;
    }
    out
}

/// The kind and the content bytes of a text.
pub(super) fn pack(text: &str, mark: u8) -> Result<(u8, Vec<u8>), BaukodeError> {
    if let Some(link) = pack_link(text, mark) {
        return Ok(link);
    }
    if text.is_empty() {
        return Err(BaukodeError::Empty);
    }
    if text.contains('\0') {
        return Err(BaukodeError::BadText); // zero bytes fill the figure behind the text
    }
    Ok(match pack_short(text) {
        Some(short) if short.len() < text.len() => (SHORT, short),
        _ => (TEXT, text.as_bytes().to_vec()),
    })
}

/// What a figure's bytes say. `bytes` may have zeros behind the content.
pub(super) fn unpack(kind: u8, bytes: &[u8]) -> Option<Content> {
    let (text, mark) = match kind {
        TEXT => {
            let end = bytes.iter().rposition(|&byte| byte != 0).map_or(0, |at| at + 1);
            (String::from_utf8(bytes[..end].to_vec()).ok()?, None)
        }
        SHORT => (unpack_short(bytes), None),
        _ => unpack_link(kind, bytes)?,
    };
    // One text has one spelling: the bytes must be those the encoder writes, and zeros behind them.
    let (same_kind, same) = pack(&text, mark.unwrap_or(0)).ok()?;
    let behind = bytes.strip_prefix(same.as_slice())?;
    (same_kind == kind && behind.iter().all(|&byte| byte == 0)).then_some(Content { kind: Kind::of(kind)?, text, mark })
}

/// One byte that says which server a contact code belongs to: a hint for the message, not a secret.
pub fn server_mark(origin: &str) -> u8 {
    // The white space of JavaScript's `trim`.
    let space = |c: char| (c.is_whitespace() && c != '\u{85}') || c == '\u{feff}';
    let origin = origin.trim_matches(space).to_lowercase();
    Sha256::digest(origin.trim_end_matches('/').as_bytes())[0]
}

/// The figure of any text or link. Only a contact code keeps `mark`, the [`server_mark`] of the
/// contact's server.
pub fn encode(text: &str, sizing: Sizing, mark: u8) -> Result<Figure<Kind>, BaukodeError> {
    let (kind, bytes) = pack(text, mark)?;
    let Figure { width, height, kind, parity, word, cells } = codec::encode_bytes(kind, &bytes, sizing)?;
    Ok(Figure { width, height, kind: Kind::of(kind).unwrap_or(Kind::Text), parity, word, cells })
}

/// Symbols of a grid to its content; see [`codec::decode_bytes`].
pub fn decode(symbols: &[u8], confidence: Option<&[f32]>, format: &Format) -> Option<Decoded<Content>> {
    codec::decode_bytes(symbols, confidence, format, unpack)
}
