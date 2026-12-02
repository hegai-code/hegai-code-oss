//! «Подключить телефон» — sign a phone in by QR / short code (docs/PHONE-PAIRING.md).
//!
//! The web (a signed-in session) creates a pairing: a 32-byte secret that rides
//! in the QR's URL FRAGMENT and an 8-character code typed by hand; only their
//! hashes are stored. The phone claims it without any credential (per-address
//! rate limit), both screens show the same two-digit number, the person presses
//! «Подключить» on the web, and the phone — which proves possession with PKCE
//! S256 — exchanges the pairing for a native session exactly once.
//!
//! Every state change is one `UPDATE … WHERE status=<expected>` (compare and
//! set) on a connection held under the store's mutex, so the first claim wins,
//! a pairing is approved at most once and issues at most one session.
//!
//! Why this is not a way to hand an account to someone else: the creator is an
//! already signed-in, second-factor-satisfied, ordinary session; the session
//! the phone gets is the creator's own user only; nothing in the QR is a
//! bearer; and the approval needs the person to see the SAME number on the
//! phone and the web (a shoulder-surfer who scans the QR is shown their own
//! device name on the creator's screen and can be declined).

use axum::extract::{ConnectInfo, Path, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ring::rand::{SecureRandom, SystemRandom};
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use super::{
    access_gate_state, client_address, mutation_user, require_active, store_failure, AppState,
    HubCmd,
};
use crate::workspace::{db_err, hash_token, now_ms, opaque_token, WorkspaceStore};

/// A pairing lives five minutes from creation. Polling never extends it.
pub(crate) const PAIRING_TTL_MS: i64 = 5 * 60 * 1000;
/// Unfinished pairings one person may hold at once; a fourth cancels the oldest.
const MAX_OPEN_PER_USER: i64 = 3;
/// Final rows are kept this long (the web may still be polling one), then go.
const KEEP_FINAL_MS: i64 = 7 * 24 * 60 * 60 * 1000;
/// The native-sign-in lifetime (`local_login::session_response`, `native: true`).
const NATIVE_SESSION_DAYS: i64 = 90;
/// Claims per address: the code is a guessing surface (40 bits), so every
/// attempt counts, right or wrong.
const CLAIMS_PER_MINUTE: usize = 10;
const CLAIMS_PER_HOUR: usize = 30;
/// Exchange polls per address per minute. A phone polls every 2 s (30/min); a
/// household behind one NAT still fits, a loop with no sleep does not.
const EXCHANGES_PER_MINUTE: usize = CLAIMS_PER_MINUTE * 30 + 60;
const DEVICE_LABEL_MAX: usize = 64;
/// Crockford base32: no I, L, O, U.
const CODE_ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

pub(crate) fn init_schema(conn: &Connection) -> Result<(), String> {
    // `auth_sessions.browser`: 1 only for a session the hub itself handed to a
    // browser as its sign-in cookie (`mark_browser_session` at every place that
    // issues one). A native or tool token presented in a Cookie header stays 0,
    // so it can never create a pairing and clone itself into a phone session.
    let has_browser: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM pragma_table_info('auth_sessions') WHERE name='browser'",
            [],
            |r| r.get(0),
        )
        .map_err(db_err)?;
    if has_browser == 0 {
        conn.execute(
            "ALTER TABLE auth_sessions ADD COLUMN browser INTEGER NOT NULL DEFAULT 0",
            [],
        )
        .map_err(db_err)?;
        // Sessions from before the column: browser labels only (the hub labels
        // a sign-in by its User-Agent; apps are «приложение …», Telegram's app
        // choice is a bare device name). Once, when the column appears.
        conn.execute(
            "UPDATE auth_sessions SET browser=1 WHERE label LIKE 'Chrome%' OR label LIKE 'Edge%' \
             OR label LIKE 'Firefox%' OR label LIKE 'Safari%' OR label LIKE 'Яндекс%' \
             OR label LIKE 'браузер%' OR label LIKE 'Hegai Code%' OR label LIKE 'Opera%'",
            [],
        )
        .map_err(db_err)?;
    }
    conn.execute_batch(
        r#"
        -- One row per «Подключить телефон». Only hashes of the secret (QR) and
        -- of the typed code are kept. `status` moves by compare-and-set:
        -- pending → claimed → approved → issued; the first three may end as
        -- cancelled or expired. `issued_session_hash` names the session minted
        -- at exchange so a later cancel can end it.
        CREATE TABLE IF NOT EXISTS phone_pairings (
          pairing_id           TEXT PRIMARY KEY,
          user_id              TEXT NOT NULL,
          creator_session_hash TEXT NOT NULL,
          secret_hash          TEXT NOT NULL UNIQUE,
          code_hash            TEXT NOT NULL UNIQUE,
          status               TEXT NOT NULL,
          code_challenge       TEXT,
          device_label         TEXT,
          platform             TEXT,
          match_number         INTEGER,
          created_at           INTEGER NOT NULL,
          expires_at           INTEGER NOT NULL,
          claimed_at           INTEGER,
          approved_at          INTEGER,
          issued_at            INTEGER,
          issued_session_hash  TEXT,
          FOREIGN KEY(user_id) REFERENCES users(user_id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS phone_pairings_user ON phone_pairings(user_id, status);
        "#,
    )
    .map_err(db_err)
}

// ------------------------------------------------------------------ pure bits

fn sha(domain: &str, value: &str) -> String {
    hash_token(&format!("{domain}:{value}"))
}

fn random_bytes<const N: usize>() -> Result<[u8; N], String> {
    let mut bytes = [0u8; N];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| "random generator unavailable".to_string())?;
    Ok(bytes)
}

fn new_secret() -> Result<String, String> {
    Ok(URL_SAFE_NO_PAD.encode(random_bytes::<32>()?))
}

/// 8 symbols, 5 bits each from a CSPRNG byte (256 is a multiple of 32: no bias).
fn new_code() -> Result<String, String> {
    let bytes = random_bytes::<8>()?;
    Ok(bytes
        .iter()
        .map(|b| CODE_ALPHABET[(*b & 31) as usize] as char)
        .collect())
}

/// Uniform 10..=99 (rejection sampling over 90 values).
fn new_match_number() -> Result<i64, String> {
    loop {
        let [b] = random_bytes::<1>()?;
        if b < 180 {
            return Ok(10 + i64::from(b % 90));
        }
    }
}

/// `XXXX-XXXX` as shown.
pub(crate) fn display_code(code: &str) -> String {
    format!("{}-{}", &code[..4], &code[4..])
}

/// What a person typed → the 8 canonical symbols: dash, spaces and case ignored,
/// Crockford's look-alikes folded (O→0, I/L→1). `None` when it cannot be a code.
pub(crate) fn normalize_code(typed: &str) -> Option<String> {
    let code: String = typed
        .chars()
        .filter(|c| !c.is_whitespace() && *c != '-')
        .map(|c| match c.to_ascii_uppercase() {
            'O' => '0',
            'I' | 'L' => '1',
            other => other,
        })
        .collect();
    (code.len() == 8 && code.bytes().all(|b| CODE_ALPHABET.contains(&b))).then_some(code)
}

fn url_safe(value: &str) -> bool {
    value
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

fn valid_secret(secret: &str) -> bool {
    secret.len() == 43 && url_safe(secret)
}

fn valid_challenge(challenge: &str) -> bool {
    challenge.len() == 43 && url_safe(challenge)
}

/// PKCE S256: `base64url(sha256(verifier)) == challenge`, compared in constant time.
fn verifier_matches(verifier: &str, challenge: &str) -> bool {
    if !(43..=128).contains(&verifier.len()) || !url_safe(verifier) {
        return false;
    }
    let computed = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
    computed.len() == challenge.len()
        && computed
            .bytes()
            .zip(challenge.bytes())
            .fold(0u8, |acc, (a, b)| acc | (a ^ b))
            == 0
}

/// Plain text, no control characters, at most 64 chars. Shown, never trusted.
fn clean_label(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .filter(|c| !c.is_control())
        .take(DEVICE_LABEL_MAX)
        .collect();
    let cleaned = cleaned.trim().to_string();
    if cleaned.is_empty() {
        "Телефон".into()
    } else {
        cleaned
    }
}

/// `an***@example.com`.
pub(crate) fn mask_email(email: &str) -> String {
    match email.split_once('@') {
        Some((local, domain)) if !local.is_empty() => {
            let keep = local.chars().count().saturating_sub(1).clamp(1, 2);
            let head: String = local.chars().take(keep).collect();
            format!("{head}***@{domain}")
        }
        _ => "***".into(),
    }
}

fn session_label(platform: &str) -> &'static str {
    if platform == "ios" {
        "приложение · iOS"
    } else {
        "приложение · Android"
    }
}

// ---------------------------------------------------------------------- store

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum PairErr {
    /// Unknown code/secret/id — or not yours to see.
    NotFound,
    InvalidRequest,
    Expired,
    AlreadyClaimed,
    Cancelled,
    /// Wrong verifier, or the pairing was already used up.
    Rejected,
    NotClaimed,
    Internal(String),
}

impl From<String> for PairErr {
    fn from(e: String) -> Self {
        PairErr::Internal(e)
    }
}

pub(crate) struct Created {
    pub pairing_id: String,
    pub secret: String,
    pub code: String,
    pub expires_at: i64,
}

pub(crate) struct Claimed {
    pub pairing_id: String,
    pub user_id: String,
    pub match_number: i64,
    pub expires_at: i64,
}

pub(crate) enum Lookup<'a> {
    Secret(&'a str),
    Code(&'a str),
}

/// Where an exchange stands before anything is minted.
pub(crate) enum ExchangeState {
    /// 202: not approved yet (`pending`/`claimed`).
    Waiting(&'static str),
    Approved {
        user_id: String,
        platform: String,
        device_label: String,
    },
}

pub(crate) struct Issued {
    pub token: String,
    pub user_id: String,
}

struct Row {
    user_id: String,
    creator: String,
    status: String,
    challenge: Option<String>,
    device_label: Option<String>,
    platform: Option<String>,
    match_number: Option<i64>,
    expires_at: i64,
    issued_session: Option<String>,
}

const ROW_COLUMNS: &str = "user_id,creator_session_hash,status,code_challenge,device_label,platform,match_number,expires_at,issued_session_hash";

fn read_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<Row> {
    Ok(Row {
        user_id: r.get(0)?,
        creator: r.get(1)?,
        status: r.get(2)?,
        challenge: r.get(3)?,
        device_label: r.get(4)?,
        platform: r.get(5)?,
        match_number: r.get(6)?,
        expires_at: r.get(7)?,
        issued_session: r.get(8)?,
    })
}

fn load(conn: &Connection, id: &str) -> Result<Option<Row>, String> {
    conn.query_row(
        &format!("SELECT {ROW_COLUMNS} FROM phone_pairings WHERE pairing_id=?1"),
        params![id],
        read_row,
    )
    .optional()
    .map_err(db_err)
}

/// Lapsed unfinished pairings become `expired` (time is never extended by use).
fn expire_stale(conn: &Connection, now: i64) -> Result<(), String> {
    conn.execute(
        "UPDATE phone_pairings SET status='expired' WHERE status IN ('pending','claimed','approved') AND expires_at<=?1",
        params![now],
    )
    .map_err(db_err)?;
    Ok(())
}

impl WorkspaceStore {
    /// The hub just handed `token` to a browser as its sign-in cookie.
    pub(crate) fn mark_browser_session(&self, token: &str) {
        if let Ok(conn) = self.conn.lock() {
            let _ = conn.execute(
                "UPDATE auth_sessions SET browser=1 WHERE token_hash=?1",
                params![hash_token(token)],
            );
        }
    }

    /// May this session open a pairing? An ordinary, second-factor-satisfied
    /// sign-in of `user_id`: not a pending-MFA one, not a service pass or sign-in,
    /// not a support grant, not a root-minted tool session.
    pub(crate) fn session_may_pair(&self, session_hash: &str, user_id: &str) -> bool {
        if crate::support_access::is_support_user(user_id) {
            return false;
        }
        let Ok(conn) = self.conn.lock() else {
            return false;
        };
        conn.query_row(
            "SELECT 1 FROM auth_sessions WHERE token_hash=?1 AND user_id=?2 AND expires_at>?3 \
             AND ui_scope IS NULL AND mfa_pending=0 AND service_workspace_id IS NULL \
             AND service_issuer IS NULL AND fixed_expiry=0 AND browser=1 AND mfa_enrol=0 \
             AND COALESCE(label,'') NOT LIKE 'tool:%' AND COALESCE(label,'') NOT LIKE 'service:%'",
            params![session_hash, user_id, now_ms()],
            |_| Ok(()),
        )
        .optional()
        .map(|row| row.is_some())
        .unwrap_or(false)
    }

    pub(crate) fn pairing_create(
        &self,
        user_id: &str,
        session_hash: &str,
        now: i64,
    ) -> Result<Created, String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "workspace database lock poisoned".to_string())?;
        expire_stale(&conn, now)?;
        conn.execute(
            "DELETE FROM phone_pairings WHERE expires_at<?1",
            params![now - KEEP_FINAL_MS],
        )
        .map_err(db_err)?;
        // A new pairing from this web session replaces its earlier ones; and
        // the person never holds more than three open at once.
        conn.execute(
            "UPDATE phone_pairings SET status='cancelled' WHERE user_id=?1 AND creator_session_hash=?2 AND status IN ('pending','claimed','approved')",
            params![user_id, session_hash],
        )
        .map_err(db_err)?;
        conn.execute(
            "UPDATE phone_pairings SET status='cancelled' WHERE pairing_id IN (\
               SELECT pairing_id FROM phone_pairings WHERE user_id=?1 AND status IN ('pending','claimed','approved') \
               ORDER BY created_at ASC, rowid ASC \
               LIMIT MAX(0,(SELECT COUNT(*) FROM phone_pairings WHERE user_id=?1 AND status IN ('pending','claimed','approved'))-?2))",
            params![user_id, MAX_OPEN_PER_USER - 1],
        )
        .map_err(db_err)?;
        let pairing_id = Uuid::new_v4().to_string();
        let expires_at = now + PAIRING_TTL_MS;
        for _ in 0..3 {
            let secret = new_secret()?;
            let code = new_code()?;
            let inserted = conn.execute(
                "INSERT INTO phone_pairings(pairing_id,user_id,creator_session_hash,secret_hash,code_hash,status,created_at,expires_at) \
                 VALUES(?1,?2,?3,?4,?5,'pending',?6,?7)",
                params![
                    pairing_id,
                    user_id,
                    session_hash,
                    sha("pair-secret", &secret),
                    sha("pair-code", &code),
                    now,
                    expires_at
                ],
            );
            match inserted {
                Ok(_) => {
                    return Ok(Created {
                        pairing_id,
                        secret,
                        code,
                        expires_at,
                    })
                }
                // A hash collision (never in practice): draw again.
                Err(rusqlite::Error::SqliteFailure(e, _))
                    if e.code == rusqlite::ErrorCode::ConstraintViolation => {}
                Err(e) => return Err(db_err(e)),
            }
        }
        Err("could not allocate a pairing".into())
    }

    /// The phone's side. First claim wins.
    pub(crate) fn pairing_claim(
        &self,
        lookup: Lookup<'_>,
        challenge: &str,
        device_label: &str,
        platform: &str,
        now: i64,
    ) -> Result<Claimed, PairErr> {
        if !valid_challenge(challenge) || !matches!(platform, "ios" | "android") {
            return Err(PairErr::InvalidRequest);
        }
        let (column, hash) = match lookup {
            Lookup::Secret(secret) if valid_secret(secret) => {
                ("secret_hash", sha("pair-secret", secret))
            }
            Lookup::Code(code) => match normalize_code(code) {
                Some(code) => ("code_hash", sha("pair-code", &code)),
                None => return Err(PairErr::NotFound),
            },
            Lookup::Secret(_) => return Err(PairErr::NotFound),
        };
        let conn = self
            .conn
            .lock()
            .map_err(|_| PairErr::Internal("workspace database lock poisoned".into()))?;
        expire_stale(&conn, now)?;
        let found: Option<(String, Row)> = conn
            .query_row(
                &format!("SELECT pairing_id,{ROW_COLUMNS} FROM phone_pairings WHERE {column}=?1"),
                params![hash],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        Row {
                            user_id: r.get(1)?,
                            creator: r.get(2)?,
                            status: r.get(3)?,
                            challenge: r.get(4)?,
                            device_label: r.get(5)?,
                            platform: r.get(6)?,
                            match_number: r.get(7)?,
                            expires_at: r.get(8)?,
                            issued_session: r.get(9)?,
                        },
                    ))
                },
            )
            .optional()
            .map_err(db_err)?;
        let Some((id, row)) = found else {
            return Err(PairErr::NotFound);
        };
        match row.status.as_str() {
            "pending" => {}
            "expired" => return Err(PairErr::Expired),
            "cancelled" => return Err(PairErr::Cancelled),
            _ => return Err(PairErr::AlreadyClaimed),
        }
        let match_number = new_match_number()?;
        let won = conn
            .execute(
                "UPDATE phone_pairings SET status='claimed',code_challenge=?2,device_label=?3,platform=?4,match_number=?5,claimed_at=?6 \
                 WHERE pairing_id=?1 AND status='pending' AND expires_at>?6",
                params![id, challenge, clean_label(device_label), platform, match_number, now],
            )
            .map_err(db_err)?;
        if won == 0 {
            return Err(PairErr::AlreadyClaimed);
        }
        Ok(Claimed {
            pairing_id: id,
            user_id: row.user_id,
            match_number,
            expires_at: row.expires_at,
        })
    }

    /// The creator's view; anybody else (another user, another session) gets `None`.
    pub(crate) fn pairing_view(
        &self,
        id: &str,
        user_id: &str,
        session_hash: &str,
        now: i64,
    ) -> Result<Option<Value>, String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "workspace database lock poisoned".to_string())?;
        expire_stale(&conn, now)?;
        let Some(row) = load(&conn, id)? else {
            return Ok(None);
        };
        if row.user_id != user_id || row.creator != session_hash {
            return Ok(None);
        }
        let mut view = json!({"status": row.status, "expiresAt": row.expires_at});
        if matches!(row.status.as_str(), "claimed" | "approved" | "issued") {
            view["deviceLabel"] = json!(row.device_label);
            view["platform"] = json!(row.platform);
            view["matchNumber"] = json!(row.match_number);
        }
        Ok(Some(view))
    }

    /// `claimed → approved`. Pressing twice is fine; anything else is refused.
    pub(crate) fn pairing_approve(
        &self,
        id: &str,
        user_id: &str,
        session_hash: &str,
        now: i64,
    ) -> Result<(), PairErr> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| PairErr::Internal("workspace database lock poisoned".into()))?;
        expire_stale(&conn, now)?;
        let Some(row) = load(&conn, id)? else {
            return Err(PairErr::NotFound);
        };
        if row.user_id != user_id || row.creator != session_hash {
            return Err(PairErr::NotFound);
        }
        match row.status.as_str() {
            "approved" | "issued" => return Ok(()),
            "pending" => return Err(PairErr::NotClaimed),
            "expired" => return Err(PairErr::Expired),
            "cancelled" => return Err(PairErr::Cancelled),
            _ => {}
        }
        let moved = conn
            .execute(
                "UPDATE phone_pairings SET status='approved',approved_at=?2 WHERE pairing_id=?1 AND status='claimed' AND expires_at>?2",
                params![id, now],
            )
            .map_err(db_err)?;
        if moved == 1 {
            Ok(())
        } else {
            Err(PairErr::Expired)
        }
    }

    /// Any non-final state → `cancelled`. An already `issued` pairing also ends
    /// the session it minted; the id of that session is returned so the caller
    /// can close its sockets. Terminal states are left as they are.
    pub(crate) fn pairing_cancel(
        &self,
        id: &str,
        user_id: &str,
        session_hash: &str,
        now: i64,
    ) -> Result<(String, Option<String>), PairErr> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| PairErr::Internal("workspace database lock poisoned".into()))?;
        expire_stale(&conn, now)?;
        let Some(row) = load(&conn, id)? else {
            return Err(PairErr::NotFound);
        };
        if row.user_id != user_id || row.creator != session_hash {
            return Err(PairErr::NotFound);
        }
        let mut revoked = None;
        match row.status.as_str() {
            "pending" | "claimed" | "approved" | "issued" => {
                let moved = conn
                    .execute(
                        "UPDATE phone_pairings SET status='cancelled' WHERE pairing_id=?1 AND status=?2",
                        params![id, row.status],
                    )
                    .map_err(db_err)?;
                if moved == 1 && row.status == "issued" {
                    if let Some(hash) = &row.issued_session {
                        let gone = conn
                            .execute(
                                "DELETE FROM auth_sessions WHERE token_hash=?1 AND user_id=?2",
                                params![hash, user_id],
                            )
                            .map_err(db_err)?;
                        if gone > 0 {
                            revoked = Some(hash.clone());
                        }
                    }
                }
                Ok(("cancelled".into(), revoked))
            }
            other => Ok((other.to_string(), None)),
        }
    }

    /// Phone side, step one of exchange: prove possession and learn where it stands.
    pub(crate) fn pairing_exchange_check(
        &self,
        id: &str,
        verifier: &str,
        now: i64,
    ) -> Result<ExchangeState, PairErr> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| PairErr::Internal("workspace database lock poisoned".into()))?;
        expire_stale(&conn, now)?;
        let Some(row) = load(&conn, id)? else {
            return Err(PairErr::NotFound);
        };
        // A pairing nobody claimed has no challenge to prove against.
        let Some(challenge) = row.challenge.as_deref() else {
            return Err(PairErr::Rejected);
        };
        if !verifier_matches(verifier, challenge) {
            return Err(PairErr::Rejected);
        }
        match row.status.as_str() {
            "claimed" => Ok(ExchangeState::Waiting("claimed")),
            "approved" => Ok(ExchangeState::Approved {
                user_id: row.user_id,
                platform: row.platform.unwrap_or_default(),
                device_label: row.device_label.unwrap_or_default(),
            }),
            "expired" => Err(PairErr::Expired),
            "cancelled" => Err(PairErr::Cancelled),
            _ => Err(PairErr::Rejected),
        }
    }

    /// Step two: `approved → issued` and the native session, in ONE transaction,
    /// so a pairing mints at most one session and never mints without issuing.
    /// The session is the person's own, second factor satisfied by the approving
    /// web session, labelled so «Где я вошёл» lists it.
    #[cfg(test)]
    pub(crate) fn pairing_issue(&self, id: &str, now: i64) -> Result<Issued, PairErr> {
        self.pairing_issue_audited(id, now, None)
    }

    /// `audit`: the workspace and metadata of the `auth.phone_paired` row,
    /// written in the SAME transaction — no session without its audit trail.
    pub(crate) fn pairing_issue_audited(
        &self,
        id: &str,
        now: i64,
        audit: Option<(&str, &Value)>,
    ) -> Result<Issued, PairErr> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| PairErr::Internal("workspace database lock poisoned".into()))?;
        let tx = conn.unchecked_transaction().map_err(db_err)?;
        let Some(row) = load(&tx, id)? else {
            return Err(PairErr::NotFound);
        };
        let platform = row.platform.clone().unwrap_or_default();
        let token = opaque_token();
        let session_hash = hash_token(&token);
        let moved = tx
            .execute(
                "UPDATE phone_pairings SET status='issued',issued_at=?2,issued_session_hash=?3 \
                 WHERE pairing_id=?1 AND status='approved' AND expires_at>?2 \
                 AND EXISTS(SELECT 1 FROM auth_sessions WHERE token_hash=phone_pairings.creator_session_hash AND expires_at>?2)",
                params![id, now, session_hash],
            )
            .map_err(db_err)?;
        if moved == 0 {
            return Err(PairErr::Rejected);
        }
        tx.execute(
            "INSERT INTO auth_sessions(token_hash,user_id,expires_at,created_at,mfa_pending,label) VALUES(?1,?2,?3,?4,0,?5)",
            params![
                session_hash,
                row.user_id,
                now + NATIVE_SESSION_DAYS * 24 * 60 * 60 * 1000,
                now,
                session_label(&platform)
            ],
        )
        .map_err(db_err)?;
        if let Some((workspace_id, meta)) = audit {
            crate::workspace::insert_audit(
                &tx,
                workspace_id,
                &row.user_id,
                "auth.phone_paired",
                "user",
                &row.user_id,
                meta,
            )
            .map_err(PairErr::Internal)?;
        }
        tx.commit().map_err(db_err)?;
        Ok(Issued {
            token,
            user_id: row.user_id,
        })
    }

    /// Withdraw a pairing the hub itself refuses to finish (the person is no
    /// longer active): `claimed|approved → cancelled`.
    pub(crate) fn pairing_abort(&self, id: &str) {
        if let Ok(conn) = self.conn.lock() {
            let _ = conn.execute(
                "UPDATE phone_pairings SET status='cancelled' WHERE pairing_id=?1 AND status IN ('pending','claimed','approved')",
                params![id],
            );
        }
    }

    fn pairing_account(&self, user_id: &str) -> Option<(String, String)> {
        let conn = self.conn.lock().ok()?;
        conn.query_row(
            "SELECT COALESCE(full_name,''),COALESCE(email,'') FROM users WHERE user_id=?1",
            params![user_id],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
        )
        .optional()
        .ok()
        .flatten()
    }
}

