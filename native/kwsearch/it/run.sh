#!/bin/bash
# kwsearch integration tests (inside the harness container, see host.sh).
# Each test prints PASS/FAIL; the script exits non-zero on any FAIL.
#   tls      the feed reader refuses a Postgres whose cert a wrong CA signed
#   crash    exactly-once under a live workload with kill -9 and aborts
#            between shard commits (task 4a, 4d): index == truth, stats exact
#   panic    a feed-loop panic exits the process (code 70, task 4d)
#   xid      commit-safe reads, tombstones, savepoint xid, tombstones after restart
#   restore  a snapshot taken before deletes serves none of them after a
#            restore, and /health stays down while rows are missing (R3)
# Only when named (host.sh):
#   bench    warm search latency on a synthetic corpus (p50/p95/p99)
#   soak     hours of gen + trim + searches with kill -9 every few minutes
#   pgchaos  the feed's Postgres restarted, cut off, frozen mid-feed
#   fuzz     bad tokens and bodies on every endpoint, cross-tenant probe
#   upgrade  an index of the previous SCHEMA_VERSION: wipe, reload, == truth
#   memprep, mem, mixed, bigtenant, memverify
#            the steps host.sh MEM=<cap> runs around a capped server it
#            started itself (KW_URL points at it)
set -uo pipefail
S=/work/secrets
export KW_SUPER_URL="postgres://postgres:$(cat $S/pgpw)@kwit-pg:5432/postgres?sslmode=disable"
export KW_FEED_URL="postgres://kwsearch_feed@kwit-pg:5432/postgres" KW_FEED_PASSWORD_FILE=$S/feedpw
export KW_FEED_PW_FILE=$S/feedpw KW_TOKEN_KEYS_FILE=$S/tokenkeys KW_METRICS_TOKEN_FILE=$S/metricstoken
export KW_FEED_CA_FILE=$S/ca.crt KW_CA_FILE=$S/ca.crt KW_TLS_CERT=$S/localhost.crt KW_TLS_KEY=$S/localhost.key
export KW_LISTEN=127.0.0.1:7700 KW_URL=${KW_URL:-https://localhost:7700} RUST_BACKTRACE=1
PORT=${KW_LISTEN##*:}
H="curl -s --max-time 5 --cacert $S/ca.crt $KW_URL/health"
LOG=/work/logs; mkdir -p $LOG
# upgrade: the previous SCHEMA_VERSION's server (the commit before
# f32d5239b, built beside $BIN by whoever runs the harness).
BIN_V1=${BIN_V1:-/target/kwsearch-v1}
fails=0
pass() { echo "PASS $1 $2"; }
fail() { echo "FAIL $1 $2"; fails=$((fails+1)); }
# Every live process whose argv is exactly "$BIN serve" or "$BIN_V1 serve"
# (pure bash: the image has no pkill). A zombie has an empty cmdline and is
# not listed.
serve_pids() {
  local d a
  for d in /proc/[0-9]*; do
    { mapfile -d '' -t a < "$d/cmdline"; } 2>/dev/null || continue
    [ "${#a[@]}" -eq 2 ] && [ "${a[1]}" = serve ] || continue
    [ "${a[0]}" = "$BIN" ] || [ "${a[0]}" = "$BIN_V1" ] && echo "${d#/proc/}"
  done
}
port_open() { timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$PORT" 2>/dev/null; }
# Fails the calling test (and returns 1) if a server is still running or
# anything holds the port: a new server would die on AddrInUse while /health
# answered from the old one.
port_free() {
  local who
  who=$(serve_pids | tr '\n' ' ')
  if [ -n "$who" ] || port_open; then
    fail "$1" "127.0.0.1:$PORT already held (kwsearch serve pids: ${who:-none})"
    return 1
  fi
}
# start [VAR=value...]: a server on $KW_DATA ($SERVE_BIN, default $BIN).
start() { port_free "${FUNCNAME[1]#t_}" || return 1; (env "$@" ${SERVE_BIN:-$BIN} serve >> $LOG/serve.log 2>&1 & echo $! > /work/serve.pid); }
# The prod service's memory settings (systemd unit on the t4g.micro).
PROD_ENV="MALLOC_ARENA_MAX=2 KW_WRITER_THREADS=1 KW_WRITER_HEAP_MB=50"
# SIGKILL the recorded server and every other "$BIN serve", then wait (up to
# 10 s) until none is left and the port refuses connections.
stop() {
  local p left
  [ -s /work/serve.pid ] && kill -9 "$(cat /work/serve.pid)" 2>/dev/null
  rm -f /work/serve.pid
  for _ in $(seq 1 50); do
    left=$(serve_pids)
    for p in $left; do kill -9 "$p" 2>/dev/null; done
    [ -z "$left" ] && ! port_open && return 0
    sleep 0.2
  done
  for p in $(serve_pids); do
    echo "stop: pid $p survived SIGKILL for 10 s: $(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null)" \
         "$(grep '^State' /proc/$p/status 2>/dev/null) wchan=$(cat /proc/$p/wchan 2>/dev/null)"
  done
  port_open && echo "stop: 127.0.0.1:$PORT still accepts connections"
  fail stop "a kwsearch server outlived stop (see above)"
  return 1
}
# A new index starts a rebuilding epoch and serves only after the app's
# reconcile posts /rebuilt for it (feed.rs new_epoch). Here the feed holds
# every row, so the harness plays the app: up() marks a rebuilding epoch
# rebuilt, then waits for /health. Tests that check "down until rebuild"
# (restore) read $H directly and never call up().
OPS_CURL() { curl -s --max-time 5 --cacert $S/ca.crt -H "authorization: Bearer $($BIN token ops)" "$@"; }
mark_rebuilt() {
  local c e
  c=$(OPS_CURL $KW_URL/cursor) || return 1
  echo "$c" | grep -q '"rebuilding":true' || return 0
  e=$(echo "$c" | sed -E 's/.*"epoch":"([^"]*)".*/\1/')
  OPS_CURL -H 'content-type: application/json' -d "{\"epoch\":\"$e\"}" $KW_URL/rebuilt > /dev/null
}
up() {
  for _ in $(seq 1 ${1:-100}); do
    $H | grep -q '"up":true' && return 0
    mark_rebuilt; sleep 0.2
  done
  return 1
}
# Up WITHOUT playing the app: an epoch already rebuilt must come back by
# itself after a restart (a feed gap would keep it down, as it should).
up_nomark() { for _ in $(seq 1 ${1:-300}); do $H | grep -q '"up":true' && return 0; sleep 1; done; return 1; }
# The applied cursor as "xid seq" (GET /cursor, ops token).
cursor_of() { OPS_CURL $KW_URL/cursor | sed -nE 's/.*"seq":([0-9]+).*"xid":"([0-9]+)".*/\2 \1/p'; }
psql_() { PGPASSWORD=$(cat $S/pgpw) psql -h kwit-pg -U postgres -qAt -c "$1"; }
command -v psql >/dev/null || (apt-get update -qq && apt-get install -y -qq postgresql-client >/dev/null)
$BIN schema >/dev/null
# Each test starts from an empty feed: a horizon left by the restore test
# would read as a gap to a fresh index.
# Drained: the applied cursor (/cursor, ops token) has reached the feed's
# last row, i.e. a whole round committed past it. lag_s alone is not enough:
# it reads 0 right after a drained read, before the next round commits.
drained() {
  local want got
  want=$(psql_ "SELECT xid::text || ' ' || seq FROM keyword_feed ORDER BY xid DESC, seq DESC LIMIT 1")
  [ -n "$want" ] || return 0
  got=$(cursor_of)
  [ "$(printf '%s\n%s\n' "$want" "$got" | sort -n -k1,1 -k2,2 | tail -1)" = "$got" ]
}
wait_drained() { for _ in $(seq 1 ${1:-600}); do drained && return 0; sleep 1; done; return 1; }
reset() { psql_ "TRUNCATE keyword_feed, keyword_deletions, truth_users, truth_vaults, truth_notes, truth_chunks; UPDATE keyword_feed_horizon SET xid = '0', seq = 0"; }
# The app's feed trim (Engram.Workers.TrimKeywordFeed) of every row at or
# below "xid seq" and older than $2 seconds: the horizon moves to the
# highest row trimmed. Prints the rows trimmed.
trim_feed() {
  local x=${1% *} q=${1#* }
  psql_ "WITH d AS (DELETE FROM keyword_feed WHERE (xid, seq) <= ('$x'::xid8, $q)
           AND inserted_at < now() - interval '${2:-0} seconds' RETURNING xid, seq),
         m AS (SELECT xid, seq FROM d ORDER BY xid DESC, seq DESC LIMIT 1),
         h AS (UPDATE keyword_feed_horizon h SET xid = m.xid, seq = m.seq, updated_at = now()
               FROM m WHERE h.id = 1 AND (m.xid, m.seq) > (h.xid, h.seq) RETURNING 1)
         SELECT count(*) FROM d"
}
# Every row trimmed, applied or not (the restored-snapshot and upgrade case).
trim_all() {
  local last
  last=$(psql_ "SELECT xid::text || ' ' || seq FROM keyword_feed ORDER BY xid DESC, seq DESC LIMIT 1")
  [ -n "$last" ] && trim_feed "$last" 0 > /dev/null
}
# /health once a second into $1 ("unix_s http_code body") until $2 exists.
health_log() { while [ ! -e "$2" ]; do echo "$(date +%s) $(curl -s --max-time 2 --cacert $S/ca.crt -w ' %{http_code}' $KW_URL/health)"; sleep 1; done > "$1"; }
# The largest lag_s (and whether up was ever false) in a health log between
# two unix times: "max_lag_s ever_down".
health_between() {
  awk -v a="$2" -v b="$3" '$1 >= a && $1 <= b {
      if (match($0, /"lag_s":[0-9]+/)) { l = substr($0, RSTART + 8, RLENGTH - 8) + 0; if (l > m) m = l }
      if ($0 ~ /"up":false/) d = 1 }
    END { print m + 0, d + 0 }' "$1"
}
# Tests that run gen on a fresh seed per run use multiples of 4: gen's
# tenant(i, seed) names vaults (seed ^ 1, i) and (seed ^ 2, i), and its note
# ids hang off the vault only, so seeds 1 and 2 shared vault and note ids
# across users and the truth tables (keyed by note) mixed them (a harness
# artifact the first pgchaos run reported as 444 extra docs).
# Ask host.sh (chaosd) for a Postgres outage and wait until it is over.
chaos() {
  rm -f /work/chaos/done
  echo "$*" > /work/chaos/req.tmp && mv /work/chaos/req.tmp /work/chaos/req
  until [ -s /work/chaos/done ]; do sleep 0.5; done
}

t_tls() {
  reset
  export KW_DATA=/work/kw-tls; rm -rf $KW_DATA
  start KW_FEED_CA_FILE=$S/wrong.crt || return
  # A loaded host can take over 4 s to reach its first connect attempt.
  for _ in $(seq 1 60); do grep -q "feed connect failed" $LOG/serve.log && break; sleep 0.5; done
  if ! up 5 && grep -q "feed connect failed" $LOG/serve.log; then pass tls "wrong CA refused, never up"; else fail tls "connected or came up with a wrong CA"; fi
  stop
}

t_crash() {
  reset
  export KW_DATA=/work/kw-crash; rm -rf $KW_DATA; mkdir -p $KW_DATA
  : > $LOG/serve.log
  start || return; up || { fail crash "never up"; return; }
  KW_TENANTS=${TENANTS:-300} KW_THREADS=${THREADS:-8} KW_SECS=${SECS:-90} $BIN gen > $LOG/gen.json 2>$LOG/gen.err & GEN=$!
  kills=0
  for i in $(seq 1 ${KILLS:-12}); do
    sleep $(( (RANDOM % 5) + 2 ))
    stop; kills=$((kills+1))
    if [ $((i % 4)) -eq 0 ]; then
      start KW_CRASH_AFTER_COMMITS=$(( (RANDOM % 40) + 3 )) || { kill $GEN; return; }
      sleep 4; stop
    fi
    start || { kill $GEN; return; }
  done
  wait $GEN
  up 300
  wait_drained || { fail crash "never drained"; stop; return; }
  stop
  out=$($BIN verify 2> $LOG/verify.err); code=$?
  [ $code -eq 0 ] || explain
  echo "$out"; cat $LOG/gen.json
  echo "kills=$kills aborts=$(grep -c KW_CRASH_AFTER_COMMITS $LOG/serve.log) resumes=$(grep -c 'feed resume' $LOG/serve.log)"
  if [ $code -eq 0 ]; then pass crash "$out"; else fail crash "$out"; fi
}

t_panic() {
  reset
  export KW_DATA=/work/kw-panic; rm -rf $KW_DATA
  port_free panic || return
  KW_PANIC_AFTER_ROUNDS=3 timeout 60 $BIN serve >> $LOG/panic.log 2>&1; code=$?
  if [ $code -eq 70 ] && grep -q "feed loop died" $LOG/panic.log; then pass panic "exit 70"; else fail panic "exit $code"; fi
}

t_xid() {
  reset
  export KW_DATA=/work/kw-xid; rm -rf $KW_DATA
  start || return; up || { fail xid "never up"; return; }
  out=$($BIN xidtest); code=$?
  echo "$out"
  [ $code -eq 0 ] && pass xid "commit-safe + tombstones + savepoint" || fail xid "$out"
  late=$(echo "$out" | grep -o '"delete_user":{[^}]*' | grep -o '"user":"[^"]*' | cut -d'"' -f4)
  stop; start || return; up || { fail xid-restart "never up"; return; }
  out=$(KW_LATE_USER=$late $BIN xidtest); code=$?
  [ $code -eq 0 ] && pass xid-restart "$out" || fail xid-restart "$out"
  stop
}

t_restore() {
  reset
  export KW_DATA=/work/kw-restore; rm -rf $KW_DATA /work/kw-snap
  start || return; up || { fail restore "never up"; return; }
  ua=00000000-0000-4000-8000-0000000000a1; va=00000000-0000-4000-8000-0000000000a2
  ub=00000000-0000-4000-8000-0000000000b1; vb=00000000-0000-4000-8000-0000000000b2
  uc=00000000-0000-4000-8000-0000000000c1; vc=00000000-0000-4000-8000-0000000000c2
  for u in $ua $ub $uc; do
    v=${u%1}2
    for n in 3 4; do
      psql_ "INSERT INTO keyword_feed (user_id, op, vault_id, note_id, point_id, stamp, terms)
             VALUES ('$u', 1, '$v', '${u%1}$n', gen_random_uuid(), 1, '\\x0700000001000000')"
    done
  done
  wait_drained 60; stop
  cp -a $KW_DATA /work/kw-snap   # the "snapshot"
  start || return; up || { fail restore "never up after snapshot"; return; }
  # After the snapshot: delete user A, vault B, one note of C (feed + log).
  psql_ "BEGIN; INSERT INTO keyword_feed (user_id, op) VALUES ('$ua', 5); INSERT INTO keyword_deletions (user_id, op) VALUES ('$ua', 5);
         INSERT INTO keyword_feed (user_id, op, vault_id) VALUES ('$ub', 4, '$vb'); INSERT INTO keyword_deletions (user_id, op, vault_id) VALUES ('$ub', 4, '$vb');
         INSERT INTO keyword_feed (user_id, op, vault_id, note_id, stamp) VALUES ('$uc', 3, '$vc', '${uc%1}3', 2);
         INSERT INTO keyword_deletions (user_id, op, vault_id, note_id) VALUES ('$uc', 3, '$vc', '${uc%1}3'); COMMIT;"
  wait_drained 60; stop
  # The feed is trimmed (it was applied); the trim records its horizon.
  trim_all
  # Restore the snapshot and boot it.
  rm -rf $KW_DATA; cp -a /work/kw-snap $KW_DATA
  : > $LOG/serve.log
  start || return; sleep 5
  health=$($H)
  stop
  a=$($BIN stats $ua); b=$($BIN stats $ub); c=$($BIN stats $uc)
  echo "health=$health A=$a B=$b C=$c restored=$(grep -o '[0-9]* deletion-log deletes applied' $LOG/serve.log)"
  if echo "$health" | grep -q '"up":false' && [ "$a" = "0 0" ] && [ "$b" = "0 0" ] && [ "${c%% *}" = "1" ]; then
    pass restore "deletes applied before serving, down until rebuild"
  else
    fail restore "health=$health A=$a B=$b C=$c"
  fi
}

# One latency figure ("p50"/"p95"/"p99") from a bench output file.
lat() { grep -o "\"$2\": *[0-9.]*" "$1" | head -1 | sed 's/.*: *//'; }

# Warm search latency with maintained per-user stats. `kwsearch synth` makes
# a seeded corpus (KW_SYNTH_CHUNKS chunks, default 30k) and ~1,000 queries;
# load-eval writes it as the eval tenant x REPS (default 6, ~180k chunks)
# plus 200 filler tenants in its shard. A read-only node then answers the
# queries over keep-alive HTTPS (KW_PASSES passes) for the four filter
# cases; the unfiltered run sets the verdict (p95 under P95_MS, default 50).
# COLD=1 with a /cold mount (xfs on a zvol with primarycache=metadata) adds
# cold reads: per query, evict the index files under /cold from the page
# cache, start a read-only node, run one query. It never touches any other
# file's cache. Not part of the default set.
t_bench() {
  reset
  local D=/work/synth O=/work/out p50 p95 p99 n
  local Q=$D/queries.json
  mkdir -p $D $O
  $BIN synth $D/corpus.jsonl $Q | tee $O/synth.json || { fail bench "synth failed"; return; }
  export KW_DATA=/work/kw-bench KW_CORPUS=$D/corpus.jsonl KW_REPS=${REPS:-6}; rm -rf $KW_DATA
  KW_FILLERS=200 KW_FILLER_CHUNKS=800 $BIN load-eval | tee $O/load.json || { fail bench "load-eval failed"; return; }
  # /health stays down until the whole feed is applied (about 340k rows
  # here), so wait on the cursor first; up() then only marks it rebuilt.
  start || return
  wait_drained 1800 || { fail bench "never drained"; return; }
  up 300 || { fail bench "never up after drain"; return; }
  stop || return
  start KW_READ_ONLY=1 || return; up || { fail bench "read-only node never up"; return; }
  for cfg in "0 0" "10240 0" "0 10240" "10240 10240"; do
    set -- $cfg
    KW_INCLUDE=$1 KW_EXCLUDE=$2 KW_PASSES=${KW_PASSES:-3} $BIN bench $Q warm $O/warm-$1-$2.json \
      || { fail bench "bench warm include=$1 exclude=$2 failed"; return; }
  done
  stop || return
  n=$(lat $O/warm-0-0.json n) p50=$(lat $O/warm-0-0.json p50) p95=$(lat $O/warm-0-0.json p95) p99=$(lat $O/warm-0-0.json p99)
  if [ -n "$p95" ] && awk -v a="$p95" -v b="${P95_MS:-50}" 'BEGIN { exit !(a < b) }'; then
    pass bench "warm ms p50=$p50 p95=$p95 p99=$p99 (n=$n)"
  else
    fail bench "warm ms p50=$p50 p95=$p95 p99=$p99 (n=$n), bar p95 < ${P95_MS:-50}"
  fi
  [ "${COLD:-0}" = 1 ] && [ -d /cold ] || { echo "cold bench skipped (needs COLD=1 and a /cold mount)"; return; }
  rm -rf /cold/kw; cp -a $KW_DATA /cold/kw; sync
  : > $O/cold.lines
  for i in $(seq 0 ${COLD_N:-59}); do
    find /cold/kw -type f -exec dd if={} iflag=nocache count=0 status=none \;
    KW_DATA=/cold/kw start KW_READ_ONLY=1 || return; up 200
    KW_DATA=/cold/kw KW_SKIP=$((i*3)) KW_N=1 $BIN bench $Q cold $O/cold-one.json >/dev/null
    lat $O/cold-one.json p50 >> $O/cold.lines
    stop || return
  done
  sort -n $O/cold.lines | awk '{a[NR]=$1} END {printf "cold n=%d p50=%s p95=%s max=%s\n", NR, a[int(NR*0.5)+1], a[int(NR*0.95)+1], a[NR]}'
}

# Memory under a prod-like cap (host.sh MEM=<cap>). host.sh starts the
# server in its own capped container (KW_URL=https://kwmem-serve:7700,
# KW_DATA=/work/kw-mem) and samples its memory; these run in between.
# memprep: empty feed and truth before that server starts.
t_memprep() { reset; rm -rf /work/kw-mem; pass memprep "feed reset"; }

# mem: the write burst (BURST_TENANTS x BURST_CHUNKS chunks, plus one
# keep-set row per note of 4 chunks: 16,000 x 20 = 400k feed rows), truth
# rows alongside, then wait until the capped server has applied all of it.
t_mem() {
  up 600 || { fail mem "kwmem-serve never up"; return; }
  KW_TENANTS=${BURST_TENANTS:-16000} KW_CHUNKS=${BURST_CHUNKS:-20} KW_THREADS=${THREADS:-8} KW_TRUTH=1 \
    $BIN burst | tee $LOG/burst.json || { fail mem "burst failed"; return; }
  local t0=$SECONDS
  wait_drained 3600 || { fail mem "never drained"; return; }
  pass mem "burst $(cat $LOG/burst.json) drained in $((SECONDS - t0)) s"
}

# memverify: the index on disk (server stopped) == truth.
t_memverify() {
  export KW_DATA=/work/kw-mem
  out=$($BIN verify 2> $LOG/verify.err); code=$?
  [ $code -eq 0 ] || explain
  if [ $code -eq 0 ]; then pass verify "$out"; else fail verify "$out"; fi
}

# The feed rows of the note behind one missing and one extra point.
explain() {
  cat $LOG/verify.err
  for kind in missing extra; do
    p=$(grep "$kind sample" $LOG/verify.err | grep -oE '[0-9a-f-]{36}' | head -1)
    [ -n "$p" ] || continue
    echo "== $kind $p"
    psql_ "SELECT note_id FROM keyword_feed WHERE point_id = '$p' LIMIT 1"
    psql_ "SELECT xid, seq, op, stamp, point_id = '$p' AS this, array_length(keep, 1), '$p' = ANY(keep) AS kept FROM keyword_feed
           WHERE note_id = (SELECT note_id FROM keyword_feed WHERE point_id = '$p' LIMIT 1) ORDER BY xid, seq"
  done
}

# The whole feed applied in one catch-up from an empty index: big rounds,
# and xids past a digit-count boundary (the text-sorted xid bug).
t_replay() {
  reset
  export KW_DATA=/work/kw-replay; rm -rf $KW_DATA
  KW_TENANTS=${TENANTS:-30} KW_THREADS=${THREADS:-8} KW_SECS=${SECS:-20} KW_OPS=${OPS:-0} $BIN gen > /dev/null
  start || return; up 300; wait_drained; stop
  if $BIN verify 2> $LOG/verify.err; then pass replay "$(tail -1 $LOG/verify.err)"; else explain; fail replay "mismatch"; fi
}

# Review N3: a node behind the feed (fresh, or restored from a snapshot still
# inside the feed window) answers nothing until it has replayed to the head.
t_catchup() {
  reset
  export KW_DATA=/work/kw-catchup; rm -rf $KW_DATA
  KW_TENANTS=${TENANTS:-100} KW_THREADS=${THREADS:-8} KW_SECS=${SECS:-20} $BIN gen > /dev/null
  start || return
  for _ in $(seq 1 100); do $H > /dev/null && break; sleep 0.1; done
  early=$($H)
  tok=$($BIN token '{"s":"search","u":"00000000-0000-4000-8000-000000000001","v":["00000000-0000-4000-8000-000000000002"]}')
  code=$(curl -s -o /dev/null -w '%{http_code}' --cacert $S/ca.crt -H "authorization: Bearer $tok" \
         -H 'content-type: application/json' -d '{"terms":[1],"limit":5}' $KW_URL/search)
  wait_drained; up 100; late=$($H); stop
  if echo "$early" | grep -q '"up":false' && [ "$code" = 503 ] && echo "$late" | grep -q '"up":true'; then
    pass catchup "down and 503 while behind, up once drained"
  else
    fail catchup "early=$early search=$code late=$late"
  fi
}

# Searches answered only 200 in a `kwsearch load` output ("codes" map).
only_200() { grep -qE '"codes":\{"200":[0-9]+\}' "$1"; }
codes_of() { grep -o '"codes":{[^}]*}' "$1"; }
# a < b for decimals.
lt() { [ -n "$1" ] && awk -v a="$1" -v b="$2" 'BEGIN { exit !(a < b) }'; }

# mixed (MEM mode): steady searches (MIXED_QPS a second, 20) on a loaded
# tenant (the synth corpus, 30k chunks) while the mem write burst (about
# 400k feed rows) lands, until the capped server has applied all of it.
# Pass: every search answered 200 (no 5xx, no dropped connection) and p95
# under P95_MS (50) during the writes; memverify (index == truth) and the
# memcap check run after it in host.sh.
t_mixed() {
  up 600 || { fail mixed "kwmem-serve never up"; return; }
  local D=/work/synth O=/work/out L t0 msg
  mkdir -p $D $O
  $BIN synth $D/corpus.jsonl $D/queries.json > $O/synth.json || { fail mixed "synth failed"; return; }
  KW_CORPUS=$D/corpus.jsonl KW_REPS=1 KW_TRUTH=1 $BIN load-eval > $O/load.json || { fail mixed "load-eval failed"; return; }
  wait_drained 1800 || { fail mixed "eval tenant never drained"; return; }
  rm -f /work/mixed.stop
  KW_QUERIES=$D/queries.json KW_QPS=${MIXED_QPS:-20} KW_STOP=/work/mixed.stop $BIN load > $LOG/mixed-load.json & L=$!
  t0=$SECONDS
  KW_TENANTS=${BURST_TENANTS:-16000} KW_CHUNKS=${BURST_CHUNKS:-20} KW_THREADS=${THREADS:-8} KW_TRUTH=1 \
    $BIN burst > $LOG/mixed-burst.json || fail mixed "burst failed"
  wait_drained 3600 || fail mixed "never drained"
  touch /work/mixed.stop; wait $L
  msg="burst $(cat $LOG/mixed-burst.json) drained in $((SECONDS - t0)) s; searches $(codes_of $LOG/mixed-load.json)"
  msg="$msg ms p50=$(lat $LOG/mixed-load.json p50) p95=$(lat $LOG/mixed-load.json p95) p99=$(lat $LOG/mixed-load.json p99)"
  if only_200 $LOG/mixed-load.json && lt "$(lat $LOG/mixed-load.json p95)" ${P95_MS:-50}; then
    pass mixed "$msg"
  else
    fail mixed "$msg (bar: only 200s, p95 < ${P95_MS:-50})"
  fi
}

# bigtenant (MEM mode): one tenant of BIG_CHUNKS chunks (2M) over BIG_NOTES
# x BIG_REPS notes (40k x 5 = 200k notes; the size assumed for 5x our
# largest user, no prod figure is on record) plus 200 filler tenants in its
# shard, all fed through the capped server. Pass: warm p95 under P95_MS
# (50) unfiltered (the 10k-id include and exclude runs are reported);
# memverify and the memcap check run after it in host.sh.
t_bigtenant() {
  up 600 || { fail bigtenant "kwmem-serve never up"; return; }
  local D=/work/synth-big O=/work/out-big t0 cfg f
  local reps=${BIG_REPS:-5} notes=${BIG_NOTES:-40000} chunks=${BIG_CHUNKS:-2000000}
  mkdir -p $D $O
  KW_SYNTH_CHUNKS=$((chunks / reps)) KW_NOTES=$notes $BIN synth $D/corpus.jsonl $D/queries.json > $O/synth.json \
    || { fail bigtenant "synth failed"; return; }
  t0=$SECONDS
  KW_CORPUS=$D/corpus.jsonl KW_REPS=$reps KW_TRUTH=1 KW_FILLERS=200 KW_FILLER_CHUNKS=800 \
    $BIN load-eval > $O/load.json || { fail bigtenant "load-eval failed"; return; }
  rm -f $D/corpus.jsonl
  wait_drained 7200 || { fail bigtenant "never drained"; return; }
  echo "bigtenant: $(cat $O/load.json) written and applied in $((SECONDS - t0)) s"
  for cfg in "0 0" "4 0" "10240 0" "0 10240"; do
    set -- $cfg
    KW_REPS=$reps KW_NOTES=$notes KW_INCLUDE=$1 KW_EXCLUDE=$2 KW_PASSES=${KW_PASSES:-1} \
      $BIN bench $D/queries.json warm $O/warm-$1-$2.json || { fail bigtenant "bench include=$1 exclude=$2 failed"; return; }
  done
  KW_BENCH_FILLER=1 KW_PASSES=${KW_PASSES:-1} $BIN bench $D/queries.json warm $O/warm-small.json \
    || { fail bigtenant "small-vault bench failed"; return; }
  KW_REPS=$reps KW_NOTES=$notes KW_PASSES=1 KW_N=${KW_N:-200} $BIN bench $D/queries.json cold $O/cold-0-0.json || true
  f=$O/warm-0-0.json
  if lt "$(lat $f p95)" ${P95_MS:-50}; then
    pass bigtenant "warm ms p50=$(lat $f p50) p95=$(lat $f p95) p99=$(lat $f p99) (n=$(lat $f n))"
  else
    fail bigtenant "warm ms p50=$(lat $f p50) p95=$(lat $f p95) p99=$(lat $f p99) (n=$(lat $f n)), bar p95 < ${P95_MS:-50}"
  fi
}

# soak (SOAK_H hours, 2): the gen workload, one connection, 30 s runs a
# minute, each on SOAK_TENANTS (300) fresh tenants (a new seed per run, as
# gen's deletes would otherwise kill a fixed set within minutes); the app's
# feed trim every 5 min (applied rows older than 60 s go, the horizon
# moves); 5 searches a second on gen tenants; kill -9 and restart every
# SOAK_KILL_MIN..SOAK_KILL_MAX s (120..300; every 4th restart first aborts
# mid-round, KW_CRASH_AFTER_COMMITS). Prod memory env. RssAnon (the
# process's own memory, not the mmapped index) sampled every 10 s. Pass:
# index == truth at the end; no feed gap (the trim never outran what was
# applied); no 5xx but 503 (503 while catching up after a kill, and no
# answer while down, are expected); every restart up again with no
# /rebuilt; RssAnon under 500 MiB and not growing (the peak of the last
# third of the server's lives at most 1.5x the first third's + 64 MiB).
t_soak() {
  reset
  export KW_DATA=/work/kw-soak; rm -rf $KW_DATA /work/soak.stop
  : > $LOG/serve.log; : > $LOG/soak-rss.log; : > $LOG/soak-trim.log
  local secs end life=1 kills=0 aborts=0 ok=1 G T R L out code gaps bad first last max lives
  local lo=${SOAK_KILL_MIN:-120} hi=${SOAK_KILL_MAX:-300}
  secs=$(awk -v h="${SOAK_H:-2}" 'BEGIN { printf "%d", h * 3600 }')
  start $PROD_ENV || return; up || { fail soak "never up"; return; }
  echo $life > /work/soak.life
  ( k=0; while [ ! -e /work/soak.stop ]; do k=$((k+1))
      KW_SEED=$((k * 4)) KW_TENANTS=${SOAK_TENANTS:-300} KW_THREADS=1 KW_SECS=30 \
        timeout -s KILL 90 $BIN gen >> $LOG/soak-gen.json 2>> $LOG/soak-gen.err
      sleep 30
    done ) & G=$!
  ( while sleep 300 && [ ! -e /work/soak.stop ]; do
      c=$(cursor_of); [ -n "$c" ] && echo "$(date +%s) cursor $c trimmed $(trim_feed "$c" 60)" >> $LOG/soak-trim.log
    done ) & T=$!
  ( while [ ! -e /work/soak.stop ]; do
      kb=$(awk '/^RssAnon/ { print $2 }' /proc/$(cat /work/serve.pid 2>/dev/null)/status 2>/dev/null)
      [ -n "$kb" ] && echo "$(date +%s) $(cat /work/soak.life) $kb" >> $LOG/soak-rss.log
      sleep 10
    done ) & R=$!
  KW_LOAD=gen KW_SEED=4 KW_TENANTS=${SOAK_TENANTS:-300} KW_QPS=5 KW_STOP=/work/soak.stop $BIN load > $LOG/soak-load.json & L=$!
  end=$((SECONDS + secs))
  while [ $SECONDS -lt $end ]; do
    sleep $((lo + RANDOM % (hi - lo + 1)))
    stop || { ok=0; break; }
    kills=$((kills+1))
    if [ $((kills % 4)) -eq 0 ]; then
      life=$((life+1)); echo $life > /work/soak.life
      start $PROD_ENV KW_CRASH_AFTER_COMMITS=$(( (RANDOM % 40) + 3 )) || { ok=0; break; }
      sleep 8; stop || { ok=0; break; }
      aborts=$((aborts+1))
    fi
    life=$((life+1)); echo $life > /work/soak.life
    start $PROD_ENV || { ok=0; break; }
    up_nomark 600 || { fail soak "not up 600 s after kill $kills: $($H)"; ok=0; break; }
  done
  touch /work/soak.stop
  wait $L; kill $T 2>/dev/null; wait $G $R 2>/dev/null
  [ $ok = 1 ] || { fail soak "stopped early after $kills kills (see $LOG/serve.log)"; return; }
  if ! { up_nomark 600 && wait_drained 900; }; then fail soak "not drained at the end: $($H)"; return; fi
  stop
  out=$($BIN verify 2> $LOG/verify.err); code=$?
  [ $code -eq 0 ] || explain
  gaps=$(grep -c 'feed gap' $LOG/serve.log)
  bad=$(codes_of $LOG/soak-load.json | sed 's/"503":[0-9]*//' | grep -oE '"5[0-9][0-9]":[0-9]+')
  read -r first last max lives < <(awk '{ if ($3 > pk[$2]) pk[$2] = $3; if ($3 > mx) mx = $3; if ($2 > n) n = $2 }
    END { t = int(n / 3); if (t < 1) t = 1
          for (i = 1; i <= n; i++) { if (i <= t && pk[i] > f) f = pk[i]; if (i > n - t && pk[i] > l) l = pk[i] }
          printf "%d %d %d %d\n", f / 1024, l / 1024, mx / 1024, n }' $LOG/soak-rss.log)
  local msg="$(awk -v s=$secs 'BEGIN { printf "%.1f", s / 3600 }') h, lives=$lives kills=$kills aborts=$aborts"
  msg="$msg trims=$(wc -l < $LOG/soak-trim.log) rows_trimmed=$(awk '{ s += $NF } END { print s + 0 }' $LOG/soak-trim.log)"
  msg="$msg gaps=$gaps searches $(codes_of $LOG/soak-load.json) RssAnon MiB first-third peak=$first last-third peak=$last max=$max verify=$out"
  if [ $code -eq 0 ] && [ "$gaps" = 0 ] && [ -z "$bad" ] && [ "$max" -lt 500 ] \
     && [ "$last" -le $(( first * 3 / 2 + 64 )) ]; then
    pass soak "$msg"
  else
    fail soak "$msg"
  fi
}

# pgchaos: while gen writes (one connection, 10 s runs 5 s apart, a new
# seed each: well under what the feed applies, so any lag is the outage's;
# 4 unthrottled connections outran the apply on FastRaid) and a
# probe searches twice a second, the feed's Postgres is restarted, then cut
# off the network for PGCHAOS_S (60) s, then frozen (docker pause) as long;
# host.sh (chaosd) does the Docker side. Per outage, pass: the feed
# recovers (lag_s under 5 s) within RECOVER_S (120) s after Postgres is
# back, and /health tells the truth meanwhile (for the 60 s outages lag_s
# climbs to at least the outage minus 10 s, or up goes false). Overall:
# every search answered 200 (the last applied index keeps serving), the
# server never exits, and at the end index == truth (no row lost or
# applied twice).
t_pgchaos() {
  reset
  export KW_DATA=/work/kw-pgchaos; rm -rf $KW_DATA /work/pgchaos.stop
  : > $LOG/serve.log
  local secs=${PGCHAOS_S:-60} rec=${RECOVER_S:-120} what a b r lag maxlag down ok=1 msg="" HL G L alive out code
  # A gen transaction cut off mid-way must not hold its locks (and the
  # feed's xmin) forever: the harness's own writer, not kwsearch.
  psql_ "ALTER ROLE postgres SET idle_in_transaction_session_timeout = '20s'"
  start || return; up || { fail pgchaos "never up"; return; }
  health_log $LOG/pgchaos-health.log /work/pgchaos.stop & HL=$!
  ( k=0; while [ ! -e /work/pgchaos.stop ]; do k=$((k+1))
      KW_SEED=$((k * 4)) KW_TENANTS=${TENANTS:-100} KW_THREADS=1 KW_SECS=10 \
        timeout -s KILL 40 $BIN gen >> $LOG/pgchaos-gen.json 2>> $LOG/pgchaos-gen.err
      sleep 5
    done ) & G=$!
  KW_LOAD=gen KW_SEED=4 KW_TENANTS=${TENANTS:-100} KW_QPS=2 KW_STOP=/work/pgchaos.stop $BIN load > $LOG/pgchaos-load.json & L=$!
  sleep 20
  for what in restart netdrop pause; do
    a=$(date +%s); chaos $what $secs; b=$(date +%s)
    r=""
    for _ in $(seq 1 1200); do
      lag=$($H | sed -nE 's/.*"lag_s":([0-9]+).*/\1/p')
      [ -n "$lag" ] && [ "$lag" -lt 5 ] && { r=$(( $(date +%s) - b )); break; }
      sleep 1
    done
    sleep 2
    read -r maxlag down < <(health_between $LOG/pgchaos-health.log $a $((b + ${r:-1200})))
    msg="$msg $what: out $((b - a)) s, max lag_s $maxlag, down=$down, recovered ${r:-never} s after;"
    [ -n "$r" ] && [ "$r" -le "$rec" ] || ok=0
    [ $what = restart ] || [ "$down" = 1 ] || [ "$maxlag" -ge $((secs - 10)) ] || ok=0
    sleep 20
  done
  touch /work/pgchaos.stop; wait $L $G $HL 2>/dev/null
  psql_ "ALTER ROLE postgres RESET idle_in_transaction_session_timeout"
  alive=$(serve_pids)
  grep -q 'feed loop died' $LOG/serve.log && alive=""
  wait_drained 600 || { fail pgchaos "never drained after the outages:$msg"; return; }
  stop
  out=$($BIN verify 2> $LOG/verify.err); code=$?
  [ $code -eq 0 ] || explain
  msg="$msg searches $(codes_of $LOG/pgchaos-load.json), server alive=${alive:+yes}, verify=$out"
  if [ $ok = 1 ] && [ $code -eq 0 ] && [ -n "$alive" ] && only_200 $LOG/pgchaos-load.json; then
    pass pgchaos "$msg"
  else
    fail pgchaos "$msg (bar: recovered within $rec s, honest lag, only 200s, alive, verify)"
  fi
}

# fuzz: malformed, oversized, expired, wrong-key and wrong-scope tokens and
# bodies on /search /bulk /notes /rebuilt /cursor /metrics (and /health,
# unknown paths and methods), then the cross-tenant probe (`kwsearch
# xtenant`: 600 users sharing term ids, many sharing a shard). Pass: no 5xx
# and no dropped connection, each probe's expected status, no panic in the
# log, the server still up after, and no point of another user in any
# answer (xtenant exit 0).
t_fuzz() {
  reset
  export KW_DATA=/work/kw-fuzz; rm -rf $KW_DATA; : > $LOG/serve.log; : > $LOG/fuzz.log
  local F=/work/fuzz bad=0 n=0 s b o m q x nb code
  # xtenant user 0 and its vault; another user's; the fuzz bulk user.
  local U=00000000-7e57-0000-0000-000000000000 V=00000000-7e58-0000-0000-000000000000
  local U2=00000000-7e57-0000-0000-000000000001 V2=00000000-7e58-0000-0000-000000000001
  local UF=00000000-0000-4000-8000-0000000000f1 VF=00000000-0000-4000-8000-0000000000f2
  local NIL=00000000-0000-0000-0000-000000000000 MAX=ffffffff-ffff-ffff-ffff-ffffffffffff
  rm -rf $F; mkdir -p $F
  start || return; up || { fail fuzz "never up"; return; }
  $BIN xtenant seed > $LOG/xtenant-seed.json || { fail fuzz "xtenant seed failed"; return; }
  wait_drained 300 || { fail fuzz "seed never drained"; return; }
  head -c 48 /dev/urandom | base64 | tr -d '/+=' > $F/wrongkey
  tok() { KW_TOKEN_EXP_IN=${2:-120} $BIN token "$1"; }
  b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
  # probe WANT(regex) METHOD PATH AUTH(header value, or -) [BODY or @file]
  probe() {
    local want=$1 method=$2 path=$3 auth=$4 body=${5:-} c args=()
    [ "$auth" = - ] || args+=(-H "authorization: $auth")
    [ -n "$body" ] && args+=(-H 'content-type: application/json' --data-binary "$body")
    c=$(curl -s -o $F/last.body -w '%{http_code}' --max-time 60 --cacert $S/ca.crt --path-as-is \
          -X "$method" "${args[@]}" "$KW_URL$path")
    n=$((n+1))
    echo "$c want=$want $method $path auth=${auth:0:24} body=${body:0:60}" >> $LOG/fuzz.log
    if [ "$c" = 000 ] || [ "${c:0:1}" = 5 ] || [[ ! "$c" =~ ^($want)$ ]]; then
      bad=$((bad+1))
      echo "fuzz: got $c want $want: $method $path auth=${auth:0:40} body=${body:0:80} -> $(head -c 200 $F/last.body)"
    fi
  }
  s=$(tok "{\"s\":\"search\",\"u\":\"$U\",\"v\":[\"$V\"]}")
  b=$(tok "{\"s\":\"bulk\",\"u\":\"$UF\"}")
  o=$(tok ops)
  m=$(cat $S/metricstoken)
  q='{"terms":[1,2,3],"limit":10}'

  # Tokens on /search: only a valid search token passes.
  probe 200 POST /search "Bearer $s" "$q"
  probe 401 POST /search - "$q"
  probe 401 POST /search "Bearer " "$q"
  probe 401 POST /search "Bearer" "$q"
  probe 401 POST /search "Basic $s" "$q"
  probe 401 POST /search "bearer $s" "$q"
  probe 401 POST /search "Bearer  $s" "$q"
  probe 401 POST /search "Bearer abc" "$q"
  probe 401 POST /search "Bearer a.b" "$q"
  probe 401 POST /search "Bearer ..." "$q"
  probe 401 POST /search "Bearer ${s%?}" "$q"
  probe 401 POST /search "Bearer ${s}x" "$q"
  probe 401 POST /search "Bearer ${s%%.*}" "$q"
  probe 401 POST /search "Bearer ${s}.${s#*.}" "$q"
  x=$(printf '%s' "{\"s\":\"search\",\"u\":\"$U2\",\"v\":[\"$V2\"],\"exp\":$(( $(date +%s) + 60 ))}" | b64url)
  probe 401 POST /search "Bearer $x.${s#*.}" "$q"
  probe 401 POST /search "Bearer $(KW_TOKEN_KEYS_FILE=$F/wrongkey tok "{\"s\":\"search\",\"u\":\"$U\",\"v\":[\"$V\"]}")" "$q"
  probe 401 POST /search "Bearer $(tok "{\"s\":\"search\",\"u\":\"$U\",\"v\":[\"$V\"]}" -5)" "$q"
  probe 401 POST /search "Bearer $(tok "{\"s\":\"search\",\"u\":\"$U\",\"v\":[\"$V\"]}" 0)" "$q"
  probe 401 POST /search "Bearer $(tok "{\"s\":\"search\",\"u\":\"$U\",\"v\":[\"$V\"]}" 1000)" "$q"
  probe 401 POST /search "Bearer $(tok "{\"s\":\"search\",\"u\":\"$U\",\"v\":[\"$V\"]}" none)" "$q"
  for x in '"9999999999"' 1e30 -1 18446744073709551616 null; do
    probe 401 POST /search "Bearer $(tok "{\"s\":\"search\",\"u\":\"$U\",\"v\":[\"$V\"],\"exp\":$x}" none)" "$q"
  done
  probe 401 POST /search "Bearer $b" "$q"
  probe 401 POST /search "Bearer $o" "$q"
  probe 401 POST /search "Bearer $m" "$q"
  probe 401 POST /search "Bearer $(tok "{\"s\":\"SEARCH\",\"u\":\"$U\",\"v\":[\"$V\"]}")" "$q"
  probe 401 POST /search "Bearer $(tok "{\"s\":\"search\",\"u\":\"nope\",\"v\":[\"$V\"]}")" "$q"
  probe 401 POST /search "Bearer $(tok "{\"s\":\"search\",\"u\":\"$U\",\"v\":\"$V\"}")" "$q"
  probe 401 POST /search "Bearer $(tok "{\"u\":\"$U\",\"v\":[\"$V\"]}")" "$q"
  probe 400 POST /search "Bearer $(tok "{\"s\":\"search\",\"u\":\"$U\",\"v\":[]}")" "$q"
  probe '200|401' POST /search "Bearer $(tok "{\"s\":\"search\",\"u\":\"$U2\",\"u\":\"$U\",\"v\":[\"$V\"]}")" "$q"
  probe '4..' POST /search "Bearer $(head -c 100000 /dev/zero | tr '\0' a)" "$q"
  probe '4..' POST /search "Bearer $(printf '\xff\xfe')$s" "$q"

  # Bodies on /search.
  for x in '' null '[]' '{}' '{' '{"terms":"x","limit":1}' '{"terms":[-1],"limit":1}' \
           '{"terms":[4294967296],"limit":1}' '{"terms":[1.5],"limit":1}' '{"terms":[1],"limit":0}' \
           '{"terms":[1],"limit":4097}' '{"terms":[1],"limit":-1}' '{"terms":[1],"limit":1e100}' \
           "{\"terms\":[1],\"limit\":10,\"u\":\"$U2\"}" "{\"terms\":[1],\"limit\":10,\"v\":[\"$V2\"]}" \
           '{"terms":[1],"limit":10,"gen":99}' '{"terms":[1],"limit":10,"gen":40000}' \
           '{"terms":[1],"limit":10,"include_b64":"!!!"}' '{"terms":[1],"limit":10,"include_b64":"AAAA"}' \
           '{"terms":[1],"limit":10,"exclude_b64":"AAAAAAAAAAAAAAAAAAAAAA="}' '{"terms":[1],"limit":10}x'; do
    probe 400 POST /search "Bearer $s" "$x"
  done
  for x in '{"terms":[],"limit":10}' '{"terms":[1],"limit":4096}' '{"terms":[1],"limit":10,"include_b64":""}' \
           '{"terms":[1],"limit":10,"exclude_b64":null}' '{"terms":[1,1,1,1],"limit":1}' \
           '{"terms":[4294967295,0],"limit":3}'; do
    probe 200 POST /search "Bearer $s" "$x"
  done
  printf '{"terms":[%s],"limit":5}' "$(seq -s, 1 1024)" > $F/t1024; probe 200 POST /search "Bearer $s" @$F/t1024
  printf '{"terms":[%s],"limit":5}' "$(seq -s, 1 1025)" > $F/t1025; probe 400 POST /search "Bearer $s" @$F/t1025
  printf '{"terms":[1],"limit":5,"include_b64":"%s"}' "$(head -c $((16 * 10240)) /dev/urandom | base64 -w0)" > $F/i10240
  probe 200 POST /search "Bearer $s" @$F/i10240
  printf '{"terms":[1],"limit":5,"exclude_b64":"%s"}' "$(head -c $((16 * 10241)) /dev/urandom | base64 -w0)" > $F/e10241
  probe 400 POST /search "Bearer $s" @$F/e10241
  printf '{"terms":%s1%s,"limit":1}' "$(printf '[%.0s' $(seq 1 5000))" "$(printf ']%.0s' $(seq 1 5000))" > $F/deep
  probe 400 POST /search "Bearer $s" @$F/deep
  { printf '{"terms":[1],"limit":1,"pad":"'; head -c $((3 << 20)) /dev/zero | tr '\0' a; printf '"}'; } > $F/big3m
  probe 413 POST /search "Bearer $s" @$F/big3m
  printf '{"terms":[1],"limit":1,"pad":"a\\u0000b"}' > $F/nul; probe 400 POST /search "Bearer $s" @$F/nul
  probe 405 GET /search "Bearer $s"
  probe '405' DELETE /search "Bearer $s"

  # /bulk (the fuzz user's bulk token; never an xtenant user).
  nb() { printf '{"vault":"%s","note":"%s","stamp":%s,"xmax":%s,"keep_b64":"%s","docs":[%s]%s}' "$@"; }
  local P1=00000000-0000-4000-8000-00000000f101 N1=00000000-0000-4000-8000-00000000f201
  local K1="AAAAAAAAQACAAAAAAADxAQ=="   # P1's 16 bytes, base64
  local T1="YwAAAAEAAAA="              # kwfeed pack [(99, 1)]
  probe 401 POST /bulk "Bearer $s" '{"age_ms":0,"notes":[]}'
  probe 401 POST /bulk "Bearer $o" '{"age_ms":0,"notes":[]}'
  probe 401 POST /bulk "Bearer $m" '{"age_ms":0,"notes":[]}'
  probe 200 POST /bulk "Bearer $b" '{"age_ms":0,"notes":[]}'
  for x in '' '{}' '{"age_ms":-1,"notes":[]}' '{"age_ms":0}' '{"age_ms":0,"notes":[],"u":"x"}' \
           '{"age_ms":18446744073709551616,"notes":[]}' '{"age_ms":0,"notes":[],"gen":2}' \
           "{\"age_ms\":0,\"notes\":[$(nb $VF $N1 1 1 '!!' '')]}" \
           "{\"age_ms\":0,\"notes\":[$(nb $VF $N1 1 1 AAAA '')]}" \
           "{\"age_ms\":0,\"notes\":[$(nb $VF $N1 1 1 $K1 "{\"point\":\"$P1\",\"terms_b64\":\"!!\"}")]}" \
           "{\"age_ms\":0,\"notes\":[$(nb $VF nope 1 1 $K1 '')]}" \
           "{\"age_ms\":0,\"notes\":[$(nb $VF $N1 1 -1 $K1 '')]}"; do
    probe 400 POST /bulk "Bearer $b" "$x"
  done
  probe 409 POST /bulk "Bearer $b" '{"age_ms":3601000,"notes":[]}'
  probe 409 POST /bulk "Bearer $b" '{"age_ms":18446744073709551615,"notes":[]}'
  for x in "$(nb $VF $N1 1 1 $K1 "{\"point\":\"$P1\",\"terms_b64\":\"$T1\"}")" \
           "$(nb $VF $N1 2 1 $K1 "{\"point\":\"$P1\",\"terms_b64\":\"AAAAAAA=\"}")" \
           "$(nb $VF $N1 3 1 '' "{\"point\":\"$P1\",\"terms_b64\":\"$T1\"}")" \
           "$(nb $VF $N1 4 1 $K1 "{\"point\":\"$P1\",\"terms_b64\":\"$T1\"}" ',"cont":true')" \
           "$(nb $VF $N1 -9223372036854775808 18446744073709551615 $K1 '')" \
           "$(nb $NIL $NIL 1 0 '' '')" "$(nb $MAX $MAX 9223372036854775807 0 '' '')"; do
    probe 200 POST /bulk "Bearer $b" "{\"age_ms\":0,\"notes\":[$x]}"
  done
  { printf '{"age_ms":0,"notes":['; for i in $(seq 1 1001); do nb $VF $N1 1 1 '' ''; [ $i -lt 1001 ] && printf ,; done; printf ']}'; } > $F/n1001
  probe 400 POST /bulk "Bearer $b" @$F/n1001
  { printf '{"age_ms":0,"notes":[],"pad":"'; head -c $((65 << 20)) /dev/zero | tr '\0' a; printf '"}'; } > $F/big65m
  probe 413 POST /bulk "Bearer $b" @$F/big65m
  rm -f $F/big65m

  # /notes.
  probe 200 POST /notes "Bearer $b" '{"limit":10}'
  probe 401 POST /notes "Bearer $s" '{"limit":10}'
  probe 401 POST /notes "Bearer $o" '{"limit":10}'
  for x in '' '{}' '{"limit":0}' '{"limit":10001}' '{"limit":10,"after":"zzz"}' '{"limit":10,"gen":7}' '{"limit":-1}'; do
    probe 400 POST /notes "Bearer $b" "$x"
  done
  probe 200 POST /notes "Bearer $b" "{\"limit\":10,\"after\":\"$NIL\"}"
  probe 200 POST /notes "Bearer $b" "{\"limit\":10,\"after\":\"$MAX\"}"
  probe 200 POST /notes "Bearer $b" "{\"limit\":10,\"after\":\"$MAX\",\"until\":\"$NIL\"}"
  probe 200 POST /notes "Bearer $b" "{\"limit\":10000,\"until\":\"$NIL\"}"

  # /rebuilt (ops only; never the current epoch here).
  probe 401 POST /rebuilt "Bearer $s" '{"epoch":"x"}'
  probe 401 POST /rebuilt "Bearer $b" '{"epoch":"x"}'
  probe 401 POST /rebuilt "Bearer $m" '{"epoch":"x"}'
  for x in '' '{}' '{"epoch":1}' '{"epoch":"x","y":1}'; do probe 400 POST /rebuilt "Bearer $o" "$x"; done
  probe 409 POST /rebuilt "Bearer $o" '{"epoch":"nope"}'
  { printf '{"epoch":"'; head -c $((1 << 20)) /dev/zero | tr '\0' a; printf '"}'; } > $F/epoch1m
  probe 409 POST /rebuilt "Bearer $o" @$F/epoch1m
  probe 405 GET /rebuilt "Bearer $o"

  # /cursor, /metrics, /health, unknown paths.
  probe 200 GET /cursor "Bearer $o"
  for x in - "Bearer $s" "Bearer $b" "Bearer $m" "Bearer ${o%?}"; do probe 401 GET /cursor "$x"; done
  probe 405 POST /cursor "Bearer $o" '{}'
  probe 200 GET /metrics "Bearer $m"
  for x in - "Bearer ${m%?}" "Bearer ${m}x" "Bearer $o" "Bearer " "Bearer  $m" "Basic $m" "Bearer ${m:0:1}"; do
    probe 401 GET /metrics "$x"
  done
  probe 200 GET /health -
  probe 405 POST /health - '{}'
  probe 404 GET /admin -
  probe 404 GET /search/ "Bearer $s"
  probe '4..' GET /../metrics "Bearer $m"
  probe '4..' OPTIONS /search -

  local panics alive xt xcode
  panics=$(grep -c 'panicked' $LOG/serve.log)
  alive=$(serve_pids)
  $H | grep -q '"up":true' || alive=""
  xt=$($BIN xtenant probe); xcode=$?
  echo "$xt"
  local msg="$n probes, $bad unexpected, panics=$panics alive=${alive:+yes} xtenant=$xt"
  if [ $bad -eq 0 ] && [ "$panics" = 0 ] && [ -n "$alive" ] && [ $xcode -eq 0 ]; then
    pass fuzz "$msg"
  else
    fail fuzz "$msg (see $LOG/fuzz.log)"
  fi
}

# upgrade: an index written by the previous SCHEMA_VERSION's server
# (BIN_V1: the commit before f32d5239b, no schema file) under the gen
# workload, then the feed trimmed past it as the app's trim does. The
# current server must drop it at start ("dropping g1"), write schema 2,
# stay down (rebuilding) through the reload, take the reload through /bulk
# (`kwsearch reconcile`, the app's full walk, while gen keeps writing: a
# newer epoch than the walk's means walk again, as the app does), serve
# after /rebuilt, and end == truth.
t_upgrade() {
  [ -x "$BIN_V1" ] || { fail upgrade "no previous-version server at $BIN_V1"; return; }
  reset
  export KW_DATA=/work/kw-upgrade; rm -rf $KW_DATA; : > $LOG/serve.log
  local G e c try down out code v1docs
  KW_TENANTS=100 KW_THREADS=4 KW_SECS=20 $BIN gen > /dev/null
  SERVE_BIN=$BIN_V1 start || return
  up 300 && wait_drained || { fail upgrade "v1 server never drained"; return; }
  stop || return
  [ -e $KW_DATA/schema ] && { fail upgrade "the v1 index already has a schema file"; return; }
  v1docs=$(find $KW_DATA/g1 -type f | wc -l)
  trim_all
  start || return
  KW_TENANTS=100 KW_THREADS=2 KW_SECS=40 KW_SEED=1 $BIN gen > $LOG/upgrade-gen.json & G=$!
  for _ in $(seq 1 50); do $H > /dev/null && break; sleep 0.2; done
  sleep 3; down=$($H)
  for try in 1 2 3; do
    e=$(OPS_CURL $KW_URL/cursor | sed -nE 's/.*"epoch":"([^"]*)".*/\1/p')
    $BIN reconcile > $LOG/upgrade-reconcile.$try.json || { fail upgrade "reconcile refused: $(cat $LOG/upgrade-reconcile.$try.json)"; return; }
    c=$(OPS_CURL -o /dev/null -w '%{http_code}' -H 'content-type: application/json' -d "{\"epoch\":\"$e\"}" $KW_URL/rebuilt)
    [ "$c" = 200 ] && break
  done
  wait $G
  up_nomark 300 && wait_drained || { fail upgrade "never up after /rebuilt (tries=$try, last $c): $($H)"; return; }
  stop
  out=$($BIN verify 2> $LOG/verify.err); code=$?
  [ $code -eq 0 ] || explain
  local msg="v1 files=$v1docs dropped=$(grep -c 'index schema is not v' $LOG/serve.log) schema=$(cat $KW_DATA/schema 2>/dev/null)"
  msg="$msg during reload: $down; walks=$try /rebuilt=$c reconcile=$(cat $LOG/upgrade-reconcile.$try.json) verify=$out"
  if [ $code -eq 0 ] && grep -q 'index schema is not v' $LOG/serve.log && [ "$(cat $KW_DATA/schema)" = 2 ] \
     && echo "$down" | grep -q '"up":false' && [ "$c" = 200 ]; then
    pass upgrade "$msg"
  else
    fail upgrade "$msg"
  fi
}

# rebuildrate (MEM mode; host.sh WRITER_THREADS sets the capped server's
# KW_WRITER_THREADS, run once per value): a full rebuild of an empty index
# through /bulk, as the app's reconcile does it (one walk, one user at a
# time). REBUILD_TENANTS (2,000) users of REBUILD_CHUNKS (800) chunks, the
# average user at 1M users and 800M chunks, written to truth only (no feed
# rows). Prints rows/s and MB/s (packed term bytes) for the projection.
# Pass: no batch refused, then (host.sh) index == truth and the memcap
# check.
t_rebuildrate() {
  local t=${REBUILD_TENANTS:-2000} c=${REBUILD_CHUNKS:-800} r e
  KW_TENANTS=$t KW_CHUNKS=$c KW_THREADS=${THREADS:-8} KW_TRUTH=1 KW_FEED=0 $BIN burst > $LOG/rebuild-seed.json \
    || { fail rebuildrate "seed failed"; return; }
  # The capped server is up on an empty, rebuilding epoch (no feed rows).
  for _ in $(seq 1 600); do $H > /dev/null && break; sleep 1; done
  e=$(OPS_CURL $KW_URL/cursor | sed -nE 's/.*"epoch":"([^"]*)".*/\1/p')
  r=$($BIN reconcile) || { fail rebuildrate "reconcile refused: $r"; return; }
  OPS_CURL -H 'content-type: application/json' -d "{\"epoch\":\"$e\"}" $KW_URL/rebuilt > /dev/null
  up 100 || { fail rebuildrate "not up after /rebuilt: $($H)"; return; }
  pass rebuildrate "writer_threads=${WRITER_THREADS:-1} heap_mb=${WRITER_HEAP_MB:-50} $r"
}
# stop after every test: an early return (FAIL "never up") must not leave
# its server holding the port for the tests after it.
for t in ${@:-tls replay catchup crash panic xid restore}; do "t_$t"; stop; done
echo "integration: $fails failed"
exit $fails
