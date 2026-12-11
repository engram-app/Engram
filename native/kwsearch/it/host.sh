#!/bin/bash
# kwsearch integration harness, host side: a throwaway TLS Postgres and a
# Rust container on one throwaway network, then it/run.sh inside the Rust
# container. Everything it creates is named kwit-* or kwmem-* and is removed
# at the end.
#
#   B=<dir holding src/native, target> bash host.sh [tests...]
#       tests: tls replay catchup crash panic xid restore (the default set),
#       or, only when named: bench, soak, pgchaos, fuzz, upgrade (run.sh)
#   B=<dir> MEM=700m [WRITER_THREADS=1 WRITER_HEAP_MB=50] bash host.sh [mem|mixed|bigtenant|rebuildrate]
#       under a prod-like cap: kwsearch serve in its own container
#       (--memory MEM, no swap, MALLOC_ARENA_MAX=2, KW_WRITER_THREADS=1,
#       KW_WRITER_HEAP_MB=50), memory sampled every second, then verify.
#       mem (default): a ~400k-row write burst; mixed: searches during that
#       burst; bigtenant: one 2M-chunk tenant; rebuildrate: a full
#       rebuild through /bulk. Pass: no OOM kill, no restart,
#       anon peak under ANON_MAX_MIB (500), verify PASS, and the test's own.
#
# Postgres keeps its data in $W/pgdata (removed with $W), never in the
# Docker image store. pgchaos asks for Postgres restarts and outages
# through $W/chaos (chaosd below): run.sh has no Docker access.
#
# Needs `target/release/kwsearch` built with the harness subcommands
# (`--features harness` on the release build of `-p kwsearch`).
set -euo pipefail
B=${B:?set B to the build dir}
NET=kwit-net PG=kwit-pg RUN=kwit-run MEMC=kwmem-serve
IMG=rust:1.95-bookworm
W=$B/it-work
RUNSH=/src/native/kwsearch/it/run.sh
cleanup() {
  docker unpause $PG >/dev/null 2>&1 || true
  docker rm -f $PG $RUN $MEMC >/dev/null 2>&1 || true; docker network rm $NET >/dev/null 2>&1 || true
  jobs -p | xargs -r kill 2>/dev/null || true
}
trap cleanup EXIT
cleanup
rm -rf "$W"; mkdir -p "$W/secrets" "$W/pgcerts" "$W/logs" "$W/pgdata" "$W/chaos"
cd "$W/secrets"
# Test CA + server certs for Postgres (kwit-pg) and kwsearch (localhost in
# the run container, kwmem-serve in MEM mode), and a second CA the feed
# must refuse.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=kwit-ca -keyout ca.key -out ca.crt 2>/dev/null
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=wrong-ca -keyout wrong.key -out wrong.crt 2>/dev/null
for h in kwit-pg localhost; do
  openssl req -newkey rsa:2048 -nodes -subj /CN=$h -keyout $h.key -out $h.csr 2>/dev/null
  san="DNS:$h"; [ $h = localhost ] && san="$san,DNS:$MEMC"
  printf "subjectAltName=%s" "$san" > $h.ext
  openssl x509 -req -in $h.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile $h.ext -out $h.crt 2>/dev/null
done
cp kwit-pg.crt kwit-pg.key "$W/pgcerts/"; chown 999:999 "$W/pgcerts/"*; chmod 600 "$W/pgcerts/kwit-pg.key"
head -c 24 /dev/urandom | base64 | tr -d '/+=' > pgpw
head -c 24 /dev/urandom | base64 | tr -d '/+=' > feedpw
{ head -c 48 /dev/urandom | base64 | tr -d '/+='; echo; } > tokenkeys
head -c 48 /dev/urandom | base64 | tr -d '/+=' > metricstoken
docker network create $NET >/dev/null
docker run -d --name $PG --network $NET -e POSTGRES_PASSWORD="$(cat pgpw)" -v "$W/pgcerts:/certs:ro" \
  -v "$W/pgdata:/var/lib/postgresql" \
  postgres:18 -c ssl=on -c ssl_cert_file=/certs/kwit-pg.crt -c ssl_key_file=/certs/kwit-pg.key >/dev/null
until docker exec $PG pg_isready -U postgres >/dev/null 2>&1; do sleep 0.5; done
sleep 1
# The run container idles; each run.sh pass is a `docker exec` into it.
docker run -d --init --name $RUN --network $NET --cpus=8 --memory=12g \
  -v "$B/target:/target" -v "$B/src:/src" -v "$W:/work" -e BIN=/target/release/kwsearch \
  -e KILLS -e SECS -e COLD -e COLD_N -e TENANTS -e THREADS -e OPS -e REPS -e KW_PASSES -e P95_MS \
  -e KW_SYNTH_CHUNKS -e KW_SYNTH_QUERIES -e KW_SYNTH_SEED -e BURST_TENANTS -e BURST_CHUNKS \
  -e MIXED_QPS -e SOAK_H -e SOAK_TENANTS -e SOAK_KILL_MIN -e SOAK_KILL_MAX -e PGCHAOS_S -e RECOVER_S \
  -e BIG_NOTES -e BIG_REPS -e BIG_CHUNKS -e KW_XT_USERS -e BIN_V1 -e REBUILD_TENANTS -e REBUILD_CHUNKS -e WRITER_THREADS -e WRITER_HEAP_MB \
  $( [ -d "$B/cold" ] && mountpoint -q "$B/cold" && echo "-v $B/cold:/cold" ) \
  $IMG sleep infinity >/dev/null

