# Issue B: paste into https://github.com/open-webui/open-webui/issues/new (Bug Report)

Open issue A (`05a-issue-reconnect-storm.md`) first, and replace `#<A>` below with its number.

Fields:
- Installation Method: Kubernetes, image `ghcr.io/open-webui/open-webui:v0.12.5` ([Helm chart / manifests])
- Open WebUI Version: v0.12.5 in production and in the reproduction. The code involved is unchanged in v0.13.4 (`0666e59`) and in dev as of 2026-11-24 (`57c955a`). First appears in v0.12.0; up to v0.11.4 the server ignores events from a socket without a user instead of disconnecting it.
- Operating System: [node OS], Kubernetes [version], PostgreSQL [version], Redis Cluster [version]
- Browser: [Chrome xxx]
- Ollama Version: N/A
- Checkboxes: searched existing issues (#32338 is the same pattern through another path, fixed in 0.12.1); reproduced; not a security issue.

---

**Title:** A tab whose token is gone loops forever: its socket is accepted without a user, disconnected on the next event, reconnected at once, and the tab never signs out (endless 401 flood, v0.12.0 to v0.13.4)

## Summary

A browser tab that no longer has a valid token keeps a reconnect loop running with no delay, indefinitely. Each round
sends `GET /api/v1/channels/`, `/api/v1/chats/`, `/api/v1/chats/pinned` and, with a chat open,
`/api/tasks/chat/<id>`, and all of them get 401. The tab never reaches the login page, so the loop only stops when the
user closes the tab or reloads it.

A tab gets into this state in two ways:
1. An admin revokes sessions (or anything else changes the user's `session_stamp`).
2. Without any admin action: one tab of the user signs out or hits an expired session. It removes `token` from
   `localStorage`, which all tabs share. Its sibling tabs still have `$user` set but no token any more.

## What we saw in production

v0.12.5, about 5.8k users.
- Nov 8, before any admin action: 3 IP addresses sent about 5.8M requests a day to `GET /api/v1/chats/pinned`, all
  401.
- After an admin revoked all sessions: hundreds of users looped on the same routes, and CPU on the pods went above 80%.
- About ten days later, behind an ingress rate limit of 5 requests per second per IP: 3 users still produced about 100K 401
  responses in 18 hours on `tasks`, `channels` and `chats`.
- On Nov 22, on one of those machines: two tabs of the same user. One was on the login page. The other was on a chat
  page, sending requests nonstop.

## Reproduction (automated)

Repo: https://github.com/khibye/ope-webui-version-tests, workflow `oldfe.yml`. Same compose setup as #<A>
(`DATABASE_POOL_SIZE=2`, so DB effects show up early). 20 Playwright tabs, each on an open chat; then the admin
revokes all sessions. 16 of the tabs belong to revoked users.

| image | socket reconnects after the revoke | 401 total / in the last 2 min | pool timeouts | revoked tabs on the login page |
|---|---|---|---|---|
| v0.12.5 (unpatched) | 66,813 | 865 / 393 | 500 | 7 of 16; the rest keep looping |
| v0.12.5, server fix without the "ignore never-authenticated sockets" change, original JS in the tabs | 79,702 | 1,695 / 548 | 1 | 8 of 16; the rest keep looping |
| v0.12.5, full server fix, original JS in the tabs | 46 | 209 / 0 | 0 | 8 of 16; the rest are quiet |
| v0.12.5, full fix (server and client) | 45 | 109 / 0 | 0 | 16 of 16 |

Runs: https://github.com/khibye/ope-webui-version-tests/actions/runs/44267042496 (rows 1, 3, 4) and
https://github.com/khibye/ope-webui-version-tests/actions/runs/44264565869 (row 2).

In the per-tab log of the row 2 run, every tab that kept looping was a sibling tab whose token had been removed by
another tab. In the unpatched run the loop alone also exhausts the small pool, because every reconnect runs the
DB-backed token check in `connect`.

## Analysis (permalinks to v0.13.4; v0.12.x has the same code)

Server:
1. `connect` checks the token, and when it is invalid or missing it just does not attach a user. The socket is
   accepted, and the client gets no `connect_error`:
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/backend/open_webui/socket/main.py#L619-L644
2. Any later event on that socket goes through `get_socket_session_user`, which disconnects a socket that has no
   user:
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/backend/open_webui/socket/main.py#L478-L492
   This applies to `events:chat`
   (https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/backend/open_webui/socket/main.py#L884-L888)
   and `heartbeat`
   (https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/backend/open_webui/socket/main.py#L737-L746).

Client:
3. The socket sends `localStorage.token` on every connect. In a sibling tab that is `undefined`, so the socket
   connects without a user (step 1):
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/routes/%2Blayout.svelte#L176-L182
4. With a chat open, every `connect` joins the chat room (`events:chat` `join`) and requests the chat's tasks. The join
   is the event that gets the socket disconnected (step 2):
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/lib/components/chat/Chat.svelte#L2225-L2228
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/lib/components/chat/Chat.svelte#L1736-L1751
5. After `io server disconnect` the client calls `_socket.connect()` at once:
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/routes/%2Blayout.svelte#L281-L283
6. Every `connect` also re-fetches channels and the chat list. With a 401 on `/chats/`, `getChatList` throws, so
   the folder requests are skipped and the 401s on `channels`, `chats` and `pinned` remain:
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/lib/components/layout/Sidebar.svelte#L837
   https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/lib/components/layout/Sidebar.svelte#L904
7. The tab can never sign out:
   - the `fetch` wrapper handles a 401 only if `localStorage.token` is set, which is never true again in a sibling
     tab:
     https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/routes/%2Blayout.svelte#L905-L912
   - and only if a confirmation `GET /api/v1/auths/` returns exactly 401. A timeout or a 503 under load counts as
     "stay signed in":
     https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/routes/%2Blayout.svelte#L796-L807
   - `clearExpiredSession` removes the shared token and sets `$user` to null in its own tab only, without telling
     other tabs (there is no `storage` listener):
     https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/routes/%2Blayout.svelte#L774-L794
   - the redirect to `/auth` happens only when `$user` is null:
     https://github.com/open-webui/open-webui/blob/0666e59d26a4d056e0bacee41742486badd71cf8/src/routes/%28app%29/%2Blayout.svelte#L446-L448

So the server accepts a socket and then disconnects it, the client reconnects with no delay and re-sends its requests,
and nothing in the tab can end the loop. A rate limit only caps how many of these requests reach the server.

## Expected behaviour

A socket with an invalid token should be refused at `connect` with a reason the client acts on (sign out). The server
should not disconnect a socket just because it has no user. A sign-out in one tab should sign out the other tabs.

## Fix (reference implementation, verified, running in our production)

Diff against v0.12.5:
https://github.com/khibye/ope-webui-version-tests/blob/fix/socket-reconnect-storm-v0.12.5/patches/socket-reconnect-storm-v0.12.5.diff

Server (`socket/main.py`):
- `connect`: refuse an invalid token with `ConnectionRefusedError('unauthorized')`. The token check is kept apart from
  the role check, so a valid session whose role is not verified yet (`pending`) is still accepted as before.
- `get_socket_session_user`: never disconnect a socket that was never authenticated; ignore its events instead. A
  socket whose user was verified and whose token was revoked later is still disconnected, as today. Because this is a
  server change, it also stops tabs that already run the old JS (row 3 in the table).

Client:
- `+layout.svelte`: on `connect_error` `unauthorized`, clear the session and go to the login page. Sibling tabs follow
  a sign-out through the `storage` event. Reconnects after `io server disconnect` back off with jitter (1 to 30 s).

## Related

- #<A>: the reconnect storm after a DB or Redis stall. It has a different trigger and needs different server changes,
  but shares the client behaviour from step 5.
- #32338: the same pattern (server disconnects, client reconnects at once) for a tab that signed in without
  reloading. Fixed in 0.12.1 by #32341. The path described here is still open in v0.13.4.
