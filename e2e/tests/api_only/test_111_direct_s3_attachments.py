"""Test 111: direct-to-S3 client-sealed attachments, end to end (Engram #2896,
#2952; spec docs/superpowers/specs/2026-12-09-direct-s3-attachments.md).

A real client path with no backend crypto: `helpers/direct_s3.py` seals
format v2 with `cryptography` (pinned to the engram_core golden vectors by
e2e/unit/test_direct_s3_golden.py), PUTs the parts straight to storage with
the presigned URLs, and opens what it downloads.

  a. a 20 MiB file (3 parts) uploads, completes and passes the read-back
     (`VerifyAttachment`);
  b. download-targets -> presigned GET -> open -> SHA-256 equals the source,
     and a Range GET of one whole segment opens alone;
  c. after an overwrite, the first version's pinned URL still returns the
     old bytes (needs a versioned store);
  d. a presigned URL past 10 minutes is refused, also one signed for an hour
     (the bucket's `s3:signatureAge` deny), and plain HTTP is refused (the
     `aws:SecureTransport` deny): real S3 bucket policy, staging only;
  e. tenant B gets 404 for tenant A's ids on download-targets, complete and
     part-urls, cannot name A's vault, and a forged or unsigned object URL
     is refused;
  f. an abandoned session is swept: the row is gone and storage answers
     NoSuchUpload for its remaining part URL.

Targets. CI (default): the e2e stack on MinIO; the flag is turned on for this
module with a DB override (no flags source in CI) and cleared after. Staging:
`ENGRAM_E2E_TARGET=staging`, run with `--noconftest` (the suite conftest
provisions CI users), see `e2e/scripts/direct_s3_staging.sh`. Staging-only
items are skipped in CI with a `STAGING-ONLY` reason that `-ra` prints in the
summary: a skip there is "not proven in CI", never a pass.

Presigned URLs and file keys never reach a log or an assertion message
(`direct_s3.brief/1`, `redact/1`).
"""

from __future__ import annotations

import base64
import hashlib
import os
import re
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import parse_qs, urlsplit, urlunsplit

import pytest

from helpers import direct_s3 as d
from helpers.backend_rpc import backend_rpc
from helpers.billing import set_limit

STAGING = os.environ.get("ENGRAM_E2E_TARGET") == "staging"
API_URL = os.environ.get("ENGRAM_API_URL") or "http://localhost:8100/api"
MIB = 1024 * 1024


def staging_only(why: str):
    return pytest.mark.skipif(
        not STAGING, reason=f"STAGING-ONLY, not proven in CI: {why}"
    )


def rpc(expr: str, timeout: int = 60) -> str:
    """Evaluate `expr` on the backend; returns what it printed after RESULT=."""
    out = backend_rpc(f'IO.puts("RESULT=" <> inspect({expr}))', timeout=timeout)
    m = re.search(r"^RESULT=(.*)$", out, re.M)
    assert m, "rpc printed no RESULT line"
    return m.group(1)


def _cross_tenant_sql(sql: str, uuid_arg: str) -> str:
    return (
        "Engram.Repo.cross_tenant(fn -> "
        f'Ecto.Adapters.SQL.query!(Engram.Repo.maintenance(), "{sql}", '
        f'[Ecto.UUID.dump!("{uuid_arg}")]).rows end)'
    )


def _row(sql: str, id_: str) -> str:
    return rpc(_cross_tenant_sql(sql, id_))


MAX_FILE_BYTES = 64 * MIB


# ── Fixtures ─────────────────────────────────────────────────────────────


@pytest.fixture(scope="module")
def staging_guard():
    if STAGING:
        from load.guards import check_target

        check_target(API_URL, allow_any_host=False)  # refuses anything but staging


@pytest.fixture(scope="module")
def direct_on(staging_guard):
    if STAGING:
        # Staging reads the reviewed flags file (engram-infra
        # main/envs/staging-fastraid/service_flags.json); never flip it here.
        if rpc("Engram.Attachments.Direct.enabled?()") != "true":
            pytest.skip(
                "direct_attachments is off on staging: merge the engram-infra flag PR first"
            )
        yield
        return
    assert rpc("Engram.ServiceConfig.override(:direct_attachments, true)") == ":ok"
    try:
        deadline = time.monotonic() + 30
        while rpc("Engram.Attachments.Direct.enabled?()") != "true":
            assert time.monotonic() < deadline, (
                "direct_attachments override never read true"
            )
            time.sleep(1)
        yield
    finally:
        rpc("Engram.ServiceConfig.clear(:direct_attachments)")


