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
