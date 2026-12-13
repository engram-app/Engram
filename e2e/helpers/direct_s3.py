"""A direct-to-S3 attachment client for e2e (Engram #2896, spec
`docs/superpowers/specs/2026-12-09-direct-s3-attachments.md` sections 4-6).

It seals content format v2 the way a real client must (AES-256-GCM per
segment, AAD bound to the upload id, index, count and final flag) with the
`cryptography` package, independent of the backend's Rust/Elixir code, so a
pass proves the wire format and not just a self-consistent server. The
framing is pinned to `native/engram_core/fixtures/segment_v2.json`
(`e2e/unit/test_direct_s3_golden.py`).

Presigned URLs and file keys are bearer secrets. Nothing here logs them, and
`brief/1` is the only way a response reaches an assertion message.
"""

from __future__ import annotations

import base64
import hashlib
import logging
import os
import re
import struct
import uuid
from dataclasses import dataclass, field

import requests
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

# Format v2 constants (engram_core segment.rs; fixture keys `part_size`,
# `hash_chunk`, `overhead`, `aad_prefix`).
PART_SIZE = 8 * 1024 * 1024
HASH_CHUNK = 8 * 1024 * 1024
OVERHEAD = 12 + 16
MAX_PARTS = 10_000
AAD_PREFIX = b"attachments\x00segment\x00"

_SECRET_QUERY = re.compile(
    r"(X-Amz-(?:Signature|Credential|Security-Token)=)[^&\s\"']+", re.I
)


def redact(text: str) -> str:
    """Strip presigned-URL secrets from any text bound for a log or assertion."""
    return _SECRET_QUERY.sub(r"\1<redacted>", text)


class _RedactUrls(logging.Filter):
    """urllib3 logs every request line at DEBUG, and pytest.ini captures DEBUG
    to pytest-e2e.log (a CI artifact): a presigned URL must not land there."""

    def filter(self, record: logging.LogRecord) -> bool:
        record.msg = redact(record.getMessage())
        record.args = None
        return True


logging.getLogger("urllib3.connectionpool").addFilter(_RedactUrls())


# ── Format v2 ────────────────────────────────────────────────────────────