@pytest.fixture(scope="module")
def run_dir():
    ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    root = "zz-validation" if STAGING else "E2E"
    return f"{root}/direct-s3-{ts}-{uuid.uuid4().hex[:6]}"


@pytest.fixture(scope="module")
def tenant_a(request, direct_on, run_dir):
    if STAGING:
        key_file = Path(
            os.environ.get("STAGING_API_KEY_FILE", "~/.config/engram/staging-api-key")
        ).expanduser()
        vault = os.environ.get(
            "STAGING_VAULT_ID", "81eedf6f-3ce0-402b-8833-c3c8aab3967f"
        )
        client = d.DirectClient(API_URL, key_file.read_text().strip(), vault)
    else:
        email = request.getfixturevalue("sync_user")[0]
        client = d.DirectClient(API_URL, request.getfixturevalue("sync_user")[2])
        # The CI plan caps a file below 20 MiB (402 file_too_large); lift it for
        # this user only while this module runs (test_26 asserts the cap).
        set_limit(email, "max_file_bytes", MAX_FILE_BYTES)
    written: list[str] = []
    client.written = written
    try:
        yield client
    finally:
        if not STAGING:
            set_limit(email, "max_file_bytes", None)
    # Clean up the run folder only (a real account on staging).
    failed = [
        p
        for p in written
        if client.delete_attachment(p).status_code not in (200, 204, 404)
    ]
    assert not failed, f"cleanup left attachments under {run_dir}: {failed}"


@pytest.fixture(scope="module")
def tenant_b(request, direct_on, run_dir):
    if not STAGING:
        yield d.DirectClient(API_URL, request.getfixturevalue("isolation_user")[2])
        return
    # A throwaway staging user minted in the container (no Clerk sign-in
    # needed for an API key), hard-deleted after the run.
    ext = f"e2e_direct_s3_{uuid.uuid4().hex[:12]}"
    email = f"direct-s3-{ext[-12:]}+clerk_test@example.com"
    out = backend_rpc(
        f'{{:ok, u}} = Engram.Accounts.find_or_create_by_external_id("{ext}", %{{email: "{email}"}}); '
        # Onboarding as the web flow would finish it (terms, Free, profile),
        # else every vault route answers 403 onboarding_required.
        "{:ok, _} = Engram.Onboarding.accept_terms(u, "
        'Engram.Legal.VersionCache.current_version("terms_of_service"), %{}); '
        "{:ok, u} = Engram.Onboarding.accept_free_tier(Engram.Accounts.get_user!(u.id)); "
        '{:ok, u} = Engram.Onboarding.set_profile(u, %{uses_obsidian: true, tools: ["claude"]}); '
        '{:ok, k, _} = Engram.Accounts.create_api_key(u, "direct-s3-e2e"); '
        'IO.puts("UID=" <> u.id); IO.puts("KEY=" <> k)'
    )
    uid = re.search(r"^UID=(\S+)$", out, re.M).group(1)
    key = re.search(r"^KEY=(\S+)$", out, re.M).group(1)
    try:
        client = d.DirectClient(API_URL, key)
        r = client.http.post(
            f"{API_URL}/vaults/register",
            json={"name": "direct-s3-b", "client_id": f"direct-s3-b-{ext}"},
            timeout=30,
        )
        assert r.status_code in (200, 201), f"tenant B vault: {d.brief(r)}"
        yield client
    finally:
        backend_rpc(
            f'u = Engram.Repo.get!(Engram.Accounts.User, "{uid}", skip_tenant_check: true); '
            "IO.inspect(Engram.Accounts.Lifecycle.hard_delete(u, :user))"
        )


@pytest.fixture(scope="module")
def state():
    return {}


def _upload(client, path: str, data: bytes) -> tuple[d.Sealed, dict]:
    sealed = d.seal_file(path, data)
    client.written.append(path)
    return sealed, d.upload(client, sealed)


def _ready(client, path: str) -> dict:
    t = d.target(client, paths=[path])
    assert t.get("status") == 200, f"download-targets item: {d._item_brief(t)}"
    return t


