# Issue A: paste into https://github.com/open-webui/open-webui/issues/new (Bug Report)

Open this one first. Then open issue B (`05b-issue-401-loop.md`) and replace `#<B>` below with its number.

Fields:
- Installation Method: Kubernetes, image `ghcr.io/open-webui/open-webui:v0.12.5` ([Helm chart / manifests])
- Open WebUI Version: v0.12.5 in production. Reproduced on v0.13.3 (`b0e6098`) and dev (`2547992`). The code involved is unchanged in v0.13.4 (`0666e59`) and in dev as of 2026-11-24 (`57c955a`). First appears in v0.12.0; v0.11.4 neither disconnects from `get_socket_session_user` nor runs the periodic socket sweep.
- Operating System: [node OS], Kubernetes [version], PostgreSQL [version], Redis Cluster [version]
- Browser: [Chrome xxx]
- Ollama Version: N/A
- Checkboxes: searched existing issues (#32537 is the same symptom, closed without a linked fix); reproduced on latest and dev; not a security issue.

---

**Title:** A short DB or Redis stall makes the server disconnect authenticated sockets, and instant client reconnects turn it into a self-sustaining storm that exhausts the DB pool (v0.12.0 to v0.13.4)

## Summary

When PostgreSQL or Redis is briefly slow or unavailable, the periodic socket check and every socket event treat
"could not verify the token" as "token invalid" and disconnect the socket. The browser reconnects immediately, and each
reconnect runs the same DB-backed check plus a burst of HTTP requests. The extra load keeps the pool saturated, so the
next checks also fail and more sockets are disconnected. The deployment does not recover after the backend is
healthy again: `QueuePool limit ... reached, connection timed out` continues at hundreds per second until the browser
tabs go away.

## What we saw in production

9 replicas, 1 uvicorn worker each, `WEBSOCKET_MANAGER=redis` on Redis Cluster, PostgreSQL `max_connections=150`,
`DATABASE_POOL_SIZE=15`, `DATABASE_POOL_MAX_OVERFLOW=30`, about 5.8k users.

- Nov 5 to 10: Redis instability (an OOM: `command not allowed when used memory > 'maxmemory'`, then
  `Session not found` / `Cannot publish to redis`, then Redis closing client connections on timeout).
- Nov 10: pool collapse, hundreds of `QueuePool` timeouts per second, UI unusable for everyone, about 2.5M pool
  timeouts in total.
- Recreating the Redis pods later (to attach an exporter) started the same storm again: pool timeouts and DB
  timeouts.

## Reproduction (automated)

Repo: https://github.com/khibye/ope-webui-version-tests (`docker compose`: PostgreSQL behind toxiproxy, Redis,
`WEBSOCKET_MANAGER=redis`, `DATABASE_POOL_SIZE=2`, overflow 0, timeout 5 s, so that 20 Playwright tabs stand in for
thousands). 90 s clean baseline, +100 ms DB latency (still clean), then PostgreSQL paused for 45 s, then 6 min of
observation with the database healthy again.

| image | pool timeouts | socket reconnects after the trigger | still looping more than 2 min after the trigger |
|---|---|---|---|
| v0.13.3 (`b0e6098`) | 347 | 214 | yes, 16 of 16 windows |
| dev (`2547992`) | 602 | 205 | yes, 17 of 17 windows |

Run: https://github.com/khibye/ope-webui-version-tests/actions/runs/43204023545

Server trace during the loop: `connect` -> `get_verified_user_by_token` -> `sqlalchemy.exc.TimeoutError: QueuePool limit ...`.

## Analysis (permalinks to v0.13.4; v0.12.x has the same code)

