# Re-test on v0.14.3 and dev (2026-12-29)

Question: before opening issue A (`05a-issue-reconnect-storm.md`), does the reconnect storm after a DB stall still
reproduce on the latest release and on dev? The issue template asks for a reproduction on both, right before
submitting.

Setup: same harness and settings as the original runs (`run_check.sh`, mode `db-stall`: 5 users x 4 tabs, pool
size 2, overflow 0, timeout 5 s, 90 s baseline, +100 ms DB latency, PostgreSQL paused for 45 s, 6 min observation).
v0.14 keeps the browser session in HttpOnly cookies, so on v0.14.3 and dev the tabs sign in through the login form
(`LOGIN=ui`); v0.13.4 uses the old token seeding.

| image | pool timeouts | socket reconnects after the trigger | windows >2 min after the trigger with pool timeouts | verdict |
|---|---|---|---|---|
| v0.13.4 (`0666e59`), control | 566 | 190 | 17 / 17 | REPRODUCED (self-sustaining loop) |
| v0.14.3 (`dd63cdd`) | 40 | 20 | 0 / 17 | recovered within seconds |
| dev (`e4a1d2b`) | 37 | 20 | 0 / 17 | recovered within seconds |
| dev (`e4a1d2b`), mode `redis` (Redis removed for 60 s) | 0 | 0 | 0 / 17 | not reproduced |

On v0.14.3 and dev each tab reconnected once during the stall (20 tabs, 20 reconnects), `GET /api/v1/auths/` got
503 while the database was paused, and everything was quiet again about 10 s after PostgreSQL came back.

Runs: https://github.com/khibye/ope-webui-version-tests/actions/runs/52475448864 (dev, db-stall) and
https://github.com/khibye/ope-webui-version-tests/actions/runs/52476097837 (v0.13.4, v0.14.3, dev redis).

Conclusion: the storm still reproduces on the last v0.13 release and no longer reproduces on v0.14.3 or dev, so
issue A is not opened. Issue B (401 loop for tabs without a token) was reported upstream as #35648 and closed as
completed on 2026-12-05.

Not covered by these runs: tabs with an open chat. #36814 reports a reconnect storm on chat pages in 0.14.3 (closed
as not planned) and #36823 a sidebar request loop in 0.14.2 and 0.14.3.

## Second round: every tab on an open chat (2026-12-29, run 52520436897)

Same harness with `OPEN_CHAT=1`: every tab sits on a chat page, so it joins the chat room on each socket connect
(the path behind the 401 loop of issue B). Modes `db-stall` and `revoke`.

| image | db-stall: pool timeouts / reconnects after trigger / late windows with timeouts | revoke: 401 total / 401 in last 2 min / reconnects after trigger | verdict |
|---|---|---|---|
| v0.13.4 (control) | 997 / 858 / 16 of 16 | 81,318 / 31,853 / 56,458 (4 of 16 revoked tabs on the login page) | both loops reproduce |
| v0.14.3 | 40 / 20 / 0 of 17 | 108 / 0 / 43 | both recover |
| dev (`e4a1d2b`) | 35 / 20 / 0 of 17 | 31 / 0 / 0 (16 of 16 revoked tabs on the login page) | both recover |

Notes on the v0.14.3 revoke run: one of the four revoke calls got 503 (pool size 2 during the burst), so that user's
4 tabs legitimately stayed signed in. Of the 12 revoked tabs, 11 ended on the login page and 1 on an error page, all
quiet in the last 2 minutes. No reconnect activity on chat pages before the trigger on v0.14.3 (the storm reported in
#36814 did not show up here).

Not covered: a reverse proxy in front of Open WebUI (v0.14 authenticates the socket with a cookie; see #37093 about
Chromium behind a proxy), and SSO.

## Third round: which release fixed it (2026-12-30, run 52728186552)

Same open-chat runs on the releases in between. All tabs sign in through the form.

| release (tag commit, Israel time) | db-stall: pool timeouts / reconnects / late windows with timeouts | revoke: 401 total / 401 in last 2 min / reconnects | result |
|---|---|---|---|
| v0.13.4 (2026-11-17 16:40) | 997 / 858 / 16 of 16 | 81,318 / 31,853 / 56,458 | both loop |
| v0.13.5 (2026-11-25 11:37) | 1,494 / 866 / 15 of 15 | 10,512 / 131 / 46,483 | both loop |
| v0.14.0 (2026-12-08 01:23) | 408 / 171 / 16 of 16 | 964 / 243 / 1,445 | both loop |
| v0.14.1 (2026-12-17 11:10) | 386 / 211 / 17 of 17 | 1,406 / 475 / 2,637 | both loop (no socket reconnects at the end of the revoke run, but the 401s go on) |
| **v0.14.2 (2026-12-18 03:23)** | 48 / 20 / 0 of 17 | 177 / 0 / 56 | **both recover** |
| v0.14.3 (2026-12-18 19:17) | 40 / 20 / 0 of 17 | 108 / 0 / 43 | both recover |

So both loops stop in v0.14.2. Changes in v0.14.1..v0.14.2 (136 commits) that touch this path:
- 76d955bb, 2026-12-17 22:54: reconnect after `io server disconnect` only if the tab still has an access token
- acc071fa, 2026-12-17 23:04: the same condition as `hasSession()`
- in this release the browser session also no longer lives in `localStorage` (the tabs on v0.14.1 keep a token there,
  on v0.14.2 they do not)

These runs do not show which single commit made the difference. Earlier, 39b147ef (2026-12-05 06:10, "signing out in
one tab leaves the other tab looking signed in", fixes #35648) shipped in v0.14.0, which still loops in both tests.