def _storage_key(att_id: str) -> str:
    out = _row("select storage_key from attachments where id = $1", att_id)
    return re.search(r'"([^"]+)"', out).group(1)


# ── a. multipart upload, complete, verify ───────────────────────────────


def test_a_multipart_upload_passes_verify(tenant_a, run_dir, state):
    data = os.urandom(20 * MIB)
    path = f"{run_dir}/big-a.bin"
    sealed, done = _upload(tenant_a, path, data)
    assert len(sealed.parts) == 3
    assert done["pending"] is True, (
        "a direct complete must commit pending its read-back"
    )
    att = done["attachment"]

    t = _ready(tenant_a, path)  # 503 verify_pending until the job passes
    assert _row(
        "select verified, verify_failure from attachments where id = $1", att["id"]
    ) == ("[[true, nil]]")
    assert t["size_bytes"] == len(data) and t["segment_count"] == 3
    state.update(path=path, data=data, att=att, sealed=sealed)


# ── b. download-targets -> GET -> open -> SHA-256 ───────────────────────


def test_b_download_opens_to_source(tenant_a, state):
    resp = tenant_a.download_targets(paths=[state["path"]])
    assert resp.headers.get("cache-control") == "no-store"
    t = _ready(tenant_a, state["path"])
    got = d.fetch_and_open(t)
    assert hashlib.sha256(got).hexdigest() == hashlib.sha256(state["data"]).hexdigest()

    # Range maps to whole segments: segment 1 alone opens to its 8 MiB.
    step = t["segment_size"] + d.OVERHEAD
    r = d.storage(
        "GET", t["url"], headers={"Range": f"bytes={step}-{2 * step - 1}"}, timeout=120
    )
    assert r.status_code == 206, f"range GET: {d.brief(r)}"
    key = base64.b64decode(t["file_key"])
    seg = d.open_segment(key, t["upload_id"], 1, t["segment_count"], r.content)
    assert seg == state["data"][d.PART_SIZE : 2 * d.PART_SIZE]


# ── c. overwrite; the first version's pinned URL keeps the old bytes ────


def test_c_overwrite_keeps_pinned_old_version(tenant_a, state):
    t1 = _ready(tenant_a, state["path"])
    if not t1.get("storage_version_id"):
        pytest.skip(
            "STAGING-ONLY, not proven here: the store returns no object versions"
        )
    assert parse_qs(urlsplit(t1["url"]).query).get("versionId") == [
        t1["storage_version_id"]
    ]

    new = os.urandom(9 * MIB)
    sealed = d.seal_file(state["path"], new)
    d.upload(tenant_a, sealed)
    t2 = _ready(tenant_a, state["path"])
    assert t2["storage_version_id"] != t1["storage_version_id"]
    assert hashlib.sha256(d.fetch_and_open(t2)).digest() == hashlib.sha256(new).digest()
    # The URL issued before the overwrite still opens to the first version.
    assert (
        hashlib.sha256(d.fetch_and_open(t1)).digest()
        == hashlib.sha256(state["data"]).digest()
    )
    state.update(data=new, att_id=t2["id"])


# ── d. bucket policy: signature age and TLS (real S3 only) ──────────────


@staging_only("the s3:signatureAge deny is AWS bucket policy; CI MinIO has none")
@pytest.mark.timeout(1500)
def test_d1_urls_older_than_10_minutes_are_refused(tenant_a, state):
    t = _ready(tenant_a, state["path"])
    key = _storage_key(t["id"])
    v = t["storage_version_id"]
    # An hour-long URL signed by the backend's own credentials, in the
    # container (no key leaves it): X-Amz-Expires alone would allow it.
    long_url = rpc(
        f'Engram.Storage.adapter().sign_url("{key}", ttl: 3600, version_id: "{v}")'
    ).strip('"')
    for url in (t["url"], long_url):
        r = d.storage("GET", url, headers={"Range": "bytes=0-0"}, timeout=60)
        assert r.status_code == 206, f"fresh URL control: {d.brief(r)}"

    time.sleep(630)  # past 600 s

    r = d.storage("GET", t["url"], headers={"Range": "bytes=0-0"}, timeout=60)
    assert r.status_code == 403, f"600 s URL after 630 s: {d.brief(r)}"
    r = d.storage("GET", long_url, headers={"Range": "bytes=0-0"}, timeout=60)
    assert r.status_code == 403 and "AccessDenied" in d.brief(r), (
        f"1 h URL after 630 s must hit the signatureAge deny: {d.brief(r)}"
    )
    state["d1"] = "600 s URL 403, 1 h URL 403 AccessDenied after 630 s"