def layout(size: int) -> int:
    """Part count for `size` plaintext bytes: max(1, ceil(size / 8 MiB)), at
    most MAX_PARTS (a larger file is refused `too_large`)."""
    count = max(1, -(-size // PART_SIZE))
    if count > MAX_PARTS:
        raise ValueError("too_large")
    return count


def segment_aad(upload_id: str, index: int, count: int) -> bytes:
    final = 1 if index == count - 1 else 0
    return (
        AAD_PREFIX
        + uuid.UUID(upload_id).bytes
        + struct.pack(">IIB", index, count, final)
    )


def seal_segment(
    key: bytes, upload_id: str, index: int, count: int, plain: bytes
) -> bytes:
    nonce = os.urandom(12)
    return nonce + AESGCM(key).encrypt(
        nonce, plain, segment_aad(upload_id, index, count)
    )


def open_segment(
    key: bytes, upload_id: str, index: int, count: int, sealed: bytes
) -> bytes:
    nonce, body = sealed[:12], sealed[12:]
    return AESGCM(key).decrypt(nonce, body, segment_aad(upload_id, index, count))


def plaintext_digest(data: bytes) -> bytes:
    """SHA-256(u32be chunk_count || SHA-256(chunk_1) || ...) over 8 MiB chunks."""
    chunks = [data[i : i + HASH_CHUNK] for i in range(0, len(data), HASH_CHUNK)]
    h = hashlib.sha256(struct.pack(">I", len(chunks)))
    for c in chunks:
        h.update(hashlib.sha256(c).digest())
    return h.digest()


def open_object(
    key: bytes, upload_id: str, count: int, segment_size: int, blob: bytes
) -> bytes:
    """Open a whole sealed object, enforcing the reader rules: exactly `count`
    segments in order, nothing trailing."""
    out, pos, step = [], 0, segment_size + OVERHEAD
    for i in range(count):
        seg = blob[pos : pos + step] if i < count - 1 else blob[pos:]
        out.append(open_segment(key, upload_id, i, count, seg))
        pos += len(seg)
    assert pos == len(blob), "trailing bytes after the final segment"
    return b"".join(out)


@dataclass
class Sealed:
    upload_id: str
    path: str
    data: bytes
    key: bytes
    parts: list[bytes] = field(default_factory=list)

    @property
    def sums(self) -> list[str]:
        return [b64(hashlib.sha256(p).digest()) for p in self.parts]

    def start_item(self, mime: str = "application/octet-stream") -> dict:
        return {
            "client_upload_id": self.upload_id,
            "path": self.path,
            "size_bytes": len(self.data),
            "mime_type": mime,
            "mtime": 1_765_000_000.0,
            "file_key": b64(self.key),
            "part_sha256": self.sums,
        }

    @property
    def digest(self) -> str:
        return b64(plaintext_digest(self.data))


def seal_file(path: str, data: bytes) -> Sealed:
    up, key = str(uuid.uuid4()), os.urandom(32)
    n = layout(len(data))
    parts = [
        seal_segment(key, up, i, n, data[i * PART_SIZE : (i + 1) * PART_SIZE])
        for i in range(n)
    ]
    return Sealed(up, path, data, key, parts)


def b64(raw: bytes) -> str:
    return base64.b64encode(raw).decode()


# ── HTTP ─────────────────────────────────────────────────────────────────


def brief(resp: requests.Response) -> str:
    """Status plus the S3 or API error code, never a URL, key or body secret."""
    code = re.search(r"<Code>([^<]+)</Code>", resp.text or "")
    if code:
        return f"{resp.status_code} {code.group(1)}"
    try:
        body = resp.json()
    except ValueError:
        return str(resp.status_code)
    if isinstance(body, dict):
        return (
            f"{resp.status_code} {body.get('code') or body.get('error') or ''}".strip()
        )
    return str(resp.status_code)


class DirectClient:
    """The four direct routes plus the abort, over one credential and vault."""

    def __init__(self, base_url: str, api_key: str, vault_id: str | None = None):
        self.base_url = base_url.rstrip("/")
        self.http = requests.Session()
        self.http.headers["Authorization"] = f"Bearer {api_key}"
        if vault_id:
            self.http.headers["X-Vault-ID"] = vault_id

    def _post(self, path: str, body: dict) -> requests.Response:
        return self.http.post(f"{self.base_url}{path}", json=body, timeout=120)

    def start(self, items: list[dict]) -> requests.Response:
        return self._post("/attachment-uploads/direct", {"uploads": items})

    def part_urls(self, upload_id: str, parts: list[dict]) -> requests.Response:
        return self._post(
            f"/attachment-uploads/{upload_id}/part-urls", {"parts": parts}
        )

    def complete(self, items: list[dict]) -> requests.Response:
        return self._post("/attachment-uploads/complete", {"uploads": items})

    def download_targets(self, **body) -> requests.Response:
        return self._post("/attachments/download-targets", body)

    def abort(self, upload_id: str) -> requests.Response:
        return self.http.delete(
            f"{self.base_url}/attachment-uploads/{upload_id}", timeout=30
        )

    def delete_attachment(self, path: str) -> requests.Response:
        from urllib.parse import quote

        return self.http.delete(
            f"{self.base_url}/attachments/{quote(path)}", timeout=30
        )


def storage(method: str, url: str, **kw) -> requests.Response:
    """Every request to a presigned URL goes through here: a transport error
    (`requests` puts the full URL in its message) is re-raised redacted, so
    the signature never reaches a traceback or the CI log."""
    try:
        return requests.request(method, url, **kw)
    except requests.RequestException as e:
        raise RuntimeError(f"{method} storage failed: {redact(str(e))}") from None


def put_part(url: str, sealed: bytes) -> requests.Response:
    """PUT one sealed part with its signed checksum. `requests` sends the
    Content-Length the URL signed (S3 refuses any other size)."""
    sha = b64(hashlib.sha256(sealed).digest())
    return storage(
        "PUT", url, data=sealed, headers={"x-amz-checksum-sha256": sha}, timeout=300
    )


def upload(client: DirectClient, sealed: Sealed) -> dict:
    """Start, PUT every part, complete. Returns the complete answer item."""
    resp = client.start([sealed.start_item()])
    assert resp.status_code == 200, f"direct start: {brief(resp)}"
    item = resp.json()["uploads"][0]
    assert item.get("status") == 201, f"direct start item: {_item_brief(item)}"
    assert item["part_count"] == len(sealed.parts)
    for u in item["urls"]:
        r = put_part(u["url"], sealed.parts[u["n"] - 1])
        assert r.status_code == 200, f"UploadPart {u['n']}: {brief(r)}"
    resp = client.complete(
        [{"upload_id": sealed.upload_id, "plaintext_digest": sealed.digest}]
    )
    assert resp.status_code == 200, f"direct complete: {brief(resp)}"
    done = resp.json()["uploads"][0]
    assert done.get("status") == 200, f"direct complete item: {_item_brief(done)}"
    return done


def _item_brief(item: dict) -> str:
    keep = ("status", "code", "error", "reason", "via", "missing_parts", "assembled")
    return str({k: item[k] for k in keep if k in item})


def target(client: DirectClient, timeout_s: float = 120.0, **body) -> dict:
    """download-targets for one item, waiting out `503 verify_pending` (the
    read-back job). Returns the item; a non-200 final answer is returned as is."""
    import time

    deadline = time.monotonic() + timeout_s
    while True:
        resp = client.download_targets(**body)
        assert resp.status_code == 200, f"download-targets: {brief(resp)}"
        item = resp.json()["targets"][0]
        if item.get("status") != 503 or time.monotonic() > deadline:
            return item
        time.sleep(2)


def fetch_and_open(t: dict) -> bytes:
    r = storage("GET", t["url"], timeout=300)
    assert r.status_code == 200, f"presigned GET: {brief(r)}"
    return open_object(
        base64.b64decode(t["file_key"]),
        t["upload_id"],
        t["segment_count"],
        t["segment_size"],
        r.content,
    )
