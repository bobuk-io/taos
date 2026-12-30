//! Invitations and account circles (docs/protocol.md "Invites", "Account circles",
//! "Invites and circles").
//!
//! The server admin makes invitations; a new account registers with one when TAO_REGISTRATION is
//! `invite` (or the operator's token registers it), and the invitation's circle becomes the
//! account's. A circle is `member` or `outer`; an account with no row in `account_circles` is a
//! `member`. Only an invitation or the admin sets it: never the account, whatever kind it declares.

use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use ring::aead::{AES_256_GCM, Aad, LessSafeKey, Nonce, UnboundKey};
use ring::digest::{SHA256, digest};
use ring::rand::{SecureRandom, SystemRandom};
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::Value;

use super::{Broker, BrokerError, ensure_account_exists, queries, storage_error};
use crate::protocol::{AccountCircle, Invite, InviteDownload, InviteLookup, InviteUse};

pub const CIRCLE_MEMBER: &str = "member";
pub const CIRCLE_OUTER: &str = "outer";
/// Prefix of a sealed invite token carrying encrypted server URL and invite code.
pub const INVITE_TOKEN_PREFIX: &str = "taos1:";
const INVITE_TOKEN_CONTEXT: &[u8] = b"taos:invite-token:v1";
/// How long an invitation lasts unless the admin says otherwise, and at most (hours).
const INVITE_DEFAULT_HOURS: i64 = 168;
const INVITE_MAX_HOURS: i64 = 720;
const INVITE_MAX_USES: i64 = 50;
const INVITE_LABEL_MAX_LENGTH: usize = 120;
/// 20 base62 characters: about 119 random bits.
const INVITE_CODE_LENGTH: usize = 20;
/// What a lookup or a registration accepts as a code at all; anything else is simply invalid.
const INVITE_CODE_MIN_LENGTH: usize = 16;
const INVITE_CODE_MAX_LENGTH: usize = 64;
const BASE62: &[u8; 62] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

/// Who may register a new account. Production servers are always invite-only; `Open` exists only
/// for in-memory unit tests that exercise unrelated protocol flows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RegistrationMode {
    #[cfg(test)]
    Open,
    Invite,
}

impl RegistrationMode {
    pub fn name(self) -> &'static str {
        match self {
            #[cfg(test)]
            Self::Open => "open",
            Self::Invite => "invite",
        }
    }

    /// TaoS servers are always invite-only; any non-`invite` value of `TAO_REGISTRATION` is logged
    /// and ignored.
    pub fn parse(value: Option<&str>) -> Self {
        match value.map(str::trim).filter(|value| !value.is_empty()) {
            None => Self::Invite,
            Some(value) if value.eq_ignore_ascii_case("invite") => Self::Invite,
            Some(value) => {
                eprintln!(
                    "TAO_REGISTRATION {value:?} is ignored: TaoS servers are always invite-only"
                );
                Self::Invite
            }
        }
    }
}

#[cfg(not(test))]
pub(super) fn registration_mode_from_env() -> RegistrationMode {
    RegistrationMode::parse(std::env::var("TAO_REGISTRATION").ok().as_deref())
}