@staging_only(
    "the aws:SecureTransport deny is AWS bucket policy; CI MinIO is plain HTTP"
)
def test_d2_plain_http_is_refused(tenant_a, state):
    t = _ready(tenant_a, state["path"])
    parts = urlsplit(t["url"])
    assert parts.scheme == "https"
    r = d.storage("GET", t["url"], headers={"Range": "bytes=0-0"}, timeout=60)
    assert r.status_code == 206, f"https control: {d.brief(r)}"
    plain = urlunsplit(("http",) + tuple(parts[1:]))
    r = d.storage(
        "GET", plain, headers={"Range": "bytes=0-0"}, timeout=60, allow_redirects=False
    )
    assert r.status_code == 403 and "AccessDenied" in d.brief(r), (
        f"plain HTTP: {d.brief(r)}"
    )


# ── e. tenant isolation ─────────────────────────────────────────────────


def test_e_tenant_b_cannot_reach_tenant_a(tenant_a, tenant_b, run_dir, state):
    att_id = state["att"]["id"]
    # An open session of A's, for complete and part-urls.
    small = d.seal_file(f"{run_dir}/open-a.bin", os.urandom(1024))
    resp = tenant_a.start([small.start_item()])
    assert resp.status_code == 200 and resp.json()["uploads"][0]["status"] == 201
    try:
        r = tenant_b.download_targets(ids=[att_id])
        assert r.status_code == 200 and r.json()["targets"][0]["status"] == 404, (
            d.brief(r)
        )
        assert (
            "url" not in r.json()["targets"][0]
            and "file_key" not in r.json()["targets"][0]
        )

        r = tenant_b.download_targets(paths=[state["path"]])
        assert r.status_code == 200 and r.json()["targets"][0]["status"] == 404, (
            d.brief(r)
        )

        r = tenant_b.complete(
            [{"upload_id": small.upload_id, "plaintext_digest": small.digest}]
        )
        assert r.status_code == 200 and r.json()["uploads"][0]["status"] == 404, (
            d.brief(r)
        )

        r = tenant_b.part_urls(small.upload_id, [{"n": 1, "sha256": small.sums[0]}])
        assert r.status_code == 404, d.brief(r)

        # B naming A's vault is refused before any route runs.
        vault_a = re.search(
            r'"([0-9a-f-]{36})"',
            _row("select vault_id::text from attachments where id = $1", att_id),
        ).group(1)
        other = d.DirectClient(
            API_URL, tenant_b.http.headers["Authorization"][7:], vault_a
        )
        r = other.download_targets(ids=[att_id])
        assert r.status_code in (403, 404), f"B with A's vault id: {d.brief(r)}"
    finally:
        tenant_a.abort(small.upload_id)

    # Storage: a URL is bound to its key, and nothing is public.
    t = _ready(tenant_a, state["path"])
    parts = urlsplit(t["url"])
    forged_path = re.sub(r"objects/[0-9a-f-]+", f"objects/{uuid.uuid4()}", parts.path)
    assert forged_path != parts.path
    r = d.storage("GET", urlunsplit(parts._replace(path=forged_path)), timeout=60)
    assert r.status_code == 403, f"forged key path: {d.brief(r)}"
    r = d.storage("GET", urlunsplit(parts._replace(query="")), timeout=60)
    assert r.status_code == 403, f"unsigned GET: {d.brief(r)}"


# ── f. an abandoned session is swept ────────────────────────────────────


