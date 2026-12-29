#!/usr/bin/env bash
# Full reproduction run for one Open WebUI image tag.
#
#   ./run_check.sh v0.13.3 redis       # recreate Redis under load   (what happened on Nov 12)
#   ./run_check.sh v0.13.3 redis-oom   # Redis refuses writes (OOM)  (what happened on Nov 5)
#   ./run_check.sh v0.13.3 db-stall    # DB unreachable for 45 s     (tests the DB feedback loop alone)
#   ./run_check.sh dev redis
#
# Phases:  up -> users -> tabs -> 90 s baseline -> trigger -> 6 min observation -> verdict
# Everything is written to results/<tag>-<mode>-<timestamp>/
set -uo pipefail

TAG="${1:-v0.13.3}"
MODE="${2:-redis}"
USERS="${USERS:-5}"
TABS="${TABS:-4}"
BASELINE_S="${BASELINE_S:-90}"
OBSERVE_S="${OBSERVE_S:-360}"
REDIS_DOWN_S="${REDIS_DOWN_S:-60}"      # how long Redis stays gone (a rescheduled pod takes a while)
DB_LATENCY_MS="${DB_LATENCY_MS:-100}"   # added to every DB round-trip from the trigger on (simulates a loaded DB)
PORT="${OWUI_PORT:-3000}"
URL="http://localhost:${PORT}"

export OWUI_TAG="$TAG" OWUI_PORT="$PORT"
# OWUI_IMAGE=<local image> overrides the tag (used for patched builds); LABEL names the results folder.
IMG="${OWUI_IMAGE:-ghcr.io/open-webui/open-webui:$TAG}"
export OWUI_IMAGE="$IMG"
LABEL="${LABEL:-${TAG//\//_}}"
cd "$(dirname "$0")"
OUT="results/${LABEL}-${MODE}-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$OUT/run.log"; }

count_app() {  # count_app <since> <pattern>
  docker compose logs --no-log-prefix --since "$1" open-webui 2>/dev/null | grep -c -- "$2"
}
pg_conns() {
  docker compose exec -T postgres psql -U owui -d owui -tAc \
    "select count(*) from pg_stat_activity where datname='owui'" 2>/dev/null || echo "?"
}
snapshot() {  # one observation line
  local since="$1"
  printf "%s pool_timeouts=%s session_not_found=%s cannot_publish=%s pg_conns=%s\n" \
    "$(date +%H:%M:%S)" \
    "$(count_app "$since" 'QueuePool limit')" \
    "$(count_app "$since" 'Session not found')" \
    "$(count_app "$since" 'Cannot publish to redis')" \
    "$(pg_conns)" | tee -a "$OUT/observe.log"
}

# ---------- 1. stack ----------
log "Starting stack with image tag '$TAG' (pool size ${POOL_SIZE:-2}, overflow ${POOL_OVERFLOW:-0}, timeout ${POOL_TIMEOUT:-5}s)"
docker compose down -v --remove-orphans >/dev/null 2>&1
if [ -z "${OWUI_IMAGE_LOCAL:-}" ]; then
  docker compose pull -q open-webui || { log "image pull failed for $IMG"; exit 1; }