/// TAO_SUPPORT_EMAIL: contact email rendered on `/privacy`, `/terms`, and `/support`; `None` when
/// unset or blank.
pub(super) fn support_email_from_env() -> Option<String> {
    std::env::var("TAO_SUPPORT_EMAIL")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

/// TAO_PUBLIC_BASE_URL, the broker's public address (docs/protocol.md "The broker's public
/// address"), normalized; `None` when unset, empty or not an `https://` origin, which is logged.
/// There is no default.
pub(super) fn public_base_url_from_env() -> Option<String> {
    let value = std::env::var("TAO_PUBLIC_BASE_URL").ok()?;
    if value.trim().is_empty() {
        return None;
    }
    let normalized = normalize_public_url(&value);
    if normalized.is_none() {
        eprintln!("TAO_PUBLIC_BASE_URL is not an https origin: {value}");
    }
    normalized
}

/// An `https://` origin — scheme, host and an optional port, nothing else — lowercased, without a
/// trailing `/` or a default port; `http://` only for `localhost`, `127.0.0.1` and `[::1]`. `None`
/// for anything else (a path, a query, a fragment, credentials, another scheme).
pub fn normalize_public_url(value: &str) -> Option<String> {
    normalize_origin(value, false)
}

/// [`normalize_public_url`], with `http://` taken for any host when `http_any_host` (docs/protocol.md
/// "Request canon v3": `TAO_REQUEST_HOST_ALIASES` and a broker's own `Host`).
pub(crate) fn normalize_origin(value: &str, http_any_host: bool) -> Option<String> {
    let value = value.trim();
    let (scheme, rest) = value.split_once("://")?;
    let scheme = scheme.to_ascii_lowercase();
    if rest.contains(['?', '#', '@']) || rest.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return None;
    }
    let (authority, path) = match rest.find('/') {
        Some(slash) => (&rest[..slash], &rest[slash..]),
        None => (rest, ""),
    };
    if !path.is_empty() && path != "/" {
        return None;
    }
    let (host, port) = if let Some(after) = authority.strip_prefix('[') {
        let (inside, tail) = after.split_once(']')?;
        if inside.is_empty() || !inside.chars().all(|c| c.is_ascii_hexdigit() || c == ':' || c == '.') {
            return None;
        }
        let port = match tail {
            "" => None,
            tail => Some(tail.strip_prefix(':')?),
        };
        (format!("[{}]", inside.to_ascii_lowercase()), port)
    } else {
        let (host, port) = match authority.rsplit_once(':') {
            Some((host, port)) => (host, Some(port)),
            None => (authority, None),
        };
        if host.is_empty()
            || host.starts_with(['.', '-'])
            || host.ends_with('-')
            || !host.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '.')
        {
            return None;
        }
        (host.to_ascii_lowercase(), port)
    };
    let port = match port {
        None => None,
        Some(port) if !port.is_empty() && port.chars().all(|c| c.is_ascii_digit()) => {
            Some(port.parse::<u16>().ok().filter(|port| *port > 0)?)
        }
        Some(_) => return None,
    };
    let default_port = match scheme.as_str() {
        "https" => 443,
        "http" if http_any_host || matches!(host.as_str(), "localhost" | "127.0.0.1" | "[::1]") => 80,
        _ => return None,
    };
    Some(match port {
        Some(port) if port != default_port => format!("{scheme}://{host}:{port}"),
        _ => format!("{scheme}://{host}"),
    })
}

