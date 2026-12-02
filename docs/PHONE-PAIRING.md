# Phone sign-in by QR (pairing)

Owner decision 2026-12-01 (DECISIONS.md «Phone sign-in by QR»): a phone joins an
account the way bb pairs its app — the web shows a QR and a short one-time code,
the phone scans it, both screens show the same number, the person presses
«Подключить» on the web and the phone is signed in. No password, no TOTP on the
phone, no session bearer inside the QR.

This is **«connect MY phone»** only. Inviting another person stays the
invitation flow (setupUrl / Telegram @username); a pairing never grants an
account to someone else.

## Flow

```
web (signed in)                      hub                              phone (not signed in)
POST /api/auth/pairings  ───────────▶ pending, 5 min
   ◀── {pairingId, qrSvg, code, expiresAt, link}
shows QR + code + countdown
                                                       ◀──── scan QR / type code
                                     claimed  ◀─────────── POST /api/auth/pairings/claim
                                                            {secret|code, codeChallenge(S256), deviceLabel, platform}
                                                     ────▶ {pairingId, matchNumber, account, hub, expiresAt}
GET /api/auth/pairings/{id} (poll 2 s) ──▶ {status:"claimed", deviceLabel, platform, matchNumber}
shows «iPhone · 47 — Подключить / Отклонить»                phone shows «47 — подтвердите на компьютере»
POST /api/auth/pairings/{id}/approve ─▶ approved
                                     issued   ◀─────────── POST /api/auth/pairings/exchange (poll 2 s)
                                                            {pairingId, codeVerifier}
                                                     ────▶ {token, user} (once)
web: «Телефон подключён»                                     phone: signed in
```

## QR payload

`https://<hub-origin>/pair#p=<secret>`

- `secret`: 32 random bytes, base64url (43 chars). Only its SHA-256 is stored.
- The secret is in the **fragment**: never sent in an HTTP request line, never in
  logs, never consumed by a link preview.
- `/pair` is a static web page: on a phone it offers «Открыть в приложении»
  (`ccremote://connect?hub=<origin>&pair=<secret>`) and the store links; on a
  computer it says «Отсканируйте этот код камерой телефона в приложении Hegai Code».
  The page never calls claim itself.
- The in-app scanner accepts both the https form and the `ccremote://connect?…&pair=`
  form. `HubLink` (iOS CCRemoteKit, Android core) parses
  `{hub, pair?}`; an address-only link (`/app`, `ccremote://connect?hub=`) keeps
  working as before.

Short code: 8 chars Crockford base32 shown as `XXXX-XXXX` (dash and case
ignored on input). Typed together with the server address. Only its SHA-256
is stored. Same pairing as the QR.

## State machine (hub, SQLite table `phone_pairings`)

`pending → claimed → approved → issued`; any of the first three → `cancelled`
(web «Отклонить»/«Отмена», or a new pairing by the same web session) or
`expired` (5 min from creation, never extended by polling). `issued` and the
terminal states are final. Every transition is a single `UPDATE … WHERE
status=<expected>` (compare-and-set); first claim wins, a second claim on a
claimed pairing gets `already_claimed`.

Columns: `pairing_id`, `user_id`, `creator_session_hash`, `secret_hash`,
`code_hash`, `status`, `code_challenge`, `device_label`, `platform`
(`ios|android`), `match_number` (2 digits 10–99), `created_at`, `expires_at`,
`claimed_at`, `approved_at`, `issued_at`, `issued_session_hash`.

At most 3 non-final pairings per user; creating a 4th cancels the oldest.
Final rows older than 7 days are deleted by the existing cleanup.

## Endpoints

All JSON. Errors are `{error: <code>, message: <Russian text>}` with codes:
`invalid_code`, `expired`, `already_claimed`, `rejected`, `cancelled`,
`not_approved` (exchange before approval — HTTP 202, keep polling),
`rate_limited` (429 + `Retry-After`), `account_inactive`.

| Method, path | Caller / auth | Body → response |
|---|---|---|
| `POST /api/auth/pairings` | web, session cookie; `require_active`; same-origin check like other cookie POSTs; creator session must not be `mfa_pending`, a support/service/tool session is refused | `{}` → `{pairingId, code:"XXXX-XXXX", qrSvg, link:"https://…/pair#p=…", expiresAt}` |
| `GET /api/auth/pairings/{id}` | the creator web session only (another session/user → 404) | → `{status, deviceLabel?, platform?, matchNumber?, expiresAt}` |
| `POST /api/auth/pairings/{id}/approve` | creator web session; status must be `claimed`; re-checks `require_active` | → `{status:"approved"}` |
| `POST /api/auth/pairings/{id}/cancel` | creator web session | → `{status:"cancelled"}`; if it was already `issued`, the issued session is revoked |
| `POST /api/auth/pairings/claim` | phone, **no auth**; per-IP limit 10/min and 30/hour (429) | `{secret? , code?, codeChallenge, deviceLabel, platform}` → `{pairingId, matchNumber, hub:<origin>, account:{name, emailMasked}, expiresAt}` |
| `POST /api/auth/pairings/exchange` | phone, no auth; proves possession with PKCE: `base64url(sha256(codeVerifier)) == codeChallenge` | `{pairingId, codeVerifier}` → 202 `{status}` while pending/claimed; 200 `{token, userId}` exactly once when approved (status → issued); afterwards a final error (403 `rejected`, 410 `cancelled`/`expired`) — clients treat any non-2xx, non-202 answer as final |

Issued session: the same kind of native session the app gets from a normal
sign-in (`create_auth_session_as`, 90 days, the native-login TTL), labelled
`приложение · iOS` / `приложение · Android` so it appears in «Где я вошёл» and
can be revoked there. It inherits nothing from the web session except the
user. Audit: `auth.phone_paired` (actor = user, metadata platform +
deviceLabel). A lost exchange response is not retried by the hub: the phone
starts a new pairing, and the orphan session is visible in «Где я вошёл».

`deviceLabel` is shown to the person but never trusted; it is plain text,
max 64 chars, rendered escaped. `account.emailMasked` is like `pa***@example.org`.

## Clients

**Web** — component `PairPhone`: «Подключить телефон» button → QR + code +
countdown (re-create on expiry with «Новый код») → on `claimed` shows the
device and the big match number with «Подключить» / «Отклонить» → on `issued`
«Телефон подключён». Lives in the onboarding «Телефон» step and in Settings →
Приложения. Cancels its pairing when closed.

**iOS / Android** — on the sign-in screen a primary «Войти по QR-коду» button
(scanner) and «Ввести код» (server address + code). After claim: screen with
the server host, account (name, masked e-mail), the big match number and
«Подтвердите на компьютере»; poll exchange every 2 s until 200 / 410 / expiry;
on 200 save the token exactly like a normal sign-in (same code path as
Telegram/Google sign-in completion), switch to the hub of the QR if different
(same transaction as «Свой сервер»). Cancel button stops polling. Camera
denied → explain + «Ввести код».

Several servers in the apps (owner decision «Several servers») is a separate
step built on top of this: pairing a second server will add a profile instead
of replacing the current one.