fi
docker compose up -d || exit 1
log "Waiting for $URL/health ..."
for _ in $(seq 1 90); do curl -fsS "$URL/health" >/dev/null 2>&1 && break; sleep 3; done
curl -fsS "$URL/health" >/dev/null 2>&1 || { log "Open WebUI did not become healthy"; docker compose logs open-webui | tail -50; exit 1; }
VERSION=$(curl -fsS "$URL/api/version" 2>/dev/null)
log "Open WebUI is up: $VERSION"
echo "$VERSION" > "$OUT/version.json"
REV=$(docker inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$IMG" 2>/dev/null)
DIGEST=$(docker inspect --format '{{index .RepoDigests 0}}' "$IMG" 2>/dev/null)
log "Image: $IMG  revision=${REV:-?}  digest=${DIGEST:-?}"
printf "image=%s\nrevision=%s\ndigest=%s\n" "$IMG" "$REV" "$DIGEST" > "$OUT/image.txt"

# ---------- 2. users & tabs ----------
python3 setup_users.py --url "$URL" --users "$USERS" --out "$OUT/tokens.json" | tee -a "$OUT/run.log" || exit 1
log "Opening $((USERS*TABS)) tabs ..."
EXTRA_TAB_ARGS="--request-log $OUT/requests.csv --final-state $OUT/final_state.json"
[ "${OPEN_CHAT:-0}" = "1" ] && EXTRA_TAB_ARGS="$EXTRA_TAB_ARGS --open-chat"
EXTRA_TAB_ARGS="$EXTRA_TAB_ARGS --login ${LOGIN:-seed}"
python3 open_tabs.py --url "$URL" --tokens "$OUT/tokens.json" --users "$USERS" --tabs-per-user "$TABS" $EXTRA_TAB_ARGS \
  --duration $((BASELINE_S + OBSERVE_S + 120)) --csv "$OUT/tabs_stats.csv" > "$OUT/tabs.log" 2>&1 &
TABS_PID=$!
# Wait for the tabs to open (form sign-in takes a while on v0.14+), then the 20 s warm-up inside open_tabs.py
for _ in $(seq 1 120); do grep -q '^Opened ' "$OUT/tabs.log" 2>/dev/null && break; kill -0 "$TABS_PID" 2>/dev/null || break; sleep 2; done
sleep 25
kill -0 "$TABS_PID" 2>/dev/null || { log "open_tabs.py exited early:"; tail -20 "$OUT/tabs.log"; exit 1; }

# ---------- 3. baseline ----------
log "Baseline for ${BASELINE_S}s (expect ~0 pool timeouts and ~0 ws_new)"
T_BASE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
sleep "$BASELINE_S"
snapshot "$T_BASE"
BASE_TIMEOUTS=$(count_app "$T_BASE" 'QueuePool limit')
if [ "$BASE_TIMEOUTS" -gt 0 ]; then
  log "WARNING: $BASE_TIMEOUTS pool timeouts already in baseline. Re-run with POOL_SIZE=5 so the baseline is clean."
fi

# ---------- 4. trigger ----------
if [ "$DB_LATENCY_MS" -gt 0 ]; then
  log "Adding ${DB_LATENCY_MS}ms latency to every DB round-trip (toxiproxy) to simulate a loaded database"
  docker compose exec -T dbproxy /toxiproxy-cli toxic add -n lat -t latency -a latency="$DB_LATENCY_MS" postgres >/dev/null 2>&1 \
    || log "WARNING: could not add latency toxic"
  sleep 20
  snapshot "$(date -u -d '20 seconds ago' +%Y-%m-%dT%H:%M:%SZ)"
fi
T_TRIG=$(date -u +%Y-%m-%dT%H:%M:%SZ)
T_TRIG_EPOCH=$(date +%s)
case "$MODE" in
  redis)
    log "TRIGGER: removing the Redis container for ${REDIS_DOWN_S}s, then recreating it empty (like a rescheduled pod)"
    docker compose rm -sf redis >/dev/null
    sleep "$REDIS_DOWN_S"
    docker compose up -d redis >/dev/null
    log "Redis is back (empty)"
    ;;
  redis-oom)
    log "TRIGGER: Redis refuses writes for 60 s (maxmemory=1mb, noeviction)"
    docker compose exec -T redis redis-cli CONFIG SET maxmemory-policy noeviction >/dev/null
    docker compose exec -T redis redis-cli CONFIG SET maxmemory 1mb >/dev/null
    sleep 60
    docker compose exec -T redis redis-cli CONFIG SET maxmemory 0 >/dev/null
    log "Redis writes allowed again"
    ;;
  db-stall)
    log "TRIGGER: pausing PostgreSQL for 45 s (every DB call hangs, then pool timeouts)"
    docker compose pause postgres
    sleep 45
    docker compose unpause postgres
    log "PostgreSQL unpaused"
    ;;
  revoke)
    log "TRIGGER: admin revokes the sessions of every other user (their open tabs now hold invalid tokens)"
    ADMIN_TOKEN=$(python3 -c "import json;print(json.load(open('$OUT/tokens.json'))[0]['token'])")
    ADMIN_ID=$(curl -fsS -H "Authorization: Bearer $ADMIN_TOKEN" "$URL/api/v1/auths/" | python3 -c "import json,sys;print(json.load(sys.stdin)['id'])")
    curl -fsS -H "Authorization: Bearer $ADMIN_TOKEN" "$URL/api/v1/users/all" \
      | python3 -c "import json,sys;[print(u['id']) for u in json.load(sys.stdin)['users'] if u['id']!='$ADMIN_ID']" \
      | while read -r uid; do
          curl -s -o /dev/null -w "revoke $uid -> %{http_code}\n" -X POST -H "Authorization: Bearer $ADMIN_TOKEN" "$URL/api/v1/users/$uid/sessions/revoke" | tee -a "$OUT/run.log"
        done
    ;;
  *) log "unknown mode '$MODE'"; kill "$TABS_PID" 2>/dev/null; exit 1 ;;