/// TAO_INSTALL_URL: where people get the apps, for the landing page and clients to point at;
/// `None` when unset or empty.
pub(super) fn install_url_from_env() -> Option<String> {
    std::env::var("TAO_INSTALL_URL")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

/// TAO_INSTALL_URL_IOS: where iPhones and iPads get the app (a public TestFlight link, the App
/// Store); `None` when unset or empty. The invitation page falls back to TAO_INSTALL_URL.
pub(super) fn install_url_ios_from_env() -> Option<String> {
    std::env::var("TAO_INSTALL_URL_IOS")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

/// What `POST /v1/server-admin/invites` and the `invite.create` command take.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InviteCreate {
    pub label: Option<String>,
    pub circle: String,
    pub expires_in_hours: i64,
    pub max_uses: i64,
}

impl InviteCreate {
    /// Read strictly: a wrong type is a 400, not a default.
    pub fn from_json(value: &Value) -> Result<Self, BrokerError> {
        let Some(object) = value.as_object() else {
            return Err(BrokerError::InvalidInput(
                "an invitation is a JSON object".to_string(),
            ));
        };
        let circle = parse_circle(object.get("circle"))?;
        let label = match object.get("label") {
            None | Some(Value::Null) => None,
            Some(Value::String(label)) => {
                let label = label.trim();
                if label.chars().count() > INVITE_LABEL_MAX_LENGTH {
                    return Err(BrokerError::InvalidInput(format!(
                        "label must be at most {INVITE_LABEL_MAX_LENGTH} characters"
                    )));
                }
                (!label.is_empty()).then(|| label.to_string())
            }
            Some(_) => {
                return Err(BrokerError::InvalidInput(
                    "label must be a string".to_string(),
                ));
            }
        };
        let expires_in_hours = whole_number(
            object.get("expires_in_hours"),
            "expires_in_hours",
            INVITE_DEFAULT_HOURS,
            INVITE_MAX_HOURS,
        )?;
        let max_uses = whole_number(object.get("max_uses"), "max_uses", 1, INVITE_MAX_USES)?;
        Ok(Self {
            label,
            circle,
            expires_in_hours,
            max_uses,
        })
    }
}

fn whole_number(
    value: Option<&Value>,
    name: &str,
    default: i64,
    max: i64,
) -> Result<i64, BrokerError> {
    match value {
        None | Some(Value::Null) => Ok(default),
        Some(value) => value
            .as_i64()
            .filter(|number| (1..=max).contains(number))
            .ok_or_else(|| {
                BrokerError::InvalidInput(format!("{name} must be a whole number from 1 to {max}"))
            }),
    }
}

/// `member` or `outer`; anything else (or nothing) is a 400.
pub fn parse_circle(value: Option<&Value>) -> Result<String, BrokerError> {
    match value.and_then(Value::as_str) {
        Some(circle @ (CIRCLE_MEMBER | CIRCLE_OUTER)) => Ok(circle.to_string()),
        _ => Err(BrokerError::InvalidInput(
            "circle must be member or outer".to_string(),
        )),
    }
}

/// A code as a lookup or a registration may send it: base62, of a sane length.
fn is_invite_code(code: &str) -> bool {
    (INVITE_CODE_MIN_LENGTH..=INVITE_CODE_MAX_LENGTH).contains(&code.len())
        && code.bytes().all(|byte| byte.is_ascii_alphanumeric())
}

fn random_invite_code() -> Result<String, BrokerError> {
    let rng = SystemRandom::new();
    let mut code = String::with_capacity(INVITE_CODE_LENGTH);
    let mut bytes = [0_u8; 32];
    while code.len() < INVITE_CODE_LENGTH {
        rng.fill(&mut bytes)
            .map_err(|_| BrokerError::Storage("failed to generate an invite code".to_string()))?;
        // 248 = 4 × 62: dropping the bytes above it keeps every character equally likely.
        for byte in bytes.iter().filter(|byte| **byte < 248) {
            if code.len() == INVITE_CODE_LENGTH {
                break;
            }
            code.push(BASE62[(*byte % 62) as usize] as char);
        }
    }
    Ok(code)
}

/// A query value as RFC 3986 lets it through unescaped: everything but the unreserved characters is
/// percent-encoded.
fn percent_encode(value: &str) -> String {
    let mut encoded = String::with_capacity(value.len() * 3);
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            encoded.push(byte as char);
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    encoded
}

/// `taos://invite?server=<url>&code=<code>` and `<url>/invite/<code>`.
pub fn invite_links(base_url: &str, code: &str) -> (String, String) {
    (
        format!(
            "taos://invite?server={}&code={code}",
            percent_encode(base_url)
        ),
        format!("{base_url}/invite/{code}"),
    )
}

fn invite_token_key() -> LessSafeKey {
    let key_bytes = digest(&SHA256, INVITE_TOKEN_CONTEXT);
    let unbound = UnboundKey::new(&AES_256_GCM, key_bytes.as_ref())
        .expect("SHA-256 digest is a valid 32-byte AES-256-GCM key");
    LessSafeKey::new(unbound)
}

/// Seal `(base_url, code)` into an opaque `taos1:<base64url>` invite token using AES-256-GCM.
///
/// Wire layout before base64url (no padding): `nonce (12 bytes) || ciphertext || tag (16 bytes)`.
/// Key: `SHA-256("taos:invite-token:v1")`; AAD: `"taos:invite-token:v1"`;
/// plaintext: compact UTF-8 JSON `{"s":"<base_url>","c":"<code>"}`.
/// The 12-byte nonce is derived deterministically from `(base_url, code)` (whose code carries ~119
/// random bits), so the token and its QR stay stable across repeated reads.
pub fn seal_invite_token(base_url: &str, code: &str) -> Result<String, BrokerError> {
    let mut nonce_input = Vec::with_capacity(32 + base_url.len() + code.len());
    nonce_input.extend_from_slice(b"taos:invite-token-nonce:v1\0");
    nonce_input.extend_from_slice(base_url.as_bytes());
    nonce_input.push(0);
    nonce_input.extend_from_slice(code.as_bytes());
    let hash = digest(&SHA256, &nonce_input);
    let nonce: [u8; 12] = hash.as_ref()[..12]
        .try_into()
        .expect("SHA-256 has 32 bytes");
    seal_invite_token_with_nonce(base_url, code, nonce)
}

pub fn seal_invite_token_with_nonce(
    base_url: &str,
    code: &str,
    nonce_bytes: [u8; 12],
) -> Result<String, BrokerError> {
    let payload = serde_json::json!({ "s": base_url, "c": code }).to_string();
    let mut in_out = payload.into_bytes();
    invite_token_key()
        .seal_in_place_append_tag(
            Nonce::assume_unique_for_key(nonce_bytes),
            Aad::from(INVITE_TOKEN_CONTEXT),
            &mut in_out,
        )
        .map_err(|_| BrokerError::Storage("failed to seal invite token".to_string()))?;
    let mut wire = Vec::with_capacity(12 + in_out.len());
    wire.extend_from_slice(&nonce_bytes);
    wire.extend_from_slice(&in_out);
    Ok(format!("{INVITE_TOKEN_PREFIX}{}", URL_SAFE_NO_PAD.encode(wire)))
}

/// Open a `taos1:<base64url>` invite token into `(normalized_server_url, code)`.
pub fn open_invite_token(token: &str) -> Option<(String, String)> {
    let encoded = token.trim().strip_prefix(INVITE_TOKEN_PREFIX)?;
    let wire = URL_SAFE_NO_PAD.decode(encoded).ok()?;
    if wire.len() < 12 + 16 {
        return None;
    }
    let nonce_bytes: [u8; 12] = wire[..12].try_into().ok()?;
    let mut buf = wire[12..].to_vec();
    let plaintext = invite_token_key()
        .open_in_place(
            Nonce::assume_unique_for_key(nonce_bytes),
            Aad::from(INVITE_TOKEN_CONTEXT),
            &mut buf,
        )
        .ok()?;
    let value: Value = serde_json::from_slice(plaintext).ok()?;
    let server = normalize_public_url(value.get("s")?.as_str()?)?;
    let code = value.get("c")?.as_str()?.to_string();
    if !is_invite_code(&code) {
        return None;
    }
    Some((server, code))
}

/// The host of a base URL, for people to recognise the server by.
pub fn server_name_of(base_url: &str) -> String {
    let rest = base_url
        .split_once("://")
        .map_or(base_url, |(_, rest)| rest);
    let host = rest.split(['/', '?', '#']).next().unwrap_or(rest);
    let host = host.rsplit_once('@').map_or(host, |(_, host)| host);
    if host.is_empty() {
        base_url.to_string()
    } else {
        host.to_string()
    }
}

fn invite_status(
    revoked_at: Option<i64>,
    use_count: i64,
    max_uses: i64,
    expires_at: i64,
    now: i64,
) -> &'static str {
    if revoked_at.is_some() {
        "revoked"
    } else if use_count >= max_uses {
        "used"
    } else if expires_at <= now {
        "expired"
    } else {
        "active"
    }
}

