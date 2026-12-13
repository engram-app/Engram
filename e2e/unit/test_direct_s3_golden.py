"""The e2e direct-to-S3 client seals format v2 exactly as the server and
engram_core do: pinned to the golden vectors in
native/engram_core/fixtures/segment_v2.json (spec 2026-12-09 section 4).

Nonces are random, so sealed bytes cannot be compared; instead every golden
segment must open under the AAD this client builds, and a segment this
client seals must open under the fixture's own AAD bytes.
"""

from __future__ import annotations

import json
from pathlib import Path

import pytest
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from helpers import direct_s3 as d

FIXTURE = (
    Path(__file__).resolve().parents[2] / "native/engram_core/fixtures/segment_v2.json"
)
G = json.loads(FIXTURE.read_text())


def test_constants_match_fixture():
    assert bytes.fromhex(G["aad_prefix"]) == d.AAD_PREFIX
    assert G["part_size"] == d.PART_SIZE
    assert G["hash_chunk"] == d.HASH_CHUNK
    assert G["overhead"] == d.OVERHEAD
    assert G["max_parts"] == d.MAX_PARTS


@pytest.mark.parametrize("seg", G["segments"], ids=lambda s: s["name"])
def test_aad_and_open(seg):
    key, plain = bytes.fromhex(seg["key"]), bytes.fromhex(seg["plain"])
    aad = d.segment_aad(seg["upload_id"], seg["index"], seg["count"])
    assert aad == bytes.fromhex(seg["aad"])
    sealed = bytes.fromhex(seg["sealed"])
    assert len(sealed) == len(plain) + d.OVERHEAD
    assert (
        d.open_segment(key, seg["upload_id"], seg["index"], seg["count"], sealed)
        == plain
    )
    # And what this client seals opens under the fixture's AAD.
    mine = d.seal_segment(key, seg["upload_id"], seg["index"], seg["count"], plain)
    assert AESGCM(key).decrypt(mine[:12], mine[12:], bytes.fromhex(seg["aad"])) == plain


def test_wrong_index_or_final_flag_fails():
    seg = G["segments"][2]  # first_of_three
    key, sealed = bytes.fromhex(seg["key"]), bytes.fromhex(seg["sealed"])
    with pytest.raises(Exception):
        d.open_segment(key, seg["upload_id"], 1, 3, sealed)
    with pytest.raises(Exception):
        d.open_segment(key, seg["upload_id"], 0, 1, sealed)


@pytest.mark.parametrize("row", G["digests"], ids=lambda r: str(r["size"]))
def test_plaintext_digest(row):
    plain = bytes(i % 251 for i in range(row["size"]))
    assert d.plaintext_digest(plain).hex() == row["digest"]


@pytest.mark.parametrize("row", G["layouts"], ids=lambda r: str(r["size"]))
def test_layout(row):
    if "error" in row:
        with pytest.raises(ValueError, match=row["error"]):
            d.layout(row["size"])
        return
    count = d.layout(row["size"])
    assert count == row["count"]
    assert row["size"] - (count - 1) * d.PART_SIZE == row["last_plain"]
    assert row["size"] + count * d.OVERHEAD == row["sealed_size"]


@pytest.mark.parametrize("obj", G["objects"], ids=lambda o: o["name"])
def test_objects(obj):
    blob, key = bytes.fromhex(obj["object"]), bytes.fromhex(obj["key"])
    ps = obj["part_size"]
    count = max(1, -(-obj["size"] // ps)) if obj["size"] else 1
    if obj["ok"]:
        assert d.open_object(key, obj["upload_id"], count, ps, blob) == bytes.fromhex(
            obj["plain"]
        )
    else:
        with pytest.raises(Exception):
            d.open_object(key, obj["upload_id"], count, ps, blob)


def test_storage_transport_error_hides_signature():
    url = "http://127.0.0.1:1/b/k?X-Amz-Signature=deadbeef&X-Amz-Credential=AKIASECRET"
    with pytest.raises(RuntimeError) as ei:
        d.storage("GET", url, timeout=2)
    assert "deadbeef" not in str(ei.value) and "AKIASECRET" not in str(ei.value)
    assert ei.value.__cause__ is None
