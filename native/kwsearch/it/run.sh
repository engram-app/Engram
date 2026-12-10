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
#   memprep, mem, memverify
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
fails=0
pass() { echo "PASS $1 $2"; }
fail() { echo "FAIL $1 $2"; fails=$((fails+1)); }
# Every live process whose argv is exactly "$BIN serve" (pure bash: the
# image has no pkill). A zombie has an empty cmdline and is not listed.
serve_pids() {
  local d a
  for d in /proc/[0-9]*; do
    { mapfile -d '' -t a < "$d/cmdline"; } 2>/dev/null || continue
    [ "${#a[@]}" -eq 2 ] && [ "${a[0]}" = "$BIN" ] && [ "${a[1]}" = serve ] && echo "${d#/proc/}"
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
start() { port_free "${FUNCNAME[1]#t_}" || return 1; (env "$@" $BIN serve >> $LOG/serve.log 2>&1 & echo $! > /work/serve.pid); }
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
  got=$(OPS_CURL $KW_URL/cursor \
        | sed -E 's/.*"seq":([0-9]+).*"xid":"([0-9]+)".*/\2 \1/')
  [ "$(printf '%s\n%s\n' "$want" "$got" | sort -n -k1,1 -k2,2 | tail -1)" = "$got" ]
}
wait_drained() { for _ in $(seq 1 ${1:-600}); do drained && return 0; sleep 1; done; return 1; }
reset() { psql_ "TRUNCATE keyword_feed, keyword_deletions, truth_users, truth_vaults, truth_notes, truth_chunks; UPDATE keyword_feed_horizon SET xid = '0', seq = 0"; }

t_tls() {
  reset
  export KW_DATA=/work/kw-tls; rm -rf $KW_DATA
  start KW_FEED_CA_FILE=$S/wrong.crt || return
  sleep 4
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
  psql_ "INSERT INTO keyword_feed_horizon (id, xid, seq) SELECT 1, max(xid), max(seq) FROM keyword_feed
         ON CONFLICT (id) DO UPDATE SET xid = EXCLUDED.xid, seq = EXCLUDED.seq; TRUNCATE keyword_feed"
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
lat() { grep -o "\"$2\": [0-9.]*" "$1" | head -1 | awk '{print $2}'; }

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

# stop after every test: an early return (FAIL "never up") must not leave
# its server holding the port for the tests after it.
for t in ${@:-tls replay catchup crash panic xid restore}; do "t_$t"; stop; done
echo "integration: $fails failed"
exit $fails