impl Broker {
    pub fn registration_mode(&self) -> RegistrationMode {
        self.registration_mode
    }

    #[cfg(test)]
    pub(crate) fn with_registration_mode(mut self, mode: RegistrationMode) -> Self {
        self.registration_mode = mode;
        self
    }

    #[cfg(test)]
    pub(crate) fn with_public_base_url(mut self, base_url: &str) -> Self {
        self.public_base_url = normalize_public_url(base_url);
        self
    }

    /// Lets a test move an invitation's clock (expire it) without waiting an hour.
    #[cfg(test)]
    pub(crate) fn execute_for_test(&self, sql: &str) {
        self.connection().execute_batch(sql).expect("test SQL");
    }

    #[cfg(test)]
    pub(crate) fn with_install_url(mut self, url: Option<&str>) -> Self {
        self.install_url = url.map(str::to_string);
        self
    }

    #[cfg(test)]
    pub(crate) fn with_install_url_ios(mut self, url: Option<&str>) -> Self {
        self.install_url_ios = url.map(str::to_string);
        self
    }

    #[cfg(test)]
    pub(crate) fn with_downloads_dir(mut self, dir: Option<&std::path::Path>) -> Self {
        self.downloads_dir = dir.map(std::path::Path::to_path_buf);
        self
    }