def test_f_abandoned_session_is_swept(tenant_a, run_dir):
    sealed = d.seal_file(f"{run_dir}/abandoned.bin", os.urandom(9 * MIB))
    resp = tenant_a.start([sealed.start_item()])
    item = resp.json()["uploads"][0]
    assert item["status"] == 201, d._item_brief(item)
    urls = {u["n"]: u["url"] for u in item["urls"]}
    r = d.put_part(urls[1], sealed.parts[0])
    assert r.status_code == 200, f"part 1: {d.brief(r)}"

    # Age the session past the sweep's 24 h idle cutoff, then run the hourly
    # sweep now (Engram.Workers.AttachmentUploadExpiry) instead of waiting.
    _row(
        "update attachment_uploads set updated_at = now() - interval '25 hours' where id = $1",
        sealed.upload_id,
    )
    assert (
        rpc("Engram.Workers.AttachmentUploadExpiry.perform(%Oban.Job{})", timeout=180)
        == ":ok"
    )
    assert (
        _row("select count(*) from attachment_uploads where id = $1", sealed.upload_id)
        == "[[0]]"
    )

    # The multipart upload was aborted: its other part URL, still inside its
    # 10 minutes, now finds no upload.
    r = d.put_part(urls[2], sealed.parts[1])
    assert r.status_code == 404 and "NoSuchUpload" in d.brief(r), (
        f"part 2 after sweep: {d.brief(r)}"
    )


# ── g. a lost blob comes back from its old version (#2381) ──────────────

# Everything a client or the decrypt path reads from the row. A restore may
# change only `seq` (clients pull again) and the pinned version.
_ROW_FACTS = (
    "select storage_key, content_hash, size_bytes, version, encryption_version, "
    "segment_count, upload_id::text, verified, md5(wrapped_file_key) "
    "from attachments where id = $1"
)


def _versions(key: str) -> str:
    return (
        f'({{:ok, es, nil}} = Engram.Storage.adapter().list_versions("{key}", []); es)'
    )


def _current_version(key: str) -> str:
    return rpc(
        f"Enum.find({_versions(key)}, &(&1.latest? and not &1.delete_marker?)).version_id"
    ).strip('"')


def _object_facts(key: str) -> str:
    """Size, type and encryption headers S3 holds for the current object."""
    return rpc(
        "(b = Application.fetch_env!(:engram, :storage_bucket); "
        f'{{:ok, %{{headers: h}}}} = ExAws.S3.head_object(b, "{key}") |> ExAws.request(); '
        "h |> Enum.map(fn {k, v} -> {String.downcase(k), v} end) "
        '|> Enum.filter(fn {k, _} -> k in ["content-length", "content-type", '
        '"x-amz-server-side-encryption"] end) |> Enum.sort())'
    )


def _live_rows_without_object(vault_id: str) -> str:
    """How many live rows of the vault have no current object. The worker
    repairs the whole vault, so this must be 0 before the drill breaks its own."""
    rows = _cross_tenant_sql(
        "select user_id::text, storage_key from attachments where vault_id = $1 "
        "and deleted_at is null and storage_key is not null",
        vault_id,
    )
    return rpc(
        f"(rows = {rows}; "
        f'prefix = hd(hd(rows)) <> "/{vault_id}/objects/"; '
        "page = fn page, m, acc -> "
        "{:ok, es, next} = Engram.Storage.adapter().list_versions(prefix, marker: m); "
        "acc = for e <- es, e.latest?, not e.delete_marker?, into: acc, do: e.key; "
        "if next, do: page.(page, next, acc), else: acc end; "
        "current = page.(page, nil, MapSet.new()); "
        "Enum.count(rows, fn [_, k] -> k not in current end))",
        timeout=180,
    )


def _server_read(client, path: str):
    return client.http.get(
        f"{API_URL}/attachments/{path}", params={"raw": "1"}, timeout=120
    )


def _reconcile(att_id: str) -> str:
    owner = _row(
        "select user_id::text, vault_id::text from attachments where id = $1", att_id
    )
    user_id, vault_id = re.findall(r'"([0-9a-f-]{36})"', owner)
    # In a task owned by the server's own IO: Logger drops what a process of
    # the remote rpc shell logs, and the alerts read these lines.
    return rpc(
        "Task.await(Task.async(fn -> "
        "Process.group_leader(self(), Process.whereis(:user)); "
        "Engram.Workers.ReconcileAttachmentBlobs.perform(%Oban.Job{args: "
        f'%{{"user_id" => "{user_id}", "vault_id" => "{vault_id}"}}}}) end), 240_000)',
        timeout=300,
    )


@pytest.fixture(scope="module")
def drill(tenant_a, run_dir):
    """One small verified file, in a vault where nothing else is broken."""
    data = os.urandom(MIB)
    path = f"{run_dir}/restore-g.bin"
    _, done = _upload(tenant_a, path, data)
    _ready(tenant_a, path)
    att_id = done["attachment"]["id"]
    vault_id = re.search(
        r'"([0-9a-f-]{36})"',
        _row("select vault_id::text from attachments where id = $1", att_id),
    ).group(1)
    assert _live_rows_without_object(vault_id) == "0", (
        "another live row in this vault has no object: the worker would touch it"
    )
    return {"id": att_id, "path": path, "data": data, "key": _storage_key(att_id)}


