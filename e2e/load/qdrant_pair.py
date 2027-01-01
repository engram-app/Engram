#!/usr/bin/env python3
"""Proof: two small Qdrant servers keep search and writes up while one is down.

Runs in .github/workflows/qdrant-pair.yml, never on a shared dev box. Synthetic
vectors only, no embedding calls. Three containers, each on half a CPU:

  solo        4 GB, the one-server setup
  pair-0/-1   2 GB each, one cluster, two copies of the collection

The collection and the searches come from
test/support/fixtures/qdrant/prod_layout.json, which an ExUnit test compares
with what the app sends. Steps:

  1. load `solo` (CPU cap lifted for the load only)
  2. copy it to the pair: snapshot, upload, second copy; compare the settings
  3. search p50/p95 of `solo` and the pair at the same request rates
  4. stop pair-1 under traffic, start it, check that it catches up
  5. kill -9 pair-0 under traffic, so pair-1 serves what it just caught up on
  6. stop pair-1 once more and ask for collection changes while it is down.
     Failed searches are recorded here, not required to be zero: nobody should
     change a collection then, and this shows what it costs

Not covered: Qdrant Cloud's load balancer. The client here takes the servers in
turn and, like the app, tries once more when a connection is refused or closed.
It is harsher than a load balancer when a server goes (it keeps sending there)
and like one with a readiness check when it returns: nothing until /readyz says
200. The report also says what a server answers before that.
"""

from __future__ import annotations

import argparse
import hashlib
import http.client
import itertools
import json
import math
import os
import random
import re
import subprocess
import tempfile
import threading
import time
import uuid
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
LAYOUT = json.loads(
    (REPO / "test/support/fixtures/qdrant/prod_layout.json").read_text()
)
IMAGE = os.environ.get("CI_QDRANT_IMAGE", "qdrant/qdrant:v1.19.2")
COL = "proof"
CPUS = "0.5"
JSON_TYPE = "application/json"

# The app's budgets (Engram.Vector.Qdrant.req_opts/1).
SEARCH_TIMEOUT, SEARCH_ATTEMPTS = 5, 2
WRITE_TIMEOUT, WRITE_ATTEMPTS = 30, 4

VECTOR = LAYOUT["search"]["using"]
DIMS = LAYOUT["create"]["vectors"][VECTOR]["size"]
BATCH = LAYOUT["reconcile"]["strict_mode_config"]["upsert_max_batchsize"]
CHUNK = 16
TENANTS = 200
TENANT_WEIGHTS = list(itertools.accumulate(1 / rank for rank in range(1, TENANTS + 1)))