1. Every token check reads the DB, and a DB failure becomes an exception, not "unknown":
   - `is_valid_token` calls `get_auth()` and says "Database failures fail closed":
     https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/backend/open_webui/utils/auth.py#L269-L278
   - `get_auth()` turns `SQLAlchemyError` (including a pool timeout) into `HTTPException(503)`:
     https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/backend/open_webui/utils/mfa.py#L123-L127
   - plus `Users.get_user_by_id`, so at least two queries per check:
     https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/backend/open_webui/utils/auth.py#L582-L593
2. `get_socket_session_user` catches every exception and disconnects:
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/backend/open_webui/socket/main.py#L478-L492
3. It runs for every local socket every 30 s, with no jitter and no per-check timeout. Once the pool is saturated,
   each check waits up to `DATABASE_POOL_TIMEOUT`, so one sweep can run for a very long time:
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/backend/open_webui/socket/main.py#L463-L476
4. It also runs on every `heartbeat` (every 30 s per tab), which additionally writes `last_active_at` each time:
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/backend/open_webui/socket/main.py#L737-L746
5. The client answers `io server disconnect` with `_socket.connect()` and no delay. The built-in backoff
   (`reconnectionDelay` 1 to 5 s) does not apply to a server-initiated disconnect:
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/routes/%2Blayout.svelte#L281-L283
6. Every `connect` re-fetches channels and the chat list (chats, pinned, folders, folder items):
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/lib/components/layout/Sidebar.svelte#L837
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/lib/components/layout/Sidebar.svelte#L904
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/lib/components/layout/Sidebar.svelte#L578-L586

So: pool busy -> check fails -> disconnect -> instant reconnect -> another DB check and a burst of HTTP requests ->
pool stays busy. Nothing in the loop backs off.

## Expected behaviour

A transient backend error should not end an authenticated socket session. Only a token that is known to be invalid
should. Reconnects after a server-initiated disconnect should back off.

## Fix (reference implementation, verified, running in our production)

Diff against v0.12.5:
https://github.com/khibye/ope-webui-version-tests/blob/fix/socket-reconnect-storm-v0.12.5/patches/socket-reconnect-storm-v0.12.5.diff

Server (`socket/main.py`):
- tell "could not verify" (SQLAlchemy, Redis and timeout errors, and `get_auth()`'s 503) apart from "invalid token":
  keep the socket on the former and check again on the next sweep
- sweep: jitter, configurable interval (`SOCKET_REAUTH_INTERVAL`), a per-check timeout
  (`SOCKET_REAUTH_CHECK_TIMEOUT`, 5 s), yield every 50 sockets, log a warning when a sweep overruns
- heartbeat: no DB re-verification (the sweep does it), and write `last_active_at` at most every 300 s
  (`HEARTBEAT_LAST_ACTIVE_WRITE_INTERVAL`)
- `connect`: refuse with `ConnectionRefusedError('backend_unavailable', {'retry': True})` instead of letting the
  exception tear down the transport

Client:
- `+layout.svelte`: exponential backoff with jitter (1 to 30 s) after `io server disconnect` or a refused handshake
- `Sidebar.svelte`: skip a reconnect-triggered full refresh if one ran in the last 15 s

Same reproduction with the patch applied on top of the official images:

| image | pool timeouts | reconnects after the trigger | result |
|---|---|---|---|
| v0.13.3 patched | 0 | 0 | no loop; the server logged "backend unavailable; keeping the session" 32 times |
| dev patched | 0 | 0 | no loop |

Run: https://github.com/khibye/ope-webui-version-tests/actions/runs/43628125107. The patched v0.12.5 image has run in
our production since 2026-11-16 with no reconnect storms.

Trade-off: while the backend is unreachable, an already-open socket keeps its previously verified user for up to one
sweep interval longer than today. HTTP requests are unaffected and still fail closed.

## Related

- #<B>: the second loop, for tabs whose token is gone. It has a different trigger and needs different server
  changes, but shares the client behaviour from step 5.
- #32537: same symptom on v0.12.0 (tabs reinitialising about 10 times a second, CPU and DB pool saturated). Closed
  without a linked fix.