esac

# ---------- 5. observe ----------
log "Observing for ${OBSERVE_S}s. Trigger is over; a healthy system should settle within ~1 min."
END=$((SECONDS + OBSERVE_S))
LAST_T=$(date -u +%Y-%m-%dT%H:%M:%SZ)
LATE_TIMEOUTS=0; LATE_WINDOWS=0
while [ $SECONDS -lt $END ]; do
  sleep 15
  N=$(count_app "$LAST_T" 'QueuePool limit')
  snapshot "$LAST_T"
  # "late" = more than 2 min after the trigger ended
  if [ $((END - SECONDS)) -lt $((OBSERVE_S - 120)) ]; then
    LATE_WINDOWS=$((LATE_WINDOWS + 1))
    [ "$N" -gt 0 ] && LATE_TIMEOUTS=$((LATE_TIMEOUTS + 1))
  fi
  LAST_T=$(date -u +%Y-%m-%dT%H:%M:%SZ)
done

# ---------- 6. collect & verdict ----------
kill "$TABS_PID" 2>/dev/null; wait "$TABS_PID" 2>/dev/null
docker compose logs --no-log-prefix --timestamps open-webui > "$OUT/open-webui.log" 2>&1
{
  echo "----- tabs.log (browser side) -----"; cat "$OUT/tabs.log"
  echo "----- open-webui.log: redis/socket/pool related lines (last 80) -----"
  grep -iE "redis|socket|QueuePool|Session not found|Traceback|Error" "$OUT/open-webui.log" | tail -80
} | tee -a "$OUT/run.log"
docker compose logs --no-log-prefix --timestamps redis > "$OUT/redis.log" 2>&1
TOTAL_TIMEOUTS=$(grep -c 'QueuePool limit' "$OUT/open-webui.log")
TOTAL_SNF=$(grep -c 'Session not found' "$OUT/open-webui.log")
WS_AFTER=$(awk -F, -v t="$(date -d "$T_TRIG" +%H:%M:%S 2>/dev/null || echo 00:00:00)" 'NR>1 && $1>=t {s+=$2} END{print s+0}' "$OUT/tabs_stats.csv")