@staging_only("CI's MinIO bucket keeps no versions")
def test_g1_overwritten_object_is_restored(drill):
    """The storage call alone: the app never overwrites a key in place."""
    key = drill["key"]
    sha = f'({{:ok, b}} = Engram.Storage.adapter().get("{key}"); Base.encode16(:crypto.hash(:sha256, b)))'
    before, facts, first = rpc(sha), _object_facts(key), _current_version(key)

    rpc(
        f'Engram.Storage.adapter().put("{key}", "overwritten", content_type: "text/plain")'
    )
    assert rpc(sha) != before
    # A version this key does not have, as once it expired: S3 says so, and
    # the current object is untouched. (The id is real, of another key.)
    other = re.sub(r"[^/]+$", str(uuid.uuid4()), key)
    rpc(f'Engram.Storage.adapter().put("{other}", "other", [])')
    current, foreign = _current_version(key), _current_version(other)
    assert rpc(f'Engram.Storage.adapter().delete("{other}")') == ":ok"
    gone = rpc(f'Engram.Storage.adapter().restore_version("{key}", "{foreign}")')
    assert ":error" in gone and "NoSuchVersion" in gone, d.redact(gone)
    assert _current_version(key) == current

    out = rpc(f'Engram.Storage.adapter().restore_version("{key}", "{first}")')
    assert "ok" in out, out
    assert rpc(sha) == before
    assert _object_facts(key) == facts


@staging_only("CI's MinIO bucket keeps no versions")
def test_g2_deleted_blob_is_restored_by_a_read(tenant_a, drill):
    key, att_id = drill["key"], drill["id"]
    row, facts = _row(_ROW_FACTS, att_id), _object_facts(key)
    seq = _row("select seq from attachments where id = $1", att_id)
    for _ in range(2):  # two stacked markers, as in the incident
        assert rpc(f'Engram.Storage.adapter().delete("{key}")') == ":ok"
    assert rpc(f"Enum.count({_versions(key)}, & &1.delete_marker?)") == "2"

    # The read that finds it missing queues the restore.
    r = _server_read(tenant_a, drill["path"])
    assert r.status_code == 410, d.brief(r)
    deadline = time.monotonic() + 180
    while (r := _server_read(tenant_a, drill["path"])).status_code == 410:
        assert time.monotonic() < deadline, "the queued restore never ran"
        time.sleep(3)

    want = hashlib.sha256(drill["data"]).hexdigest()
    assert r.status_code == 200 and hashlib.sha256(r.content).hexdigest() == want
    assert _row(_ROW_FACTS, att_id) == row
    assert _object_facts(key) == facts
    assert _row("select seq from attachments where id = $1", att_id) != seq
    t = _ready(tenant_a, drill["path"])
    assert hashlib.sha256(d.fetch_and_open(t)).hexdigest() == want
    # The old version expires after the bucket's noncurrent window: a row
    # still pinned to it would stop downloading then.
    assert t["storage_version_id"] == _current_version(key)


@staging_only("CI's MinIO bucket keeps no versions")
def test_g3_no_version_left_is_reported_not_repaired(tenant_a, drill):
    """What is left once the old version expired: only a delete marker."""
    key, att_id = drill["key"], drill["id"]
    lost = re.sub(r"[^/]+$", str(uuid.uuid4()), key)
    assert rpc(f'Engram.Storage.adapter().delete("{lost}")') == ":ok"
    move = "update attachments set storage_key = '{}' where id = $1"
    _row(move.format(lost), att_id)
    try:
        row = _row(_ROW_FACTS, att_id)
        assert _reconcile(att_id) == ":ok"
        assert _row(_ROW_FACTS, att_id) == row
        r = _server_read(tenant_a, drill["path"])
        assert r.status_code == 410 and r.json()["code"] == "blob_missing", d.brief(r)
    finally:
        _row(move.format(key), att_id)
    r = _server_read(tenant_a, drill["path"])
    assert r.status_code == 200 and r.content == drill["data"]
