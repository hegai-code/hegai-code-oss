# Several servers in the mobile apps (server profiles)

Owner decision 2026-12-01 (DECISIONS.md «Several servers in the apps»): iOS and
Android keep several server profiles (origin + account) and switch between them
without signing out; drafts, caches and pushes are per profile.

Today each app holds exactly one `(hub, token)`. Choosing another server
(«Свой сервер», a `ccremote://connect` link, a pairing QR for another hub)
revokes the current sign-in and wipes local state. That stays the behaviour of
**one profile**; this document adds a list of them.

## Model

```
Profile { id: UUID, hub: canonical origin (scheme+host+port), userId?, label (name or e-mail, for the list), addedAt }
active: Profile.id?
```

- The token of a profile lives in the secure store (iOS Keychain, Android
  Keystore-backed vault) **keyed by profile id** — never shared between
  profiles, never sent to another origin.
- Same hub + same user = the same profile (a second sign-in replaces its token).
  Same hub, another user = another profile.
- Migration on first launch of the new version: the existing `(hub, token)`
  becomes profile #1 and is active. Nothing is revoked, nothing is lost.

## What stays per profile

Everything that today is "the account": transcript/session caches, drafts,
selected workspace/team, project shelf, read marks, E2EE private-machine keys
and pairings, downloaded files, Telegram memo. Implement it as a namespace
prefix (profile id) on the existing storage keys/dirs, so switching profiles
swaps namespaces instead of wiping. The old global keys are migrated into
profile #1's namespace once.

Push notifications, first version: only the **active** profile is registered
for pushes. Switching re-registers the device token with the newly active hub
and unregisters it from the previous one (existing register/unregister calls).
A later version may register all profiles; then a push must carry its hub
origin so a tap opens the right profile.

## Switching

`activate(profile)`: close the socket, cancel in-flight requests (bump the
client epoch so late answers are dropped), point the client at the profile's
hub+token, load that profile's namespace, connect. No revoke, no wipe.

## UI

- Settings → «Серверы» (iOS: the existing «Серверы и устройства» gets a
  «Мои серверы» section at the top; Android: a section in Настройки):
  list of profiles (hub host + account label, a check on the active one),
  tap = switch; «Добавить сервер» (address → normal sign-in, or «Войти по
  QR-коду» / «Ввести код»); per profile «Выйти» (revoke at its hub + forget)
  and, if the hub is unreachable, «Забыть на этом телефоне» (local only).
- The top bar / account row shows the active server host when there is more
  than one profile, with a quick switcher (same place as the team switcher).
- Signing in (any method, including QR pairing and `ccremote://connect`)
  while signed in elsewhere **adds** a profile and activates it, instead of
  replacing the current one. The confirmations that today warn «текущий вход
  будет заменён» say «сервер будет добавлен».
- Signing out of the last profile returns to the sign-in screen as today.

## Not in scope

The web client (one origin per tab), the hub (no changes), multi-profile push.