    #[cfg(test)]
    pub(crate) fn with_support_email(mut self, email: Option<&str>) -> Self {
        self.support_email = email
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty());
        self
    }

    /// The broker's public address in effect (`public_url`), `None` without one.
    pub fn public_url(&self) -> Option<&str> {
        self.public_base_url.as_deref()
    }

    /// TAO_INSTALL_URL, when set.
    pub fn install_url(&self) -> Option<&str> {
        self.install_url.as_deref()
    }

    /// TAO_INSTALL_URL_IOS, when set.
    pub fn install_url_ios(&self) -> Option<&str> {
        self.install_url_ios.as_deref()
    }

    /// TAO_DOWNLOADS_DIR, when set.
    pub fn downloads_dir(&self) -> Option<&std::path::Path> {
        self.downloads_dir.as_deref()
    }

    /// TAO_SUPPORT_EMAIL, when set.
    pub fn support_email(&self) -> Option<&str> {
        self.support_email.as_deref()
    }

    /// `signed_by`: the admin account whose signed request makes it, `None` for the operator's
    /// token — the invitation's creator is then the server admin, when there is one.
    pub fn create_invite(
        &self,
        request: &InviteCreate,
        signed_by: Option<&str>,
    ) -> Result<Invite, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let creator = match signed_by {
            Some(account_id) => Some(account_id.to_string()),
            None => self.admin_on(&transaction)?.map(|admin| admin.account_id),
        };
        let code = self.create_invite_on(
            &transaction,
            request,
            crate::clock::unix_millis(),
            creator.as_deref(),
        )?;
        let invite = self
            .invites_on(&transaction, Some(&code))?
            .pop()
            .ok_or(BrokerError::InviteNotFound)?;
        transaction.commit().map_err(storage_error)?;
        Ok(invite)
    }

    /// Every invitation, newest first, with its uses.
    pub fn invites(&self) -> Result<Vec<Invite>, BrokerError> {
        self.invites_on(&self.connection(), None)
    }

    /// Whether this call revoked it: `false` when it already was. An unknown code is an error.
    pub fn revoke_invite(&self, code: &str) -> Result<bool, BrokerError> {
        revoke_invite_on(&self.connection(), code, crate::clock::unix_millis())
    }

    /// Whether the app may still be installed with `code` (docs/protocol.md "Downloads"): an
    /// invitation neither revoked nor expired, used up or not: its expiry and whether it is used up.
    /// `None` for any other code.
    fn installable(&self, code: &str) -> Result<Option<(i64, bool)>, BrokerError> {
        if !is_invite_code(code) {
            return Ok(None);
        }
        self.connection()
            .query_row(
                queries::INVITE_INSTALLABLE,
                params![code, crate::clock::unix_millis()],
                |row| Ok((row.get::<_, i64>(0)?, row.get::<_, bool>(1)?)),
            )
            .optional()
            .map_err(storage_error)
    }

    /// The build of `platform` that `GET /invite/{code}/download/{platform}` serves: only while the
    /// invitation may be installed with and TAO_DOWNLOADS_DIR has one; `None` otherwise, whatever
    /// the reason.
    pub fn invite_download(
        &self,
        code: &str,
        platform: &str,
    ) -> Result<Option<crate::downloads::Download>, BrokerError> {
        let Some(dir) = self.downloads_dir.as_deref() else {
            return Ok(None);
        };
        if crate::downloads::platform(platform).is_none() || self.installable(code)?.is_none() {
            return Ok(None);
        }
        Ok(crate::downloads::find(dir, platform))
    }

    /// The public lookup: whether `code` registers an account now, and nothing else about it —
    /// but for `downloads`, which an invitation used up and neither expired nor revoked still lists.
    pub fn invite_lookup(&self, code: &str) -> Result<InviteLookup, BrokerError> {
        let installable = self.installable(code)?;
        let expires_at = installable
            .filter(|(_, used_up)| !used_up)
            .map(|(expires_at, _)| expires_at);
        let downloads = match (installable, self.downloads_dir.as_deref()) {
            (Some(_), Some(dir)) => crate::downloads::list(dir)
                .into_iter()
                .map(|download| InviteDownload {
                    url: format!("/invite/{code}/download/{}", download.platform),
                    platform: download.platform.to_string(),
                    file: download.file,
                    version: download.version,
                    build: download.build,
                    size: download.size,
                    sha256: download.sha256,
                    published_at: download.published_at,
                })
                .collect(),
            _ => Vec::new(),
        };
        let token = if expires_at.is_some() {
            self.public_base_url
                .as_deref()
                .and_then(|base_url| seal_invite_token(base_url, code).ok())
        } else {
            None
        };
        Ok(InviteLookup {
            valid: expires_at.is_some(),
            server_name: self.public_base_url.as_deref().map(server_name_of),
            server: self.public_base_url.clone(),
            expires_at,
            install_url: self.install_url.clone(),
            token,
            install_url_ios: self.install_url_ios.clone(),
            downloads,
        })
    }

    pub fn set_account_circle(
        &self,
        account_id: &str,
        circle: &str,
    ) -> Result<AccountCircle, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let answer = self.set_circle_on(
            &transaction,
            account_id,
            circle,
            crate::clock::unix_millis(),
        )?;
        transaction.commit().map_err(storage_error)?;
        Ok(answer)
    }

    /// Whether the account is `outer` (an unknown account is not).
    pub fn is_outer(&self, account_id: &str) -> Result<bool, BrokerError> {
        is_outer_on(&self.connection(), account_id)
    }

    pub(super) fn create_invite_on(
        &self,
        connection: &Connection,
        request: &InviteCreate,
        now: i64,
        created_by: Option<&str>,
    ) -> Result<String, BrokerError> {
        let code = loop {
            let candidate = random_invite_code()?;
            let taken = connection
                .query_row(queries::INVITE, [&candidate], |_| Ok(()))
                .optional()
                .map_err(storage_error)?
                .is_some();
            if !taken {
                break candidate;
            }
        };
        connection
            .execute(
                queries::INSERT_INVITE,
                params![
                    code,
                    request.label,
                    request.circle,
                    now,
                    now + request.expires_in_hours * 3_600_000,
                    request.max_uses,
                    created_by,
                ],
            )
            .map_err(storage_error)?;
        Ok(code)
    }

    /// One invitation (`code`) or all of them, newest first.
    pub(super) fn invites_on(
        &self,
        connection: &Connection,
        code: Option<&str>,
    ) -> Result<Vec<Invite>, BrokerError> {
        let now = crate::clock::unix_millis();
        let mut uses: std::collections::HashMap<String, Vec<InviteUse>> =
            std::collections::HashMap::new();
        {
            let mut statement = connection
                .prepare(queries::INVITE_USES)
                .map_err(storage_error)?;
            let rows = statement
                .query_map([], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        InviteUse {
                            account_id: row.get(1)?,
                            display_name: row.get(2)?,
                            used_at: row.get(3)?,
                        },
                    ))
                })
                .map_err(storage_error)?;
            for row in rows {
                let (code, used) = row.map_err(storage_error)?;
                uses.entry(code).or_default().push(used);
            }
        }
        let mut statement = connection
            .prepare(queries::INVITES)
            .map_err(storage_error)?;
        let invites = statement
            .query_map([], |row| {
                let code: String = row.get(0)?;
                let expires_at: i64 = row.get(4)?;
                let max_uses: i64 = row.get(5)?;
                let use_count: i64 = row.get(6)?;
                let revoked_at: Option<i64> = row.get(7)?;
                // Without a public address there are no links or sealed tokens: the admin hands out the code.
                let (link, https_link, token) = match &self.public_base_url {
                    Some(base_url) => {
                        let (link, https_link) = invite_links(base_url, &code);
                        let token = seal_invite_token(base_url, &code).ok();
                        (Some(link), Some(https_link), token)
                    }
                    None => (None, None, None),
                };
                Ok(Invite {
                    label: row.get(1)?,
                    circle: row.get(2)?,
                    created_at: row.get(3)?,
                    expires_at,
                    max_uses,
                    use_count,
                    revoked_at,
                    status: invite_status(revoked_at, use_count, max_uses, expires_at, now)
                        .to_string(),
                    link,
                    https_link,
                    token,
                    created_by: row.get(8)?,
                    uses: uses.remove(&code).unwrap_or_default(),
                    code,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        Ok(match code {
            Some(code) => invites
                .into_iter()
                .filter(|invite| invite.code == code)
                .collect(),
            None => invites,
        })
    }

    /// Set an account's circle; making a member of We `outer` takes it out of We here too.
    pub(super) fn set_circle_on(
        &self,
        connection: &Connection,
        account_id: &str,
        circle: &str,
        now: i64,
    ) -> Result<AccountCircle, BrokerError> {
        if circle != CIRCLE_MEMBER && circle != CIRCLE_OUTER {
            return Err(BrokerError::InvalidInput(
                "circle must be member or outer".to_string(),
            ));
        }
        ensure_account_exists(connection, account_id)?;
        if circle == CIRCLE_OUTER && self.admin_account_id.as_deref() == Some(account_id) {
            return Err(BrokerError::InvalidInput(
                "the server admin (TAO_ADMIN_ACCOUNT_ID) cannot be outer".to_string(),
            ));
        }
        connection
            .execute(
                queries::UPSERT_ACCOUNT_CIRCLE,
                params![account_id, circle, now],
            )
            .map_err(storage_error)?;
        let we_removed = circle == CIRCLE_OUTER
            && connection
                .execute(queries::REMOVE_WE_MEMBER, [account_id])
                .map_err(storage_error)?
                > 0;
        Ok(AccountCircle {
            account_id: account_id.to_string(),
            circle: circle.to_string(),
            set_at: now,
            we_removed,
        })
    }
}

/// Use up one use of `code` for the new `account_id` (already inserted, in the same transaction)
/// and give the account the invitation's circle. Only an unrevoked, unexpired invitation with a use
/// left counts the use, so two registrations racing for the last one cannot both get it.
pub(super) fn consume_invite_on(
    connection: &Connection,
    code: &str,
    account_id: &str,
    now: i64,
) -> Result<(), BrokerError> {
    if !is_invite_code(code) {
        return Err(BrokerError::InviteInvalid);
    }
    let counted = connection
        .execute(queries::CONSUME_INVITE, params![code, now])
        .map_err(storage_error)?;
    if counted != 1 {
        return Err(BrokerError::InviteInvalid);
    }
    let circle: String = connection
        .query_row(queries::INVITE, [code], |row| row.get(2))
        .map_err(storage_error)?;
    connection
        .execute(queries::RECORD_INVITE_USE, params![code, account_id, now])
        .map_err(storage_error)?;
    connection
        .execute(
            queries::UPSERT_ACCOUNT_CIRCLE,
            params![account_id, circle, now],
        )
        .map_err(storage_error)?;
    Ok(())
}

/// docs/protocol.md "Invites": the account that registered with `code` (in this transaction) and
/// the invitation's creator become each other's contacts — an accepted subscription and a roster
/// entry on both sides, as the operator's default contacts are made. Nothing happens, and the
/// registration goes on, for an invitation without a creator, a creator that is gone or frozen,
/// or when either account blocks the other. The creator, when the two are contacts now.
pub(super) fn connect_with_creator_on(
    connection: &Connection,
    code: &str,
    account_id: &str,
    now: i64,
) -> Result<Option<String>, BrokerError> {
    let creator: Option<String> = connection
        .query_row(queries::INVITE, [code], |row| row.get(8))
        .optional()
        .map_err(storage_error)?
        .flatten();
    let Some(creator) = creator.filter(|creator| creator != account_id) else {
        return Ok(None);
    };
    if !super::account_exists(connection, &creator)?
        || super::freeze::frozen_at_on(connection, &creator)?.is_some()
        || super::blocks::blocks_on(connection, &creator, account_id)?
        || super::blocks::blocks_on(connection, account_id, &creator)?
    {
        return Ok(None);
    }
    use crate::protocol::DefaultContactOutcome::{Added, Present};
    let theirs = super::default_contacts::apply_one_on(connection, account_id, &creator, now)?;
    // The creator's roster gets the entry too, unless the creator once removed this very account
    // id (a tombstone): the subscription stands either way.
    super::default_contacts::apply_one_on(connection, &creator, account_id, now)?;
    Ok(matches!(theirs, Added | Present).then_some(creator))
}

pub(super) fn revoke_invite_on(
    connection: &Connection,
    code: &str,
    now: i64,
) -> Result<bool, BrokerError> {
    let known = is_invite_code(code)
        && connection
            .query_row(queries::INVITE, [code], |_| Ok(()))
            .optional()
            .map_err(storage_error)?
            .is_some();
    if !known {
        return Err(BrokerError::InviteNotFound);
    }
    connection
        .execute(queries::REVOKE_INVITE, params![code, now])
        .map(|revoked| revoked > 0)
        .map_err(storage_error)
}

pub(super) fn is_outer_on(connection: &Connection, account_id: &str) -> Result<bool, BrokerError> {
    Ok(connection
        .query_row(queries::ACCOUNT_CIRCLE, [account_id], |row| {
            row.get::<_, String>(0)
        })
        .optional()
        .map_err(storage_error)?
        .is_some_and(|circle| circle == CIRCLE_OUTER))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn codes_are_twenty_base62_characters_and_differ() {
        let first = random_invite_code().unwrap();
        let second = random_invite_code().unwrap();
        assert_eq!(first.len(), INVITE_CODE_LENGTH);
        assert!(is_invite_code(&first));
        assert_ne!(first, second);
    }

    #[test]
    fn links_encode_the_server_as_a_query_value() {
        let (link, https_link) = invite_links("https://chat.example.org", "7Gx2kQ9mPz4LwT1vRb8N");
        assert_eq!(
            link,
            "taos://invite?server=https%3A%2F%2Fchat.example.org&code=7Gx2kQ9mPz4LwT1vRb8N"
        );
        assert_eq!(
            https_link,
            "https://chat.example.org/invite/7Gx2kQ9mPz4LwT1vRb8N"
        );
        assert_eq!(
            server_name_of("https://chat.example.org"),
            "chat.example.org"
        );
        assert_eq!(server_name_of("http://10.0.0.2:1033/base"), "10.0.0.2:1033");
    }

    #[test]
    fn registration_mode_is_always_invite_only() {
        assert_eq!(RegistrationMode::parse(None), RegistrationMode::Invite);
        assert_eq!(RegistrationMode::parse(Some(" ")), RegistrationMode::Invite);
        assert_eq!(
            RegistrationMode::parse(Some("OPEN")),
            RegistrationMode::Invite
        );
        assert_eq!(
            RegistrationMode::parse(Some("invite")),
            RegistrationMode::Invite
        );
        assert_eq!(
            RegistrationMode::parse(Some("closed")),
            RegistrationMode::Invite
        );
    }

    #[test]
    fn sealed_invite_tokens_round_trip_and_hide_the_server_domain() {
        let nonce = [1u8, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];
        let token = seal_invite_token_with_nonce(
            "https://demo.taos.example",
            "7Gx2kQ9mPz4LwT1vRb8N",
            nonce,
        )
        .unwrap();
        assert_eq!(
            token,
            "taos1:AQIDBAUGBwgJCgsM2EDHALUTDNleBXeIQIjnbtkrYdfyTaN30BO4GJZI0PaBllITaWB5OnCrYYqEMrCaf9sF_NuhGbdsm_Ml8UhPBTdOlRk0LSZM44d9Ng"
        );
        assert!(token.starts_with(INVITE_TOKEN_PREFIX));
        assert!(!token.contains("demo.taos.example"));
        assert!(!token.contains("7Gx2kQ9mPz4LwT1vRb8N"));
        assert_eq!(
            open_invite_token(&token),
            Some((
                "https://demo.taos.example".to_string(),
                "7Gx2kQ9mPz4LwT1vRb8N".to_string()
            ))
        );
        // Tampered token fails GCM authentication.
        let mut tampered = token.clone();
        tampered.pop();
        tampered.push(if token.ends_with('A') { 'B' } else { 'A' });
        assert_eq!(open_invite_token(&tampered), None);
        assert_eq!(open_invite_token("not-a-token"), None);
    }

    #[test]
    fn invitation_requests_are_read_strictly() {
        let read = |value: Value| {
            InviteCreate::from_json(&value).map_err(|error| match error {
                BrokerError::InvalidInput(message) => message,
                other => panic!("{other:?}"),
            })
        };
        assert_eq!(
            read(json!({"circle": "outer"})).unwrap(),
            InviteCreate {
                label: None,
                circle: "outer".to_string(),
                expires_in_hours: 168,
                max_uses: 1
            }
        );
        assert_eq!(
            read(
                json!({"circle": "member", "label": "  Petya ", "expires_in_hours": 720,
                        "max_uses": 50})
            )
            .unwrap(),
            InviteCreate {
                label: Some("Petya".to_string()),
                circle: "member".to_string(),
                expires_in_hours: 720,
                max_uses: 50
            }
        );
        assert_eq!(
            read(json!({"circle": "member", "label": "  "}))
                .unwrap()
                .label,
            None
        );
        for (body, message) in [
            (json!({}), "circle must be member or outer"),
            (json!({"circle": "guest"}), "circle must be member or outer"),
            (
                json!({"circle": "outer", "label": 5}),
                "label must be a string",
            ),
            (
                json!({"circle": "outer", "label": "x".repeat(121)}),
                "label must be at most 120 characters",
            ),
            (
                json!({"circle": "outer", "expires_in_hours": 0}),
                "expires_in_hours must be a whole number from 1 to 720",
            ),
            (
                json!({"circle": "outer", "expires_in_hours": 721}),
                "expires_in_hours must be a whole number from 1 to 720",
            ),
            (
                json!({"circle": "outer", "expires_in_hours": 1.5}),
                "expires_in_hours must be a whole number from 1 to 720",
            ),
            (
                json!({"circle": "outer", "max_uses": "2"}),
                "max_uses must be a whole number from 1 to 50",
            ),
            (
                json!({"circle": "outer", "max_uses": 51}),
                "max_uses must be a whole number from 1 to 50",
            ),
            (json!([]), "an invitation is a JSON object"),
        ] {
            assert_eq!(read(body).unwrap_err(), message);
        }
    }
}
