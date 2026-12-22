#!/usr/bin/env bash
# ci/fingerprint/{store,record,compute}.sh against a fake registry: a recorded
# pass is found, everything else (absent, junk 200, outage, no token, read-only
# token) is a miss and never an error, and the token stays off the command line.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$ROOT"
T=$(mktemp -d); trap 'kill "${SRV:-}" 2>/dev/null || true; rm -rf "$T"' EXIT
cat > "$T/registry.py" <<'PY'
import base64, hashlib, json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse
blobs, tags = {}, {}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, code, body=b"", **h):
        self.send_response(code)
        for k, v in h.items(): self.send_header(k, v)
        self.send_header("Content-Length", str(len(body))); self.end_headers()
        if self.command != "HEAD": self.wfile.write(body)
    def go(self):
        u = urlparse(self.path); q = parse_qs(u.query); auth = self.headers.get("Authorization", "")
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if u.path == "/token":
            tok = base64.b64decode(auth.split()[-1]).decode().split(":", 1)[1]
            return self.out(200, json.dumps({"token": tok + "|" + q["scope"][0].rsplit(":", 1)[1]}).encode()) if tok in ("rw", "ro") else self.out(401)
        tok, _, scope = auth.removeprefix("Bearer ").partition("|")
        write = self.command in ("POST", "PUT")
        if tok not in ("rw", "ro") or (write and (tok != "rw" or "push" not in scope)): return self.out(403)
        kind, name = u.path.rsplit("/", 2)[-2:]
        if "/junk/" in u.path: return self.out(200, b"<html>ok</html>")
        if self.command == "POST": return self.out(202, Location="/v2/o/m/upload/1?state=x")
        if kind == "upload":
            d = "sha256:" + hashlib.sha256(body).hexdigest()
            if q["digest"][0] != d: return self.out(400)
            blobs[d] = body; return self.out(201)
        if kind == "blobs": return self.out(200 if name in blobs else 404)
        if self.command == "PUT":
            m = json.loads(body)
            if any(x["digest"] not in blobs or x["size"] != len(blobs[x["digest"]]) for x in [m["config"], *m["layers"]]): return self.out(400)
            tags[name] = body; return self.out(201)
        return self.out(200, tags[name]) if name in tags else self.out(404, b'{"errors":[]}')
    do_GET = do_PUT = do_POST = do_HEAD = go
s = ThreadingHTTPServer(("127.0.0.1", 0), H); print(s.server_port, flush=True); s.serve_forever()
PY
python3 "$T/registry.py" > "$T/port" & SRV=$!
for _ in $(seq 50); do [ -s "$T/port" ] && break; sleep 0.1; done
HOST="http://127.0.0.1:$(cat "$T/port")"
export MARKER_STORE="$HOST/o/m" MARKER_TOKEN=rw
. ci/fingerprint/store.sh
fail=0
check() { local want=$1 what=$2 got=0; shift 2; "$@" >/dev/null 2>&1 || got=1
  if [ "$got" = "$want" ]; then echo "ok: $what"; else echo "FAIL: $what"; fail=1; fi; }
check 1 "an unrecorded pass is a miss" marker_has lint aaa
check 0 "a pass can be recorded" marker_put lint aaa
check 0 "a recorded pass is a hit" marker_has lint aaa
check 0 "recording it again works" marker_put lint aaa
check 1 "another hash is a miss" marker_has lint bbb
check 1 "another job is a miss" marker_has unit-tests aaa
MARKER_MAX_DAYS=0 check 1 "a pass past its age limit is a miss" marker_has lint aaa
images=$(sed -n 's/^KEEP_DAYS="${KEEP_DAYS:-\([0-9]*\)}"$/\1/p' ci/prune-ci-registry.sh)
check 0 "a pass expires before the image it vouches for" test "$MARKER_MAX_DAYS" -lt "$((images + 1))"
MARKER_TOKEN=ro check 0 "a read-only token reads" marker_has lint aaa
MARKER_TOKEN=ro check 1 "a read-only token cannot record" marker_put lint ccc
MARKER_TOKEN='' check 1 "no token is a miss" marker_has lint aaa
MARKER_STORE="$HOST/o/junk" check 1 "a 200 that is not a manifest is a miss" marker_has lint aaa
MARKER_STORE="http://127.0.0.1:1/o/m" check 1 "a dead registry is a miss" marker_has lint aaa

# The callers: record.sh writes what compute.sh looks up; no write is fatal.
export BEAM_TAG=t PLUGIN_SHA=p
bash ci/fingerprint/record.sh record lint >/dev/null 2>&1   # not a full run: records nothing
GITHUB_OUTPUT="$T/o1" bash ci/fingerprint/compute.sh emit
IS_FULL_RUN=true bash ci/fingerprint/record.sh record lint > "$T/rec"
GITHUB_OUTPUT="$T/o2" bash ci/fingerprint/compute.sh emit
IS_FULL_RUN=true GITHUB_OUTPUT="$T/o3" bash ci/fingerprint/compute.sh emit
check 0 "nothing is skipped before a pass" grep -qx skip-lint=false "$T/o1"
check 0 "record.sh reports it" grep -q "recorded lint" "$T/rec"
check 0 "the recorded job is skipped" grep -qx skip-lint=true "$T/o2"
check 0 "the other jobs still run" test "$(grep -c '^skip-.*=true' "$T/o2")" = 1
check 0 "a full run skips nothing" test "$(grep -c '^skip-.*=true' "$T/o3" || true)" = 0
check 0 "every job gets a hash" test "$(grep -cE '^hash-[a-z0-9-]+=[0-9a-f]{64}$' "$T/o2")" = "$(. ci/fingerprint/compute.sh; job_names | wc -w)"
MARKER_TOKEN=ro IS_FULL_RUN=true check 0 "a refused write does not fail the job" bash ci/fingerprint/record.sh record native

mkdir "$T/bin"; printf '#!/bin/sh\necho "$@" >> %s/argv\nexec %s "$@"\n' "$T" "$(command -v curl)" > "$T/bin/curl"; chmod +x "$T/bin/curl"
PATH="$T/bin:$PATH" MARKER_TOKEN=rw marker_put lint ddd
check 1 "no token on curl's command line" grep -qE 'rw\||ci:rw|Bearer' "$T/argv"
exit "$fail"