def log(message: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {message}", flush=True)


# --- synthetic data ---------------------------------------------------------


def _chunks() -> list[str]:
    rng = random.Random(1)
    return [
        ",".join(f"{rng.gauss(0, 1):.3f}" for _ in range(CHUNK)) for _ in range(4096)
    ]


CHUNKS = _chunks()


def vector_json(rng: random.Random) -> str:
    """A random vector as JSON text, joined from ready pieces: building each
    number would make Python, not Qdrant, the limit of the load."""
    return "[" + ",".join(rng.choices(CHUNKS, k=DIMS // CHUNK)) + "]"


def hex_id(kind: str, n: int) -> str:
    return hashlib.md5(f"{kind}{n}".encode(), usedforsecurity=False).hexdigest()


def pick_tenant(rng: random.Random) -> str:
    """User sizes fall as 1/rank: the largest holds about 17% of the points."""
    return hex_id("u", rng.choices(range(TENANTS), cum_weights=TENANT_WEIGHTS)[0])


def point_id(n: int) -> str:
    return str(uuid.UUID(hex_id("p", n)))


def points_body(start: int, count: int) -> str:
    """Upsert body for points start..start+count, eight to a note."""
    rng = random.Random(start)
    points = []
    for note, group in itertools.groupby(
        range(start, start + count), key=lambda n: n // 8
    ):
        user = pick_tenant(random.Random(note))
        payload = json.dumps(
            {"u": user, "v": hex_id("v" + user, 0), "n": hex_id("n", note)}
        )
        points += [
            f'{{"id":"{point_id(n)}","vector":{{"{VECTOR}":{vector_json(rng)}}},"payload":{payload}}}'
            for n in group
        ]
    return '{"points":[' + ",".join(points) + "]}"


def search_body(rng: random.Random) -> str:
    search = json.loads(json.dumps(LAYOUT["search"]))
    search["filter"]["must"][0]["match"]["value"] = pick_tenant(rng)
    return json.dumps(search).replace('"query": []', '"query": ' + vector_json(rng))


def percentile(values: list[float], q: float) -> float:
    """Nearest-rank percentile."""
    ordered = sorted(values)
    return (
        ordered[max(0, math.ceil(len(ordered) * q / 100) - 1)] if ordered else math.nan
    )


def tally(answers) -> str:
    """Every kind of answer with its count. Timings differ per answer, so they go."""
    kinds = Counter()
    for answer, times in Counter(answers).items():
        kinds[re.sub(r"'time': [\d.e-]+", "", answer)[:160]] += times
    parts = [f"{times}x {kind}" for kind, times in kinds.most_common()]
    return "; ".join(parts) or "none"


# --- HTTP -------------------------------------------------------------------


class Node:
    """One server. Keeps a connection per thread, as the app's pool does."""

    def __init__(self, name: str, port: int):
        self.name, self.port = name, port
        self.label = name.split("-", 3)[-1]  # "pair-1" of "qdrant-pair-<run>-pair-1"
        self.starting = False  # started again, /readyz not 200 yet
        self._local = threading.local()

    def call(self, method: str, path: str, body: object = None, timeout: float = 60):
        """(status, parsed JSON). Raises OSError when there is no answer."""
        text = body if isinstance(body, (str, type(None))) else json.dumps(body)
        conn = getattr(self._local, "conn", None)
        # The server closes a connection that was idle for 5 s.
        idle = time.monotonic() - getattr(self._local, "used", 0)
        if conn is None or conn.port != self.port or idle > 3:
            conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
            self._local.conn = conn
        conn.timeout = timeout
        if conn.sock:
            conn.sock.settimeout(timeout)
        try:
            conn.request(method, path, text, {"content-type": JSON_TYPE})
            response = conn.getresponse()
            raw = response.read()
            self._local.used = time.monotonic()
        except (OSError, http.client.HTTPException) as error:
            conn.close()
            self._local.conn = None
            if isinstance(error, OSError):
                raise
            raise ConnectionError(repr(error)) from error
        is_json = (response.getheader("content-type") or "").startswith(JSON_TYPE)
        return response.status, json.loads(raw) if is_json else raw.decode()

    def ok(self, method: str, path: str, body: object = None, timeout: float = 60):
        status, answer = self.call(method, path, body, timeout)
        if status != 200:
            raise RuntimeError(
                f"{self.name} {method} {path}: {status} {str(answer)[:400]}"
            )
        return answer["result"] if isinstance(answer, dict) else answer


class Client:
    """The servers in turn, with the app's retry rules."""

    def __init__(self, nodes: list[Node]):
        self.nodes = nodes
        self._turn = itertools.count()

    def _servers(self):
        """One request's servers, attempt by attempt. Its own sequence: on a
        counter shared with other threads, their requests can take every turn of
        the running server and leave each retry to the one that is down."""
        for turn in itertools.count(next(self._turn)):
            ready = [node for node in self.nodes if not node.starting]
            yield ready[turn % len(ready)]

    def search(self, body: str) -> str | None:
        """None, or why the search failed."""
        path = f"/collections/{COL}/points/query?timeout={SEARCH_TIMEOUT - 1}"
        servers = self._servers()
        for _ in range(SEARCH_ATTEMPTS):
            node = next(servers)
            try:
                status, answer = node.call("POST", path, body, SEARCH_TIMEOUT)
            except ConnectionError as error:
                failure = f"{node.label}: {error!r}"
                continue
            except OSError as error:
                return f"{node.label}: {error!r}"
            if status == 200:
                return None
            return f"{node.label}: {status} {str(answer)[:200]}"
        return failure

    def write(
        self, method: str, path: str, body: str, pause: float = 1
    ) -> tuple[str | None, int]:
        """(None or why it failed, attempts), waited for like the app's writes."""
        failure = None
        servers = self._servers()
        for attempt in range(1, WRITE_ATTEMPTS + 1):
            try:
                status, answer = next(servers).call(method, path, body, WRITE_TIMEOUT)
                if status == 200:
                    return None, attempt
                failure = f"{status} {str(answer)[:200]}"
                if status < 500:
                    return failure, attempt
            except OSError as error:
                failure = repr(error)
            if attempt < WRITE_ATTEMPTS:
                time.sleep(pause * 2 ** (attempt - 1))
        return failure, WRITE_ATTEMPTS


# --- containers -------------------------------------------------------------


def sh(*args: str, check: bool = True) -> str:
    done = subprocess.run(args, capture_output=True, text=True)
    if check and done.returncode:
        raise RuntimeError(f"{' '.join(args)}: {done.stderr.strip()}")
    return done.stdout.strip()


def wait_for(what: str, ready, timeout: float, every: float = 0.5) -> float:
    """Seconds until `ready()` is true. An error counts as false."""
    began, last = time.monotonic(), None
    while True:
        try:
            if ready():
                return time.monotonic() - began
        except (OSError, RuntimeError) as error:
            last = error
        if time.monotonic() - began > timeout:
            raise RuntimeError(
                f"timed out after {timeout:.0f} s: {what} (last error: {last!r})"
            )
        time.sleep(every)


class Stack:
    def __init__(self):
        self.prefix = f"qdrant-pair-{os.environ.get('GITHUB_RUN_ID', os.getpid())}"
        self.names: list[str] = []
        self.halts: list[threading.Event] = []
        sh(str(REPO / "ci/bin/ci-docker"), "network", "create", self.prefix)

    def start(self, short: str, memory: str, join: str | None = None) -> Node:
        name = f"{self.prefix}-{short}"
        self.names.append(name)
        command = ["./qdrant", "--uri", f"http://{name}:6335"]
        if join:
            command += ["--bootstrap", f"http://{self.prefix}-{join}:6335"]
        sh(
            str(REPO / "ci/bin/ci-docker-run-retry"), "-d", "--name", name,
            "--network", self.prefix, "-p", "127.0.0.1:0:6333",
            "--memory", memory, "--memory-swap", memory, "--cpus", CPUS,
            "-e", "QDRANT__CLUSTER__ENABLED=true", "-e", "QDRANT__TELEMETRY_DISABLED=true",
            IMAGE, *command,
        )  # fmt: skip
        node = Node(name, 0)
        self.wait_ready(node)
        return node

    def wait_ready(self, node: Node, ready=None) -> float:
        # A restart publishes another host port.
        node.port = int(sh("docker", "port", node.name, "6333/tcp").split(":")[-1])
        return wait_for(
            f"{node.name} ready",
            ready or (lambda: node.call("GET", "/readyz", timeout=3)[0] == 200),
            240,
        )

    def restart(self, node: Node) -> tuple[float, Counter]:
        """Seconds until ready, and what it answered to searches before that."""
        node.starting = True
        for attempt in range(5):
            try:
                sh("docker", "start", node.name)
                break
            except RuntimeError:
                if attempt == 4:
                    raise
                time.sleep(1)
        early, direct = Counter(), Client([Node(node.name, 0)])
        body = search_body(random.Random(5))

        def ready() -> bool:
            if node.call("GET", "/readyz", timeout=3)[0] == 200:
                return True
            direct.nodes[0].port = node.port
            early[direct.search(body) or "200"] += 1
            return False

        took = self.wait_ready(node, ready)
        node.starting = False
        return took, early

    def cpus(self, node: Node, cpus: str) -> None:
        sh("docker", "update", "--cpus", cpus, node.name)

    def caps(self, node: Node) -> dict:
        """What the kernel enforces: rootless Docker drops a cap it cannot set."""
        cpu, memory = sh(
            "docker",
            "exec",
            node.name,
            "cat",
            "/sys/fs/cgroup/cpu.max",
            "/sys/fs/cgroup/memory.max",
        ).splitlines()
        quota, period = cpu.split()
        return {
            "cpus": None if quota == "max" else int(quota) / int(period),
            "memory_mib": None if memory == "max" else int(memory) // 2**20,
        }

    def remove(self) -> None:
        for halt in self.halts:  # traffic still running after a failed step
            halt.set()
        for name in self.names:
            print(f"--- last log lines of {name}")
            print(sh("docker", "logs", "--tail", "15", name, check=False))
            sh("docker", "rm", "-f", "-v", name, check=False)
        sh("docker", "network", "rm", self.prefix, check=False)


# --- the report -------------------------------------------------------------


class Report:
    def __init__(self):
        self.checks: list[tuple[bool, str, str]] = []
        self.facts: list[tuple[str, str]] = []
        self.latency: list[dict] = []

    def check(self, passed: bool, name: str, detail: object = "") -> None:
        self.checks.append((bool(passed), name, str(detail)))
        log(f"{'PASS' if passed else 'FAIL'} {name} ({detail})")

    def fact(self, name: str, value: object) -> None:
        self.facts.append((name, str(value)))
        log(f"{name}: {value}")

    def failed(self) -> bool:
        return not self.checks or not all(passed for passed, _, _ in self.checks)

    def markdown(self) -> str:
        def cell(text: str) -> str:
            return text.replace("|", "\\|").replace("\n", " ")

        lines = [
            "# Two Qdrant servers, one of them down",
            "",
            "| Check | Result | Detail |",
            "|---|---|---|",
        ]
        lines += [
            f"| {cell(n)} | {'pass' if p else '**FAIL**'} | {cell(d)} |"
            for p, n, d in self.checks
        ]
        lines += [
            "",
            "| Setup | Searches/s | Searches | p50 ms | p95 ms | Failed |",
            "|---|---|---|---|---|---|",
        ]
        lines += [
            f"| {r['setup']} | {r['rate']} | {r['count']} | {r['p50']:.0f} | {r['p95']:.0f} | {r['failed']} |"
            for r in self.latency
        ]
        lines += ["", "| Measured | Value |", "|---|---|"]
        lines += [f"| {cell(n)} | {cell(v)} |" for n, v in self.facts]
        return "\n".join(lines) + "\n"


# --- steps ------------------------------------------------------------------


def create(node: Node, name: str, **extra) -> None:
    """The collection as the app makes it: create, payload indexes, reconcile."""
    node.ok("PUT", f"/collections/{name}", {**LAYOUT["create"], **extra})
    for field, schema in LAYOUT["indexes"].items():
        node.ok(
            "PUT",
            f"/collections/{name}/index?wait=true",
            {"field_name": field, "field_schema": schema},
        )
    node.ok("PATCH", f"/collections/{name}", LAYOUT["reconcile"])


def load(node: Node, points: int, minutes: float) -> int:
    deadline = time.monotonic() + minutes * 60
    starts = itertools.count(0, BATCH)
    loaded = [0]
    lock = threading.Lock()

    def worker() -> None:
        while time.monotonic() < deadline:
            with lock:
                start = next(starts)
            if start >= points:
                return
            count = min(BATCH, points - start)
            path = f"/collections/{COL}/points?wait=true"
            node.ok("PUT", path, points_body(start, count), timeout=120)
            with lock:
                loaded[0] += count
                if loaded[0] // 100_000 != (loaded[0] - count) // 100_000:
                    log(f"loaded {loaded[0]}")

    with ThreadPoolExecutor(6) as pool:
        for future in [pool.submit(worker) for _ in range(6)]:
            future.result()
    return loaded[0]


def settled(node: Node, name: str = COL) -> bool:
    info = node.ok("GET", f"/collections/{name}")
    return info["status"] == "green" and info["optimizer_status"] == "ok"


def count(node: Node, name: str = COL) -> int:
    return node.ok("POST", f"/collections/{name}/points/count", {"exact": True}, 120)[
        "count"
    ]


def replicas(node: Node, name: str = COL) -> list[tuple[int, int, str]]:
    """(shard, server, state) of every copy, as `node` sees them."""
    view = node.ok("GET", f"/collections/{name}/cluster")
    return sorted(
        [(s["shard_id"], view["peer_id"], s["state"]) for s in view["local_shards"]]
        + [(s["shard_id"], s["peer_id"], s["state"]) for s in view["remote_shards"]]
    )


def two_active(nodes: list[Node], name: str = COL) -> bool:
    """Every server sees two active copies of every shard."""
    for node in nodes:
        seen = replicas(node, name)
        shards = {shard for shard, _, _ in seen}
        if len(seen) != 2 * len(shards) or any(
            state != "Active" for _, _, state in seen
        ):
            return False
    return True


def settings(node: Node) -> dict:
    """What a copy must keep. The number of copies is the one thing it changes."""
    info = node.ok("GET", f"/collections/{COL}")
    config = json.loads(json.dumps(info["config"]))
    config["params"].pop("replication_factor", None)
    indexes = {
        field: {k: v for k, v in s.items() if k != "points"}
        for field, s in info["payload_schema"].items()
    }
    return {"config": config, "indexes": indexes}


def restore(solo: Node, first: Node, report: Report) -> None:
    """Copy the collection by snapshot. Done while `first` is alone: the restore
    makes the collection with one copy, on a server the cluster picks, and a
    snapshot sent to another one than that would leave it empty."""
    began = time.monotonic()
    name = solo.ok("POST", f"/collections/{COL}/snapshots?wait=true", timeout=600)[
        "name"
    ]
    with tempfile.TemporaryDirectory() as tmp:
        file = Path(tmp) / "proof.snapshot"
        base = f"http://127.0.0.1:{solo.port}/collections/{COL}/snapshots/{name}"
        sh("curl", "-fsS", "-o", str(file), base)
        report.fact("Snapshot size", f"{file.stat().st_size / 2**20:.0f} MiB")
        target = f"http://127.0.0.1:{first.port}/collections/{COL}/snapshots/upload"
        sh(
            "curl",
            "-fsS",
            "-X",
            "POST",
            "-F",
            f"snapshot=@{file}",
            f"{target}?priority=snapshot&wait=true",
        )
    solo.ok("DELETE", f"/collections/{COL}/snapshots/{name}?wait=true")
    report.fact("Snapshot, copy and restore", f"{time.monotonic() - began:.0f} s")


def second_copy(solo: Node, pair: list[Node], report: Report) -> None:
    # Qdrant Cloud makes the second copy from the PATCH alone. The open source
    # server only records the number, so the copy is asked for here.
    pair[0].ok("PATCH", f"/collections/{COL}", {"params": {"replication_factor": 2}})
    peers = {node.name: node.ok("GET", "/cluster")["peer_id"] for node in pair}
    began = time.monotonic()
    for shard, source, _ in replicas(pair[0]):
        target = next(peer for peer in peers.values() if peer != source)
        move = {
            "shard_id": shard,
            "from_peer_id": source,
            "to_peer_id": target,
            "method": "snapshot",
        }
        pair[0].ok("POST", f"/collections/{COL}/cluster", {"replicate_shard": move})
    wait_for("second copy active", lambda: two_active(pair), 600, 1)
    report.fact("Second copy made in", f"{time.monotonic() - began:.0f} s")

    want = settings(solo)
    for node in pair:
        got = settings(node)
        same = got == want
        report.check(
            same,
            f"Settings and indexes survive the copy on {node.label}",
            "identical" if same else got,
        )
    counts = [count(solo), *(count(node) for node in pair)]
    report.check(
        len(set(counts)) == 1, "Every server holds the same number of points", counts
    )


def new_collection(pair: list[Node], report: Report) -> None:
    """QDRANT_REPLICATION_FACTOR=2 on the app's own create body."""
    create(pair[0], "fresh", replication_factor=2)
    wait_for("fresh collection active", lambda: two_active(pair, "fresh"), 60)
    report.check(
        True,
        "A new collection with replication_factor 2 has two copies",
        replicas(pair[0], "fresh"),
    )
    pair[0].ok("DELETE", "/collections/fresh")


def paced(
    client: Client, rate: float, seconds: float, stop: threading.Event | None = None
) -> dict:
    """Searches at a fixed rate, timed from when each was due, so a server that
    falls behind shows its queue."""
    rng = random.Random(7)
    due, times, failures, failed_at = time.monotonic(), [], [], []
    end = due + seconds

    def one(at: float, body: str) -> None:
        failure = client.search(body)
        times.append((time.monotonic() - at) * 1000)
        if failure:
            failures.append(failure)
            failed_at.append(time.monotonic())

    with ThreadPoolExecutor(32) as pool:
        while due < end and not (stop and stop.is_set()):
            body = search_body(rng)
            time.sleep(max(0.0, due - time.monotonic()))
            pool.submit(one, due, body)
            due += 1 / rate
    return {"times": times, "failures": failures, "failed_at": failed_at}


def latency(
    setups: dict[str, Client], rates: list[float], seconds: float, report: Report
) -> None:
    for client in setups.values():
        paced(client, 4, 15)  # warm the page cache
    for rate in rates:
        runs = {name: {"times": [], "failures": [], "failed_at": []} for name in setups}
        # There and back, so a neighbour job's load does not hit one setup only.
        for name in [*setups, *reversed(setups)]:
            run = paced(setups[name], rate, seconds / 2)
            for key in run:
                runs[name][key] += run[key]
        for name, run in runs.items():
            row = {
                "setup": name, "rate": rate, "count": len(run["times"]),
                "p50": percentile(run["times"], 50), "p95": percentile(run["times"], 95),
                "failed": len(run["failures"]),
            }  # fmt: skip
            report.latency.append(row)
            log(f"latency {row}")


class Writer(threading.Thread):
    """Small waited upserts, and one delete for every ten, until stopped."""

    def __init__(self, client: Client, first: int):
        super().__init__(daemon=True)
        self.client, self.first, self.halt = client, first, threading.Event()
        self.written: set[str] = set()
        self.deleted: set[str] = set()
        self.failures: list[str] = []
        self.slowest, self.retried, self.acked = 0.0, 0, 0

    def _send(self, method: str, path: str, body: str) -> bool:
        began = time.monotonic()
        failure, attempts = self.client.write(
            method, f"/collections/{COL}{path}?wait=true&timeout=25", body
        )
        self.slowest = max(self.slowest, time.monotonic() - began)
        self.retried += attempts > 1
        if failure:
            self.failures.append(failure)
        return failure is None

    def run(self) -> None:
        for turn in itertools.count():
            if self.halt.is_set():
                return
            start = self.first + turn * 8
            ids = [point_id(n) for n in range(start, start + 8)]
            if self._send("PUT", "/points", points_body(start, 8)):
                self.written.update(ids)
                self.acked += 1
                if turn % 10 == 0 and self._send(
                    "POST", "/points/delete", json.dumps({"points": ids[:1]})
                ):
                    self.written.discard(ids[0])
                    self.deleted.add(ids[0])
            self.halt.wait(0.5)


def cluster_changes(node: Node, report: Report) -> None:
    """What needs a majority. Recorded, not required: with two servers, one
    down is no majority, and the plan says so."""
    changes = {
        "create a collection": ("PUT", "/collections/during_outage", LAYOUT["create"]),
        "create the collection that exists (the app does at boot)": ("PUT", f"/collections/{COL}", LAYOUT["create"]),
        "add a payload index": (
            "PUT", f"/collections/{COL}/index", {"field_name": "outage", "field_schema": "keyword"},
        ),
        "change a setting": ("PATCH", f"/collections/{COL}", LAYOUT["reconcile"]),
    }  # fmt: skip
    for name, (method, path, body) in changes.items():
        began = time.monotonic()
        try:
            status, answer = node.call(method, f"{path}?timeout=5", body, 40)
            said = answer.get("status") if isinstance(answer, dict) else answer
        except OSError as error:
            status, said = "no answer", repr(error)
        report.fact(
            f"One server down, {name}",
            f"{status} after {time.monotonic() - began:.0f} s: {str(said)[:160]}",
        )


def held(node: Node, ids: set[str]) -> set[str]:
    """Which of `ids` a server has. It answers from its own copy while that is active."""
    ordered, found = sorted(ids), set()
    for at in range(0, len(ordered), BATCH):
        body = {"ids": ordered[at : at + BATCH], "with_payload": False}
        found |= {p["id"] for p in node.ok("POST", f"/collections/{COL}/points", body)}
    return found


def outage(
    stack: Stack,
    pair: list[Node],
    down: Node,
    how: str,
    first: int,
    seconds: float,
    report: Report,
    changes: bool = False,
) -> None:
    """`how`: `stop` is an update's restart, `kill` a crash. `changes`: also ask
    for collection changes while it is down."""
    label = f"{how} {down.label}{' with changes' if changes else ''}"
    other = next(node for node in pair if node is not down)
    client = Client(pair)
    stop = threading.Event()
    searches: dict = {}
    searcher = threading.Thread(
        target=lambda: searches.update(paced(client, 4, 3600, stop)), daemon=True
    )
    writers = [Writer(client, first + n * 1_000_000) for n in range(2)]
    stack.halts += [stop, *(writer.halt for writer in writers)]
    for thread in [searcher, *writers]:
        thread.start()
    time.sleep(5)
    log(f"{label} under traffic")
    sh("docker", how, down.name)
    went_down = time.monotonic()
    acked = sum(w.acked for w in writers)
    time.sleep(seconds)
    acked_down = sum(w.acked for w in writers) - acked

    report.check(
        other.call("GET", f"/collections/{COL}")[0] == 200,
        f"{label}: the collection still reads back",
    )
    if changes:
        cluster_changes(other, report)
    down_for = time.monotonic() - went_down
    ready, early = stack.restart(down)
    report.fact(
        f"{label}: searches sent to it before it said ready",
        f"ready after {ready:.0f} s; {tally(early)}",
    )
    # Right after its start the cluster can still list the returned copy as
    # active though it misses writes, so wait for the points themselves too.
    missed = set().union(*(set(w.written) for w in writers))

    def caught() -> bool:
        gone = set().union(*(set(w.deleted) for w in writers))
        return missed - held(down, missed) <= gone and two_active(pair)

    caught_up = ready + wait_for(f"{label}: caught up", caught, 300)
    time.sleep(12)
    stop.set()
    for writer in writers:
        writer.halt.set()
    for thread in [searcher, *writers]:
        thread.join(200)

    report.fact(
        f"{label}: down for",
        f"{down_for:.0f} s, caught up {caught_up:.0f} s after its start",
    )
    failures = searches["failures"]
    said = (
        f"{len(searches['times'])} searches, {len(failures)} failed {tally(failures)}, "
        f"p95 {percentile(searches['times'], 95):.0f} ms, slowest {max(searches['times']):.0f} ms"
    )
    if changes:
        report.fact(f"{label}: searches", said)
    else:
        ok = bool(searches["times"]) and not failures
        report.check(ok, f"{label}: no search failed", said)
    if failures:
        first_at, last_at = min(searches["failed_at"]), max(searches["failed_at"])
        report.fact(
            f"{label}: failed searches, seconds after it went down",
            f"{first_at - went_down:.0f} to {last_at - went_down:.0f}; "
            f"started again at {down_for:.0f}, ready at {down_for + ready:.0f}",
        )
    write_failures = [failure for writer in writers for failure in writer.failures]
    report.check(
        acked_down > 0 and not write_failures, f"{label}: no write lost",
        f"{acked_down} batches while down, {sum(w.retried for w in writers)} needed a retry, "
        f"slowest {max(w.slowest for w in writers):.0f} s, {len(write_failures)} failed {tally(write_failures)}",
    )  # fmt: skip

    written = set().union(*(w.written for w in writers))
    deleted = set().union(*(w.deleted for w in writers))
    found = held(down, written | deleted)
    report.check(
        found == written, f"{label}: it caught up on every write and delete",
        f"{len(written)} written, {len(written - found)} missing, {len(found & deleted)} deleted ones back",
    )  # fmt: skip
    counts = [count(node) for node in pair]
    report.check(
        len(set(counts)) == 1, f"{label}: both servers count the same points", counts
    )


def late_changes(node: Node, report: Report) -> None:
    """A change refused for lack of a majority can still be applied later."""
    names = {c["name"] for c in node.ok("GET", "/collections")["collections"]}
    indexes = node.ok("GET", f"/collections/{COL}")["payload_schema"]
    report.fact(
        "Changes refused during the outage, found applied after it",
        f"collection: {'during_outage' in names}, index: {'outage' in indexes}",
    )
    node.call("DELETE", "/collections/during_outage")
    node.call("DELETE", f"/collections/{COL}/index/outage?wait=true")


def memory(node: Node) -> str:
    for line in node.ok("GET", "/metrics").splitlines():
        if line.startswith("memory_resident_bytes"):
            return f"{float(line.split()[-1]) / 2**20:.0f} MiB"
    return "unknown"


def run(args: argparse.Namespace, report: Report) -> None:
    stack = Stack()
    try:
        solo = stack.start("solo", "4g")
        report.fact("Image", IMAGE)
        stack.cpus(solo, args.load_cpus)
        create(solo, COL)
        # More threads for the load only. Neither setting changes what is built.
        threads = {
            "optimizers_config": {"max_optimization_threads": 3},
            "hnsw_config": {"max_indexing_threads": 3},
        }
        solo.ok("PATCH", f"/collections/{COL}", threads)
        began = time.monotonic()
        loaded = load(solo, args.points, args.load_minutes)
        report.fact(
            "Points",
            f"{loaded} of {args.points} asked, loaded in {time.monotonic() - began:.0f} s",
        )
        report.check(
            loaded >= min(args.points, 100_000), "Enough points to measure", loaded
        )
        time.sleep(5)
        wait_for("indexing done", lambda: settled(solo), args.index_minutes * 60, 2)
        solo.ok(
            "PATCH",
            f"/collections/{COL}",
            {
                **LAYOUT["reconcile"],
                "optimizers_config": LAYOUT["create"]["optimizers_config"],
            },
        )
        time.sleep(2)
        wait_for("settings restored", lambda: settled(solo), 300, 2)
        report.fact("Loaded and indexed after", f"{time.monotonic() - began:.0f} s")
        report.fact("Segments", solo.ok("GET", f"/collections/{COL}")["segments_count"])

        pair = [stack.start("pair-0", "2g")]
        stack.cpus(pair[0], args.load_cpus)
        restore(solo, pair[0], report)
        pair.append(stack.start("pair-1", "2g", join="pair-0"))
        stack.cpus(pair[1], args.load_cpus)
        wait_for(
            "two voters",
            lambda: all(len(n.ok("GET", "/cluster")["peers"]) == 2 for n in pair),
            60,
        )
        second_copy(solo, pair, report)
        new_collection(pair, report)
        wait_for("pair settled", lambda: all(settled(n) for n in pair), 600, 2)

        for node, mib in [(solo, 4096), *((n, 2048) for n in pair)]:
            stack.cpus(node, CPUS)
            caps = stack.caps(node)
            want = {"cpus": float(CPUS), "memory_mib": mib}
            report.check(caps == want, f"{node.label} runs under its limits", caps)
        latency(
            {"one 4 GB server": Client([solo]), "two 2 GB servers": Client(pair)},
            args.rates,
            args.seconds,
            report,
        )
        for node in [solo, *pair]:
            report.fact(f"Memory of {node.label}", memory(node))
        sh("docker", "stop", solo.name)

        # Ids far above the loaded ones, apart per outage.
        outage(stack, pair, pair[1], "stop", 10_000_000, args.outage_seconds, report)
        outage(stack, pair, pair[0], "kill", 20_000_000, args.outage_seconds, report)
        outage(
            stack, pair, pair[1], "stop", 30_000_000, args.outage_seconds, report, True
        )
        late_changes(pair[0], report)
        for node in pair:
            killed = sh("docker", "inspect", "-f", "{{.State.OOMKilled}}", node.name)
            report.check(killed == "false", f"{node.label} never ran out of memory")
    finally:
        stack.remove()


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--points", type=int, default=1_550_000)
    parser.add_argument(
        "--load-minutes",
        type=float,
        default=14,
        help="stop loading after this, with fewer points",
    )
    parser.add_argument("--index-minutes", type=float, default=8)
    parser.add_argument(
        "--load-cpus", default="3", help="CPU limit while loading and copying"
    )
    parser.add_argument(
        "--rates", type=float, nargs="+", default=[2, 8], help="searches per second"
    )
    parser.add_argument("--seconds", type=float, default=80, help="per setup and rate")
    parser.add_argument(
        "--outage-seconds",
        type=float,
        default=75,
        help="over the 30 s a first write can wait",
    )
    parser.add_argument("--out", type=Path, default=Path("qdrant-pair.md"))
    args = parser.parse_args()

    report = Report()
    try:
        run(args, report)
    except Exception as error:  # the report so far is the evidence
        report.check(False, "The run finished", repr(error))
    args.out.write_text(report.markdown())
    print(report.markdown())
    return 1 if report.failed() else 0


if __name__ == "__main__":
    raise SystemExit(main())