// ------------------------------------------------------------------- handlers

fn reply(status: StatusCode, code: &str, message: &str) -> Response {
    (status, Json(json!({"error": code, "message": message}))).into_response()
}

fn no_store(mut response: Response) -> Response {
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

fn refuse(error: PairErr) -> Response {
    match error {
        PairErr::NotFound => reply(
            StatusCode::NOT_FOUND,
            "invalid_code",
            "Код не найден. Проверьте его или создайте новый на компьютере.",
        ),
        PairErr::InvalidRequest => reply(
            StatusCode::BAD_REQUEST,
            "invalid_request",
            "Не удалось разобрать запрос.",
        ),
        PairErr::Expired => reply(
            StatusCode::GONE,
            "expired",
            "Время вышло. Создайте новый код на компьютере.",
        ),
        PairErr::AlreadyClaimed => reply(
            StatusCode::CONFLICT,
            "already_claimed",
            "Этот код уже использован другим телефоном.",
        ),
        PairErr::Cancelled => reply(
            StatusCode::GONE,
            "cancelled",
            "Подключение отменено на компьютере.",
        ),
        PairErr::Rejected => reply(StatusCode::FORBIDDEN, "rejected", "Подключение отклонено."),
        PairErr::NotClaimed => reply(
            StatusCode::CONFLICT,
            "not_claimed",
            "Телефон ещё не отсканировал код.",
        ),
        PairErr::Internal(message) => store_failure(message),
    }
}

fn account_inactive() -> Response {
    reply(
        StatusCode::FORBIDDEN,
        "account_inactive",
        "Аккаунт сейчас не активен.",
    )
}

fn rate_limited(retry_after: i64) -> Response {
    let mut response = reply(
        StatusCode::TOO_MANY_REQUESTS,
        "rate_limited",
        "Слишком много попыток. Подождите немного и повторите.",
    );
    if let Ok(value) = HeaderValue::from_str(&retry_after.to_string()) {
        response.headers_mut().insert(header::RETRY_AFTER, value);
    }
    response
}

/// The creator: an ordinary web session of an active person, and its hash.
fn creator(st: &AppState, headers: &HeaderMap, user: &str) -> Result<String, Response> {
    // Cookie only: a phone's bearer must never mint more phone sessions for
    // itself (a stolen token would otherwise clone itself past a revoke).
    let hash = crate::auth_cookie_token(headers)
        .filter(
            |token| matches!(st.workspaces.authenticate(token), Ok(Some((ref u, _))) if u == user),
        )
        .map(|token| crate::workspace::hash_token(&token))
        .filter(|hash| st.workspaces.session_may_pair(hash, user))
        .ok_or_else(|| {
            reply(
                StatusCode::FORBIDDEN,
                "rejected",
                "С этого входа телефон подключить нельзя. Войдите в обычном окне браузера.",
            )
        })?;
    Ok(hash)
}

fn audit(st: &AppState, user: &str, action: &str, meta: Value) {
    if let Some(workspace_id) = st.workspaces.audit_workspace_for(user) {
        let _ = st
            .workspaces
            .audit(&workspace_id, user, action, "user", user, &meta);
    }
}

/// `POST /api/auth/pairings` — the signed-in web starts a pairing.
pub(crate) async fn api_create(State(st): State<AppState>, headers: HeaderMap) -> Response {
    let user = gate!(mutation_user(&headers, &st));
    gate!(require_active(&st, &user));
    let session = gate!(creator(&st, &headers, &user));
    let created = match st.workspaces.pairing_create(&user, &session, now_ms()) {
        Ok(created) => created,
        Err(error) => return store_failure(error),
    };
    let origin = crate::host_enroll::app_origin(&st.public_url, &headers);
    let link = format!("{origin}/pair#p={}", created.secret);
    let Some(qr_svg) = crate::host_enroll::qr_svg(&link) else {
        return store_failure("could not draw the QR code");
    };
    no_store(
        Json(json!({
            "pairingId": created.pairing_id,
            "code": display_code(&created.code),
            "qrSvg": qr_svg,
            "link": link,
            "expiresAt": created.expires_at,
        }))
        .into_response(),
    )
}

/// `GET /api/auth/pairings/{id}` — the creator polls.
pub(crate) async fn api_status(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Response {
    let user = gate!(super::authenticated_user(&headers, &st));
    let Some(session) = crate::workspace_api::current_session(&headers, &st) else {
        return refuse(PairErr::NotFound);
    };
    match st.workspaces.pairing_view(&id, &user, &session, now_ms()) {
        Ok(Some(view)) => no_store(Json(view).into_response()),
        Ok(None) => refuse(PairErr::NotFound),
        Err(error) => store_failure(error),
    }
}

/// `POST /api/auth/pairings/{id}/approve` — «Подключить».
pub(crate) async fn api_approve(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Response {
    let user = gate!(mutation_user(&headers, &st));
    gate!(require_active(&st, &user));
    let session = gate!(creator(&st, &headers, &user));
    match st
        .workspaces
        .pairing_approve(&id, &user, &session, now_ms())
    {
        Ok(()) => no_store(Json(json!({"status": "approved"})).into_response()),
        Err(error) => refuse(error),
    }
}

/// `POST /api/auth/pairings/{id}/cancel` — «Отклонить» / «Отмена»; after the
/// phone got in, it signs that phone out.
///
/// Not behind `require_active`: it only takes access away (the same reasoning
/// as `api_revoke_session`).
pub(crate) async fn api_cancel(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Response {
    let user = gate!(mutation_user(&headers, &st));
    let Some(session) = crate::workspace_api::current_session(&headers, &st) else {
        return refuse(PairErr::NotFound);
    };
    match st.workspaces.pairing_cancel(&id, &user, &session, now_ms()) {
        Ok((status, revoked)) => {
            if let Some(hash) = revoked {
                // The same path as «Выйти на устройстве»: the row is gone, the
                // hub re-derives every open socket and drops the phone's.
                audit(
                    &st,
                    &user,
                    "auth.session_revoked",
                    json!({"id": hash, "via": "phone_pairing"}),
                );
                st.hub.send(HubCmd::RefreshWorkspaceState);
            }
            no_store(Json(json!({"status": status})).into_response())
        }
        Err(error) => refuse(error),
    }
}

/// Count `key` in its window; `Err` carries the seconds until the oldest hit leaves.
fn window_check(st: &AppState, keys: &[(&str, usize, i64)]) -> Result<(), i64> {
    let Ok(mut log) = st.window_log.lock() else {
        return Err(60);
    };
    let now = crate::workspace_api::chrono_now_ms();
    let mut recorded = Vec::new();
    for (key, limit, window) in keys {
        match log.check(key, *limit, *window, now) {
            Ok(under) => recorded.push((under, *window)),
            Err(()) => return Err(window / 1000),
        }
    }
    for (key, window) in recorded {
        log.record(&key, window, now);
    }
    Ok(())
}

fn address_key(peer: std::net::SocketAddr, headers: &HeaderMap) -> String {
    let ip = client_address(peer, headers);
    crate::rate_window::rate_ip(Some(&ip)).unwrap_or_else(|| "?".into())
}

/// `POST /api/auth/pairings/claim` — the phone, no credential.
pub(crate) async fn api_claim(
    ConnectInfo(peer): ConnectInfo<std::net::SocketAddr>,
    State(st): State<AppState>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    let ip = address_key(peer, &headers);
    let minute = format!("pair-claim-m:{ip}");
    let hour = format!("pair-claim-h:{ip}");
    // Every attempt counts, the right ones too.
    if let Err(retry) = window_check(
        &st,
        &[
            (&minute, CLAIMS_PER_MINUTE, 60 * 1000),
            (&hour, CLAIMS_PER_HOUR, 60 * 60 * 1000),
        ],
    ) {
        return rate_limited(retry);
    }
    let text = |key: &str| body.get(key).and_then(Value::as_str).unwrap_or("");
    let lookup = match (text("secret"), text("code")) {
        ("", "") => return refuse(PairErr::NotFound),
        ("", code) => Lookup::Code(code),
        (secret, _) => Lookup::Secret(secret),
    };
    let claimed = match st.workspaces.pairing_claim(
        lookup,
        text("codeChallenge"),
        text("deviceLabel"),
        text("platform"),
        now_ms(),
    ) {
        Ok(claimed) => claimed,
        Err(error) => return refuse(error),
    };
    if access_gate_state(&st.workspaces, &claimed.user_id).is_err() {
        st.workspaces.pairing_abort(&claimed.pairing_id);
        return account_inactive();
    }
    let (name, email) = st
        .workspaces
        .pairing_account(&claimed.user_id)
        .unwrap_or_default();
    let masked = mask_email(&email);
    no_store(
        Json(json!({
            "pairingId": claimed.pairing_id,
            "matchNumber": claimed.match_number,
            "hub": crate::host_enroll::app_origin(&st.public_url, &headers),
            "account": {
                "name": if name.trim().is_empty() { masked.clone() } else { name },
                "emailMasked": masked,
            },
            "expiresAt": claimed.expires_at,
        }))
        .into_response(),
    )
}

/// `POST /api/auth/pairings/exchange` — the phone picks the session up, once.
pub(crate) async fn api_exchange(
    ConnectInfo(peer): ConnectInfo<std::net::SocketAddr>,
    State(st): State<AppState>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    let key = format!("pair-exchange:{}", address_key(peer, &headers));
    if let Err(retry) = window_check(&st, &[(&key, EXCHANGES_PER_MINUTE, 60 * 1000)]) {
        return rate_limited(retry);
    }
    let text = |key: &str| body.get(key).and_then(Value::as_str).unwrap_or("");
    let (id, verifier) = (text("pairingId"), text("codeVerifier"));
    let now = now_ms();
    let (user_id, platform, device_label) =
        match st.workspaces.pairing_exchange_check(id, verifier, now) {
            Ok(ExchangeState::Waiting(status)) => {
                return no_store(
                    (
                        StatusCode::ACCEPTED,
                        Json(json!({"error": "not_approved", "status": status})),
                    )
                        .into_response(),
                )
            }
            Ok(ExchangeState::Approved {
                user_id,
                platform,
                device_label,
            }) => (user_id, platform, device_label),
            Err(error) => return refuse(error),
        };
    // The person may have been suspended since they pressed «Подключить».
    if access_gate_state(&st.workspaces, &user_id).is_err() {
        st.workspaces.pairing_abort(id);
        return account_inactive();
    }
    let audit_ws = st.workspaces.audit_workspace_for(&user_id);
    let meta = json!({"platform": platform, "deviceLabel": device_label});
    match st
        .workspaces
        .pairing_issue_audited(id, now, audit_ws.as_deref().map(|ws| (ws, &meta)))
    {
        Ok(issued) => {
            no_store(Json(json!({"token": issued.token, "userId": issued.user_id})).into_response())
        }
        Err(error) => refuse(error),
    }
}

// ---------------------------------------------------------------------- tests

#[cfg(test)]
mod tests {
    use super::*;
    use crate::account::tests::{app_state, cleanup, temp_db};

    const USER: &str = "u1";
    const PEER: &str = "203.0.113.7:5555";

    fn challenge_for(verifier: &str) -> String {
        URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()))
    }

    fn verifier() -> String {
        "v".repeat(43)
    }

    fn store() -> (WorkspaceStore, String, String) {
        let s = WorkspaceStore::open_memory();
        s.ensure_user(USER, "anna@example.com", Some("Анна"))
            .unwrap();
        s.activate_access(USER, "tests").unwrap();
        let token = s.create_auth_session(USER, 7).unwrap();
        s.mark_browser_session(&token);
        let hash = hash_token(&token);
        (s, token, hash)
    }

    fn claim(s: &WorkspaceStore, lookup: Lookup<'_>, now: i64) -> Result<Claimed, PairErr> {
        s.pairing_claim(lookup, &challenge_for(&verifier()), "iPhone", "ios", now)
    }

    #[test]
    fn happy_path_issues_a_labelled_native_session_once() {
        let (s, _token, hash) = store();
        let now = now_ms();
        let created = s.pairing_create(USER, &hash, now).unwrap();
        assert_eq!(created.secret.len(), 43);
        assert_eq!(created.code.len(), 8);
        assert_eq!(created.expires_at, now + PAIRING_TTL_MS);
        assert_eq!(
            s.pairing_view(&created.pairing_id, USER, &hash, now)
                .unwrap()
                .unwrap()["status"],
            "pending"
        );

        let claimed = claim(&s, Lookup::Secret(&created.secret), now + 1).unwrap();
        assert!((10..=99).contains(&claimed.match_number));
        assert_eq!(claimed.user_id, USER);
        let view = s
            .pairing_view(&created.pairing_id, USER, &hash, now + 2)
            .unwrap()
            .unwrap();
        assert_eq!(view["status"], "claimed");
        assert_eq!(view["deviceLabel"], "iPhone");
        assert_eq!(view["matchNumber"], claimed.match_number);

        // Before the person presses «Подключить» the phone only waits.
        assert!(matches!(
            s.pairing_exchange_check(&created.pairing_id, &verifier(), now + 3),
            Ok(ExchangeState::Waiting("claimed"))
        ));
        s.pairing_approve(&created.pairing_id, USER, &hash, now + 4)
            .unwrap();
        assert!(matches!(
            s.pairing_exchange_check(&created.pairing_id, &verifier(), now + 5),
            Ok(ExchangeState::Approved { .. })
        ));
        let issued = s.pairing_issue(&created.pairing_id, now + 5).unwrap();
        assert_eq!(issued.user_id, USER);
        let (user, _) = s.authenticate(&issued.token).unwrap().unwrap();
        assert_eq!(user, USER);
        let list = s.list_sessions(USER).unwrap();
        assert!(list.iter().any(|x| x["label"] == "приложение · iOS"));
        // Exactly once.
        assert_eq!(
            s.pairing_issue(&created.pairing_id, now + 6).err(),
            Some(PairErr::Rejected)
        );
        assert_eq!(
            s.pairing_exchange_check(&created.pairing_id, &verifier(), now + 6)
                .err(),
            Some(PairErr::Rejected)
        );
        assert_eq!(
            s.pairing_view(&created.pairing_id, USER, &hash, now + 7)
                .unwrap()
                .unwrap()["status"],
            "issued"
        );
    }

    #[test]
    fn second_claim_is_already_claimed_and_wrong_verifier_is_refused() {
        let (s, _t, hash) = store();
        let c = s.pairing_create(USER, &hash, 1_000).unwrap();
        claim(&s, Lookup::Secret(&c.secret), 1_001).unwrap();
        assert_eq!(
            claim(&s, Lookup::Secret(&c.secret), 1_002).err(),
            Some(PairErr::AlreadyClaimed)
        );
        assert_eq!(
            claim(&s, Lookup::Code(&c.code), 1_002).err(),
            Some(PairErr::AlreadyClaimed)
        );
        s.pairing_approve(&c.pairing_id, USER, &hash, 1_003)
            .unwrap();
        assert_eq!(
            s.pairing_exchange_check(&c.pairing_id, &"w".repeat(43), 1_004)
                .err(),
            Some(PairErr::Rejected)
        );
        assert_eq!(
            s.pairing_exchange_check(&c.pairing_id, "short", 1_004)
                .err(),
            Some(PairErr::Rejected)
        );
        // The right holder still gets in afterwards.
        assert!(s
            .pairing_exchange_check(&c.pairing_id, &verifier(), 1_005)
            .is_ok());
    }

    #[test]
    fn code_accepts_dash_lowercase_and_look_alikes() {
        let (s, _t, hash) = store();
        let c = s.pairing_create(USER, &hash, 1_000).unwrap();
        let typed = format!("{}-{}", &c.code[..4], &c.code[4..]).to_lowercase();
        assert_eq!(normalize_code(&typed).as_deref(), Some(c.code.as_str()));
        assert!(claim(&s, Lookup::Code(&format!(" {typed} ")), 1_001).is_ok());
        assert_eq!(normalize_code("o0Il-1l1l").as_deref(), Some("00111111"));
        assert_eq!(normalize_code("ABCD-EFG"), None);
        assert_eq!(normalize_code("ABCD-EFGU"), None);
        assert_eq!(display_code("ABCDEFGH"), "ABCD-EFGH");
    }

    #[test]
    fn unknown_secret_and_code_are_invalid() {
        let (s, _t, _h) = store();
        assert_eq!(
            claim(&s, Lookup::Secret(&"A".repeat(43)), 1).err(),
            Some(PairErr::NotFound)
        );
        assert_eq!(
            claim(&s, Lookup::Secret("x"), 1).err(),
            Some(PairErr::NotFound)
        );
        assert_eq!(
            claim(&s, Lookup::Code("ZZZZ-ZZZZ"), 1).err(),
            Some(PairErr::NotFound)
        );
    }

    #[test]
    fn exchange_before_approval_waits_and_expiry_ends_it_for_good() {
        let (s, _t, hash) = store();
        let c = s.pairing_create(USER, &hash, 0).unwrap();
        // Nobody claimed it yet: nothing to prove against.
        assert_eq!(
            s.pairing_exchange_check(&c.pairing_id, &verifier(), 1)
                .err(),
            Some(PairErr::Rejected)
        );
        claim(&s, Lookup::Secret(&c.secret), 2).unwrap();
        assert!(matches!(
            s.pairing_exchange_check(&c.pairing_id, &verifier(), 3),
            Ok(ExchangeState::Waiting(_))
        ));
        s.pairing_approve(&c.pairing_id, USER, &hash, 4).unwrap();
        // Five minutes after creation, polling does not extend it.
        let late = PAIRING_TTL_MS;
        assert_eq!(
            s.pairing_exchange_check(&c.pairing_id, &verifier(), late)
                .err(),
            Some(PairErr::Expired)
        );
        assert_eq!(
            s.pairing_issue(&c.pairing_id, late).err(),
            Some(PairErr::Rejected)
        );
        assert_eq!(
            s.pairing_view(&c.pairing_id, USER, &hash, late)
                .unwrap()
                .unwrap()["status"],
            "expired"
        );
        // A lapsed pairing cannot be claimed, nor approved.
        let d = s.pairing_create(USER, &hash, 10).unwrap();
        assert_eq!(
            claim(&s, Lookup::Secret(&d.secret), 10 + PAIRING_TTL_MS).err(),
            Some(PairErr::Expired)
        );
        assert_eq!(
            s.pairing_approve(&d.pairing_id, USER, &hash, 10 + PAIRING_TTL_MS)
                .err(),
            Some(PairErr::Expired)
        );
    }

    #[test]
    fn signing_out_the_approving_browser_stops_the_phone_session() {
        let (s, token, hash) = store();
        let t = now_ms();
        let c = s.pairing_create(USER, &hash, t).unwrap();
        claim(&s, Lookup::Secret(&c.secret), t + 1).unwrap();
        s.pairing_approve(&c.pairing_id, USER, &hash, t + 2)
            .unwrap();
        // «Выйти» in the browser after «Подключить», before the phone's exchange.
        assert!(s.logout(&token));
        assert_eq!(
            s.pairing_issue(&c.pairing_id, t + 3).err(),
            Some(PairErr::Rejected)
        );
    }

    #[test]
    fn cancel_after_issue_revokes_the_session() {
        let (s, _t, hash) = store();
        let t = now_ms();
        let c = s.pairing_create(USER, &hash, t).unwrap();
        claim(&s, Lookup::Secret(&c.secret), t + 1).unwrap();
        s.pairing_approve(&c.pairing_id, USER, &hash, t + 2)
            .unwrap();
        let issued = s.pairing_issue(&c.pairing_id, t + 3).unwrap();
        assert!(s.authenticate(&issued.token).unwrap().is_some());
        let (status, revoked) = s.pairing_cancel(&c.pairing_id, USER, &hash, t + 4).unwrap();
        assert_eq!(status, "cancelled");
        assert_eq!(revoked.as_deref(), Some(hash_token(&issued.token).as_str()));
        assert!(s.authenticate(&issued.token).unwrap().is_none());
        // The web session that cancelled is untouched.
        assert!(s.session_may_pair(&hash, USER));
        // Cancelling again is harmless.
        assert_eq!(
            s.pairing_cancel(&c.pairing_id, USER, &hash, t + 5)
                .unwrap()
                .0,
            "cancelled"
        );
        // A cancelled pairing can no longer be exchanged.
        assert_eq!(
            s.pairing_exchange_check(&c.pairing_id, &verifier(), t + 6)
                .err(),
            Some(PairErr::Cancelled)
        );
    }

    #[test]
    fn another_session_or_user_sees_and_approves_nothing() {
        let (s, _t, hash) = store();
        s.ensure_user("u2", "other@x", None).unwrap();
        let other_user = hash_token(&s.create_auth_session("u2", 7).unwrap());
        let other_session = hash_token(&s.create_auth_session(USER, 7).unwrap());
        let c = s.pairing_create(USER, &hash, 1_000).unwrap();
        claim(&s, Lookup::Secret(&c.secret), 1_001).unwrap();
        for (user, session) in [("u2", &other_user), (USER, &other_session)] {
            assert!(s
                .pairing_view(&c.pairing_id, user, session, 1_002)
                .unwrap()
                .is_none());
            assert_eq!(
                s.pairing_approve(&c.pairing_id, user, session, 1_002).err(),
                Some(PairErr::NotFound)
            );
            assert_eq!(
                s.pairing_cancel(&c.pairing_id, user, session, 1_002).err(),
                Some(PairErr::NotFound)
            );
        }
        // Still claimed, untouched.
        assert_eq!(
            s.pairing_view(&c.pairing_id, USER, &hash, 1_003)
                .unwrap()
                .unwrap()["status"],
            "claimed"
        );
    }

    #[test]
    fn approve_needs_a_claim_and_a_new_pairing_replaces_the_session_s_old_ones() {
        let (s, _t, hash) = store();
        let a = s.pairing_create(USER, &hash, 1_000).unwrap();
        assert_eq!(
            s.pairing_approve(&a.pairing_id, USER, &hash, 1_001).err(),
            Some(PairErr::NotClaimed)
        );
        let b = s.pairing_create(USER, &hash, 1_002).unwrap();
        assert_eq!(
            s.pairing_view(&a.pairing_id, USER, &hash, 1_003)
                .unwrap()
                .unwrap()["status"],
            "cancelled"
        );
        assert_eq!(
            claim(&s, Lookup::Secret(&a.secret), 1_003).err(),
            Some(PairErr::Cancelled)
        );
        assert_eq!(
            s.pairing_view(&b.pairing_id, USER, &hash, 1_003)
                .unwrap()
                .unwrap()["status"],
            "pending"
        );
    }

    #[test]
    fn at_most_three_open_per_person_the_oldest_goes() {
        let (s, _t, _h) = store();
        let sessions: Vec<String> = (0..4)
            .map(|_| hash_token(&s.create_auth_session(USER, 7).unwrap()))
            .collect();
        let ids: Vec<String> = sessions
            .iter()
            .enumerate()
            .map(|(i, h)| {
                s.pairing_create(USER, h, 1_000 + i as i64)
                    .unwrap()
                    .pairing_id
            })
            .collect();
        let status = |i: usize| {
            s.pairing_view(&ids[i], USER, &sessions[i], 2_000)
                .unwrap()
                .unwrap()["status"]
                .clone()
        };
        assert_eq!(status(0), "cancelled");
        assert_eq!(status(1), "pending");
        assert_eq!(status(2), "pending");
        assert_eq!(status(3), "pending");
    }

    #[test]
    fn only_an_ordinary_web_session_may_pair() {
        let (s, token, hash) = store();
        assert!(s.session_may_pair(&hash, USER));
        assert!(!s.session_may_pair(&hash, "u2"));
        // A tool session (root-minted, fixed expiry, `tool:` label).
        s.with_conn_for_tests(|c| {
            c.execute(
                "INSERT INTO auth_sessions(token_hash,user_id,expires_at,created_at,label,fixed_expiry) VALUES('tool1',?1,?2,1,'tool:enrol',1)",
                params![USER, now_ms() + 100_000],
            )
            .unwrap();
            c.execute(
                "INSERT INTO auth_sessions(token_hash,user_id,expires_at,created_at,label,service_workspace_id,service_issuer) VALUES('svc1',?1,?2,1,NULL,'ws','k')",
                params![USER, now_ms() + 100_000],
            )
            .unwrap();
            c.execute(
                "INSERT INTO auth_sessions(token_hash,user_id,expires_at,created_at,mfa_pending) VALUES('pend1',?1,?2,1,1)",
                params![USER, now_ms() + 100_000],
            )
            .unwrap();
            c.execute(
                "INSERT INTO auth_sessions(token_hash,user_id,expires_at,created_at,ui_scope) VALUES('ui1',?1,?2,1,'watch')",
                params![USER, now_ms() + 100_000],
            )
            .unwrap();
        });
        for bad in ["tool1", "svc1", "pend1", "ui1", "missing"] {
            assert!(!s.session_may_pair(bad, USER), "{bad}");
        }
        assert!(!s.session_may_pair(&hash, "support:x"));
        let _ = token;
    }

    #[test]
    fn email_is_masked() {
        assert_eq!(mask_email("anna@example.com"), "an***@example.com");
        assert_eq!(mask_email("a@example.com"), "a***@example.com");
        assert_eq!(mask_email("ab@example.com"), "a***@example.com");
        assert_eq!(mask_email("nonsense"), "***");
    }

    // ------------------------------------------------------------------ HTTP

    fn conn_info(peer: &str) -> ConnectInfo<std::net::SocketAddr> {
        ConnectInfo(peer.parse().unwrap())
    }

    async fn json_of(res: Response) -> (StatusCode, Value, HeaderMap) {
        let (status, headers) = (res.status(), res.headers().clone());
        let bytes = axum::body::to_bytes(res.into_body(), 1 << 20)
            .await
            .unwrap();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
            headers,
        )
    }

    fn web_headers(token: &str) -> HeaderMap {
        let mut h = HeaderMap::new();
        h.insert(
            header::COOKIE,
            format!("{}={token}", crate::AUTH_COOKIE).parse().unwrap(),
        );
        h
    }

    fn bearer_headers(token: &str) -> HeaderMap {
        let mut h = HeaderMap::new();
        h.insert(
            header::AUTHORIZATION,
            format!("Bearer {token}").parse().unwrap(),
        );
        h
    }

    async fn claim_http(st: &AppState, peer: &str, body: Value) -> (StatusCode, Value, HeaderMap) {
        json_of(
            api_claim(
                conn_info(peer),
                State(st.clone()),
                HeaderMap::new(),
                Json(body),
            )
            .await,
        )
        .await
    }

    #[tokio::test]
    async fn http_full_flow_and_leaks_nothing() {
        let (s, token, _hash) = store();
        let db = temp_db();
        let st = app_state(s.clone(), &db);
        let web = web_headers(&token);

        let (status, created, _) = json_of(api_create(State(st.clone()), web.clone()).await).await;
        assert_eq!(status, StatusCode::OK, "{created}");
        let id = created["pairingId"].as_str().unwrap().to_string();
        let link = created["link"].as_str().unwrap();
        assert!(link.contains("/pair#p="), "{link}");
        assert!(created["qrSvg"].as_str().unwrap().contains("<svg"));
        let code = created["code"].as_str().unwrap();
        assert_eq!(code.len(), 9);
        let secret = link.split("#p=").nth(1).unwrap();

        let body = json!({"secret": secret, "codeChallenge": challenge_for(&verifier()), "deviceLabel": "Owner's iPhone", "platform": "ios"});
        let (status, claimed, _) = claim_http(&st, PEER, body).await;
        assert_eq!(status, StatusCode::OK, "{claimed}");
        assert_eq!(claimed["pairingId"], id);
        assert_eq!(claimed["account"]["emailMasked"], "an***@example.com");
        assert_eq!(claimed["account"]["name"], "Анна");
        let number = claimed["matchNumber"].as_i64().unwrap();

        // The web sees the device and the same number.
        let (_, view, _) =
            json_of(api_status(State(st.clone()), web.clone(), Path(id.clone())).await).await;
        assert_eq!(view["status"], "claimed");
        assert_eq!(view["matchNumber"], number);

        let exchange = |st: AppState, verifier: String, id: String| async move {
            json_of(
                api_exchange(
                    conn_info(PEER),
                    State(st),
                    HeaderMap::new(),
                    Json(json!({"pairingId": id, "codeVerifier": verifier})),
                )
                .await,
            )
            .await
        };
        let (status, body, _) = exchange(st.clone(), verifier(), id.clone()).await;
        assert_eq!(status, StatusCode::ACCEPTED, "{body}");
        assert_eq!(body["error"], "not_approved");

        let (status, body, _) =
            json_of(api_approve(State(st.clone()), web.clone(), Path(id.clone())).await).await;
        assert_eq!(
            (status, body["status"].as_str()),
            (StatusCode::OK, Some("approved"))
        );

        let (status, wrong, _) = exchange(st.clone(), "z".repeat(43), id.clone()).await;
        assert_eq!(status, StatusCode::FORBIDDEN, "{wrong}");
        let (status, done, _) = exchange(st.clone(), verifier(), id.clone()).await;
        assert_eq!(status, StatusCode::OK, "{done}");
        let phone_token = done["token"].as_str().unwrap().to_string();
        assert_eq!(done["userId"], USER);
        assert!(s.authenticate(&phone_token).unwrap().is_some());
        // Once.
        let (status, again, _) = exchange(st.clone(), verifier(), id.clone()).await;
        assert_eq!(status, StatusCode::FORBIDDEN, "{again}");
        // The audit row names the phone.
        let wid = s.audit_workspace_for(USER).unwrap();
        let events = s.audit_events(USER, &wid).unwrap();
        assert!(format!("{events:?}").contains("auth.phone_paired"));

        // «Отмена» after it was issued signs the phone out.
        let (status, body, _) =
            json_of(api_cancel(State(st.clone()), web.clone(), Path(id.clone())).await).await;
        assert_eq!(
            (status, body["status"].as_str()),
            (StatusCode::OK, Some("cancelled"))
        );
        assert!(s.authenticate(&phone_token).unwrap().is_none());
        cleanup(&db);
    }

    #[tokio::test]
    async fn http_refusals_cross_site_support_tool_and_other_session() {
        let (s, token, _hash) = store();
        s.ensure_user("u2", "other@x", None).unwrap();
        s.activate_access("u2", "tests").unwrap();
        let other = s.create_auth_session("u2", 7).unwrap();
        s.mark_browser_session(&other);
        s.with_conn_for_tests(|c| {
            c.execute(
                "INSERT INTO auth_sessions(token_hash,user_id,expires_at,created_at,label,fixed_expiry) VALUES(?1,?2,?3,1,'tool:enrol',1)",
                params![hash_token("tooltoken"), USER, now_ms() + 100_000],
            )
            .unwrap();
        });
        let db = temp_db();
        let st = app_state(s.clone(), &db);

        // A cross-site cookie POST is refused before anything is created.
        let mut cross = web_headers(&token);
        cross.insert("sec-fetch-site", "cross-site".parse().unwrap());
        assert_eq!(
            api_create(State(st.clone()), cross).await.status(),
            StatusCode::FORBIDDEN
        );
        // A native token placed in the Cookie header is still not a browser
        // session: the hub never handed it to a browser.
        let native = s.create_auth_session(USER, 7).unwrap();
        let (status, body, _) =
            json_of(api_create(State(st.clone()), web_headers(&native)).await).await;
        assert!(
            matches!(status, StatusCode::FORBIDDEN | StatusCode::UNAUTHORIZED),
            "{status} {body}"
        );
        // A phone's bearer may not mint more phone sessions (cookie only).
        let (status, body, _) =
            json_of(api_create(State(st.clone()), bearer_headers(&token)).await).await;
        assert!(
            matches!(status, StatusCode::FORBIDDEN | StatusCode::UNAUTHORIZED),
            "{status} {body}"
        );
        // A tool session may not pair.
        let (status, body, _) =
            json_of(api_create(State(st.clone()), web_headers("tooltoken")).await).await;
        assert!(
            matches!(status, StatusCode::FORBIDDEN | StatusCode::UNAUTHORIZED),
            "{status} {body}"
        );
        // Anonymous.
        assert_eq!(
            api_create(State(st.clone()), HeaderMap::new())
                .await
                .status(),
            StatusCode::UNAUTHORIZED
        );

        let (_, created, _) =
            json_of(api_create(State(st.clone()), web_headers(&token)).await).await;
        let id = created["pairingId"].as_str().unwrap().to_string();
        // Another person's session: 404, for read, approve and cancel.
        let theirs = web_headers(&other);
        assert_eq!(
            api_status(State(st.clone()), theirs.clone(), Path(id.clone()))
                .await
                .status(),
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            api_approve(State(st.clone()), theirs.clone(), Path(id.clone()))
                .await
                .status(),
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            api_cancel(State(st.clone()), theirs, Path(id.clone()))
                .await
                .status(),
            StatusCode::NOT_FOUND
        );
        // Approving before the phone scanned is refused.
        let (status, body, _) =
            json_of(api_approve(State(st.clone()), web_headers(&token), Path(id)).await).await;
        assert_eq!(
            (status, body["error"].as_str()),
            (StatusCode::CONFLICT, Some("not_claimed"))
        );
        cleanup(&db);
    }

    #[tokio::test]
    async fn http_claim_is_limited_per_address() {
        let (s, token, _hash) = store();
        let db = temp_db();
        let st = app_state(s, &db);
        let (_, created, _) =
            json_of(api_create(State(st.clone()), web_headers(&token)).await).await;
        let _ = created;
        let body = json!({"code": "ZZZZ-ZZZZ", "codeChallenge": challenge_for(&verifier()), "deviceLabel": "x", "platform": "android"});
        for i in 0..CLAIMS_PER_MINUTE {
            let (status, b, _) = claim_http(&st, PEER, body.clone()).await;
            assert_eq!(status, StatusCode::NOT_FOUND, "attempt {i}: {b}");
        }
        let (status, b, headers) = claim_http(&st, PEER, body.clone()).await;
        assert_eq!(status, StatusCode::TOO_MANY_REQUESTS, "{b}");
        assert_eq!(b["error"], "rate_limited");
        assert!(headers.get(header::RETRY_AFTER).is_some());
        // Another address has its own budget.
        let (status, _, _) = claim_http(&st, "198.51.100.9:1", body).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        cleanup(&db);
    }

    #[tokio::test]
    async fn http_claim_of_a_suspended_account_is_withdrawn() {
        let (s, token, _hash) = store();
        let db = temp_db();
        let st = app_state(s.clone(), &db);
        let (_, created, _) =
            json_of(api_create(State(st.clone()), web_headers(&token)).await).await;
        s.with_conn_for_tests(|c| {
            c.execute(
                "UPDATE user_access SET state='suspended' WHERE user_id=?1",
                params![USER],
            )
            .unwrap();
        });
        let secret = created["link"]
            .as_str()
            .unwrap()
            .split("#p=")
            .nth(1)
            .unwrap()
            .to_string();
        let body = json!({"secret": secret, "codeChallenge": challenge_for(&verifier()), "deviceLabel": "x", "platform": "ios"});
        let (status, b, _) = claim_http(&st, PEER, body).await;
        assert_eq!(
            (status, b["error"].as_str()),
            (StatusCode::FORBIDDEN, Some("account_inactive"))
        );
        cleanup(&db);
    }
}