{
  echo
  echo "================ RESULT ($LABEL / $MODE) ================"
  echo "version:                  $VERSION"
  echo "image:                    $IMG  revision=${REV:-?}"
  echo "tabs:                     $((USERS*TABS))  (pool size ${POOL_SIZE:-2}, overflow ${POOL_OVERFLOW:-0})"
  echo "QueuePool timeouts total: $TOTAL_TIMEOUTS   (baseline: $BASE_TIMEOUTS)"
  echo "'Session not found':      $TOTAL_SNF"
  echo "websocket reconnects after trigger (all tabs): $WS_AFTER"
  echo "observation windows >2 min after trigger with pool timeouts: $LATE_TIMEOUTS / $LATE_WINDOWS"
  if [ "$MODE" = "revoke" ]; then
    # Last 12 browser windows (2 min): a fixed client has signed out and stopped; a looping one keeps producing 401s
    LATE_401=$(tail -n 12 "$OUT/tabs_stats.csv" | awk -F, '{s+=$7} END{print s+0}')
    LATE_WS=$(tail -n 12 "$OUT/tabs_stats.csv" | awk -F, '{s+=$2} END{print s+0}')
    TOTAL_401=$(awk -F, 'NR>1{s+=$7} END{print s+0}' "$OUT/tabs_stats.csv")
    END_DIAG=$(grep -m1 '^DIAG_END' "$OUT/tabs.log")
    echo "401 responses total / in the last 2 min: $TOTAL_401 / $LATE_401"
    echo "websocket reconnects in the last 2 min:  $LATE_WS"
    echo "$END_DIAG   (expected on_login_page = $((USERS*TABS - TABS)): every tab except the admin's)"
    if [ "$LATE_401" -eq 0 ] && [ "$LATE_WS" -le 2 ]; then
      echo "VERDICT: FIXED - tabs with revoked tokens signed out and went quiet."
    else
      echo "VERDICT: LOOPING - tabs with revoked tokens are still producing 401s / reconnects."
    fi
  elif [ "$LATE_WINDOWS" -gt 0 ] && [ "$LATE_TIMEOUTS" -ge $((LATE_WINDOWS / 2)) ] && [ "$WS_AFTER" -gt $((USERS*TABS*3)) ]; then
    echo "VERDICT: REPRODUCED - pool timeouts and reconnects continued long after the trigger ended (self-sustaining loop)."
  elif [ "$TOTAL_TIMEOUTS" -gt "$BASE_TIMEOUTS" ]; then
    echo "VERDICT: PARTIAL - the trigger caused pool timeouts, but the system recovered within ~2 min."
  else
    echo "VERDICT: NOT REPRODUCED - no pool timeouts caused by the trigger."
  fi
  echo "artifacts: $OUT/  (open-webui.log, redis.log, tabs_stats.csv, observe.log)"
} | tee -a "$OUT/run.log"

# Per-request analysis: what do the tabs that never left actually request, and in which order?
python3 - "$OUT/requests.csv" "$OUT/final_state.json" "$T_TRIG_EPOCH" <<'PY' | tee -a "$OUT/run.log"
import csv, json, sys
from collections import Counter
rows = list(csv.DictReader(open(sys.argv[1])))
states = {s["tab"]: s for s in json.load(open(sys.argv[2]))}
trig = float(sys.argv[3])
after = [r for r in rows if float(r["ts"]) >= trig]
end = max((float(r["ts"]) for r in rows), default=trig)
late = [r for r in after if float(r["ts"]) >= end - 120]
print("\n================ REQUESTS AFTER THE TRIGGER (per route, status) ================")
for (path, st), n in Counter((r["path"], r["status"]) for r in after).most_common(25):
    print(f"{n:6d}  {st:>4}  {path}")
print("\n---- last 2 minutes, per tab (tab: requests | final path | token in localStorage) ----")
per_tab = Counter(int(r["tab"]) for r in late)
for tab in sorted(states):
    s = states[tab]
    print(f"tab {tab:2d} user {s.get('user')}: {per_tab.get(tab, 0):5d} | {s.get('path')} | token={s.get('token')}")
stuck = [t for t, n in per_tab.most_common() if n > 0]
if stuck:
    t = stuck[0]
    seq = [r for r in after if int(r["tab"]) == t][-60:]
    t0 = float(seq[0]["ts"]) if seq else 0
    print(f"\n---- request sequence of the busiest tab ({t}), last {len(seq)} requests ----")
    for r in seq:
        print(f"+{float(r['ts']) - t0:7.2f}s  {r['method']:6} {r['status']:>4}  {r['path']}")
PY

log "Stack left running for inspection. Stop with: docker compose down -v"