# Host side of pgchaos: run.sh writes "<what> [secs]" to $W/chaos/req and
# waits for $W/chaos/done. Only kwit-pg is ever touched.
chaosd() {
  set +e
  local what secs
  while docker inspect $RUN >/dev/null 2>&1; do
    if [ -s "$W/chaos/req" ]; then
      read -r what secs < "$W/chaos/req"; rm -f "$W/chaos/req"
      case $what in
        restart) docker restart -t 5 $PG >/dev/null
                 until docker exec $PG pg_isready -U postgres >/dev/null 2>&1; do sleep 0.5; done ;;
        netdrop) docker network disconnect $NET $PG; sleep "$secs"; docker network connect $NET $PG ;;
        pause)   docker pause $PG >/dev/null; sleep "$secs"; docker unpause $PG >/dev/null ;;
        *)       echo "chaosd: unknown request $what" >&2 ;;
      esac
      echo "$what $(date +%s)" > "$W/chaos/done"
    fi
    sleep 0.5
  done
}

if [ -z "${MEM:-}" ]; then
  chaosd &
  docker exec $RUN bash $RUNSH "$@"
  exit
fi

# ---- MEM mode ----
fails=0
docker exec $RUN bash $RUNSH memprep || fails=$((fails+1))
docker run -d --name $MEMC --network $NET --memory "$MEM" --memory-swap "$MEM" --restart on-failure \
  -e MALLOC_ARENA_MAX=2 -e KW_WRITER_THREADS=${WRITER_THREADS:-1} -e KW_WRITER_HEAP_MB=${WRITER_HEAP_MB:-50} -e RUST_BACKTRACE=1 \
  -e KW_DATA=/work/kw-mem -e KW_LISTEN=0.0.0.0:7700 \
  -e KW_FEED_URL=postgres://kwsearch_feed@kwit-pg:5432/postgres -e KW_FEED_PASSWORD_FILE=/work/secrets/feedpw \
  -e KW_FEED_CA_FILE=/work/secrets/ca.crt -e KW_TOKEN_KEYS_FILE=/work/secrets/tokenkeys \
  -e KW_METRICS_TOKEN_FILE=/work/secrets/metricstoken \
  -e KW_TLS_CERT=/work/secrets/localhost.crt -e KW_TLS_KEY=/work/secrets/localhost.key \
  -v "$W:/work" -v "$B/target:/target:ro" \
  $IMG /target/release/kwsearch serve >/dev/null
docker events --filter container=$MEMC --filter event=oom --format '{{.Time}} oom' > "$W/logs/oom.events" &
EVENTS=$!

# The container's cgroup memory.stat, read from the host so sampling costs
# the capped container nothing. cgroup v2 names anon/file; v1 rss/cache.
memstat() {
  local id d
  id=$(docker inspect -f '{{.Id}}' $MEMC)
  for d in /sys/fs/cgroup/docker/$id /sys/fs/cgroup/system.slice/docker-$id.scope /sys/fs/cgroup/memory/docker/$id; do
    [ -r "$d/memory.stat" ] && { cat "$d/memory.stat"; return; }
  done
  docker exec $MEMC cat /sys/fs/cgroup/memory.stat 2>/dev/null
}
# Log line: unix_s anon_bytes file_bytes docker_mem_usage
rm -f "$W/mem.stop"
(
  set +e
  while [ ! -e "$W/mem.stop" ]; do
    af=$(memstat | awk '$1=="anon"||$1=="rss"{a=$2} $1=="file"||$1=="cache"{f=$2} END{print a+0, f+0}')
    du=$(timeout 5 docker stats --no-stream --format '{{.MemUsage}}' $MEMC 2>/dev/null | tr -d ' ')
    echo "$(date +%s) $af ${du:-?}"
    sleep 1
  done
) > "$W/logs/mem.log" &
SAMPLER=$!

for t in ${@:-mem}; do
  docker exec -e KW_URL=https://$MEMC:7700 $RUN bash $RUNSH "$t" || fails=$((fails+1))
done
touch "$W/mem.stop"; wait $SAMPLER || true
kill $EVENTS 2>/dev/null || true
read -r oomk restarts < <(docker inspect -f '{{.State.OOMKilled}} {{.RestartCount}}' $MEMC)
docker logs $MEMC > "$W/logs/kwmem-serve.log" 2>&1 || true
docker rm -f $MEMC >/dev/null
ooms=$(grep -c oom "$W/logs/oom.events" || true)
mib() { awk -v c="$1" '{ if ($c + 0 > m) m = $c + 0 } END { printf "%.0f", m / 1048576 }' "$W/logs/mem.log"; }
anon=$(mib 2) file=$(mib 3)
usage=$(awk '{ split($4, u, "/"); print u[1] }' "$W/logs/mem.log" | sort -h | tail -1)
echo "mem cap=$MEM samples=$(wc -l < "$W/logs/mem.log") peak anon=${anon} MiB peak file=${file} MiB peak MemUsage=${usage:-?}" \
     "OOMKilled=$oomk oom_events=$ooms restarts=$restarts (log: $W/logs/mem.log)"
docker exec $RUN bash $RUNSH memverify || fails=$((fails+1))
if [ "$anon" -eq 0 ]; then
  echo "FAIL memcap no anon samples: memory.stat of $MEMC was not readable (see $W/logs/mem.log)"
  fails=$((fails+1))
elif [ "$oomk" = false ] && [ "$ooms" = 0 ] && [ "$restarts" = 0 ] && [ "$anon" -lt "${ANON_MAX_MIB:-500}" ]; then
  echo "PASS memcap anon peak ${anon} MiB < ${ANON_MAX_MIB:-500}, no OOM, no restart"
else
  echo "FAIL memcap anon peak ${anon} MiB (bar ${ANON_MAX_MIB:-500}), OOMKilled=$oomk oom_events=$ooms restarts=$restarts"
  fails=$((fails+1))
fi
echo "mem: $fails failed"
exit $fails
