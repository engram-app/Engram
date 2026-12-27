"""Vault file operations for E2E tests."""

from __future__ import annotations

import time
from pathlib import Path

from helpers.latency import DELIVERY_TIMEOUT

# Minimal valid PNG: 1x1 red pixel. The one attachment fixture every test uploads.
TINY_PNG = (
    b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01"
    b"\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00"
    b"\x00\x00\x0cIDATx\x9cc\xf8\x0f\x00\x00\x01\x01\x00"
    b"\x05\x18\xd8N\x00\x00\x00\x00IEND\xaeB`\x82"
)


def write_note(vault_path: Path, rel_path: str, content: str) -> None:
    """Write a markdown file to the vault, creating parent dirs as needed."""
    full = vault_path / rel_path
    full.parent.mkdir(parents=True, exist_ok=True)
    full.write_text(content, encoding="utf-8")


def write_binary(vault_path: Path, rel_path: str, data: bytes) -> None:
    """Write a binary file (attachment) to the vault, creating parent dirs."""
    full = vault_path / rel_path
    full.parent.mkdir(parents=True, exist_ok=True)
    full.write_bytes(data)


def read_note(vault_path: Path, rel_path: str) -> str:
    """Read file content. Raises FileNotFoundError if missing."""
    return (vault_path / rel_path).read_text(encoding="utf-8")


def delete_note(vault_path: Path, rel_path: str) -> None:
    """Delete a file from the vault."""
    full = vault_path / rel_path
    full.unlink(missing_ok=True)


def read_if_settled(full: Path, encoding: str | None):
    """Return the file's contents once it exists and is non-empty, else None.

    One function for all four file waiters (two here, two in log_oracle.py)
    because the race is the same, and it is not the 0-byte window their
    callers already document. `exists()`,
    `stat()` and the read are three separate syscalls, and the thing being
    polled is a file Obsidian may be concurrently creating, writing, renaming
    or deleting. A folder rename lands on disk as a delete plus a create, so
    `exists()` can answer True and `stat()` raise FileNotFoundError a
    microsecond later.

    When that happened the poll loop died with a bare FileNotFoundError from
    pathlib, so the caller never reached the log oracle's causal-chain
    TimeoutError — the one diagnostic that says WHY a note failed to arrive.
    A real delivery failure got reported as a stack trace inside stdlib.
    Observed on test_34_folder_rename_propagation.

    Catching FileNotFoundError here is not swallowing a failure: "not on disk
    yet" is precisely the condition being polled for, and the loop still fails
    loudly with a TimeoutError if it never settles.
    """
    try:
        if full.stat().st_size == 0:
            return None
        content = (
            full.read_bytes() if encoding is None else full.read_text(encoding=encoding)
        )
        # A rewrite can empty the file after the stat (#2270).
        return content or None
    except FileNotFoundError:
        return None


def wait_for_file(
    vault_path: Path, rel_path: str, timeout: float = DELIVERY_TIMEOUT, poll: float = 0.3
) -> str:
    """Poll until file exists and is non-empty, return content. Raise TimeoutError.

    The non-empty guard mirrors wait_for_binary: sync materializes a note by
    creating the file, then writing its body, so a bare exists() check can
    catch the 0-byte window and return "" — the read-before-flush race behind
    intermittent `assert "x" in ""` failures. No delivery test waits for a
    genuinely-empty note (test_27 uses read_note), so requiring content is safe.
    """
    full = vault_path / rel_path
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        content = read_if_settled(full, "utf-8")
        if content is not None:
            return content
        time.sleep(poll)
    raise TimeoutError(f"File {rel_path} did not appear within {timeout}s")


def wait_for_binary(
    vault_path: Path, rel_path: str, timeout: float = DELIVERY_TIMEOUT, poll: float = 0.3
) -> bytes:
    """Poll until binary file exists, return bytes. Raise TimeoutError."""
    full = vault_path / rel_path
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        content = read_if_settled(full, None)
        if content is not None:
            return content
        time.sleep(poll)
    raise TimeoutError(f"Binary file {rel_path} did not appear within {timeout}s")


def wait_for_file_gone(
    vault_path: Path, rel_path: str, timeout: float = DELIVERY_TIMEOUT, poll: float = 0.3
) -> None:
    """Poll until file no longer exists. Raise TimeoutError."""
    full = vault_path / rel_path
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not full.exists():
            return
        time.sleep(poll)
    raise TimeoutError(f"File {rel_path} still exists after {timeout}s")


def wait_for_folder(
    vault_path: Path, rel_path: str, timeout: float = DELIVERY_TIMEOUT, poll: float = 0.3
) -> None:
    """Poll until an (empty) folder directory materializes in the vault.

    Empty-folder markers are not in the cursor feed; the plugin materializes
    them via the folders.batch resync, so this shares the central delivery
    budget. Raise TimeoutError.
    """
    full = vault_path / rel_path
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if full.is_dir():
            return
        time.sleep(poll)
    raise TimeoutError(f"Folder {rel_path} did not appear within {timeout}s")


def wait_for_folder_gone(
    vault_path: Path, rel_path: str, timeout: float = DELIVERY_TIMEOUT, poll: float = 0.3
) -> None:
    """Poll until a folder directory is removed from the vault. Raise TimeoutError."""
    full = vault_path / rel_path
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not full.exists():
            return
        time.sleep(poll)
    raise TimeoutError(f"Folder {rel_path} still exists after {timeout}s")


def wait_for_content(
    vault_path: Path,
    rel_path: str,
    expected: str,
    timeout: float = DELIVERY_TIMEOUT,
    poll: float = 0.3,
) -> str:
    """Poll until file contains expected substring, return full content."""
    full = vault_path / rel_path
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if full.exists():
            content = full.read_text(encoding="utf-8")
            if expected in content:
                return content
        time.sleep(poll)
    raise TimeoutError(
        f"File {rel_path} did not contain '{expected}' within {timeout}s"
    )


def wait_for_exact_content(
    vault_path: Path,
    rel_path: str,
    expected: str,
    timeout: float = DELIVERY_TIMEOUT,
    poll: float = 0.3,
) -> str:
    """Poll until file content equals expected exactly, return it.

    Substring checks pass even when sync truncates, duplicates, or reorders
    body lines; exact equality is the only assertion that proves the full
    payload survived the round trip.
    """
    full = vault_path / rel_path
    last: str | None = None
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if full.exists():
            last = full.read_text(encoding="utf-8")
            if last == expected:
                return last
        time.sleep(poll)
    raise TimeoutError(
        f"File {rel_path} never exactly matched expected content within {timeout}s\n"
        f"--- expected ---\n{expected!r}\n--- last seen ---\n{last!r}"
    )


def list_notes(vault_path: Path, folder: str = "") -> list[str]:
    """List .md files in folder (relative paths)."""
    search = vault_path / folder if folder else vault_path
    if not search.exists():
        return []
    return sorted(
        str(p.relative_to(vault_path))
        for p in search.rglob("*.md")
        if ".obsidian" not in p.parts and ".trash" not in p.parts
    )


def files_under(vault_path: Path, folder: str) -> set[str]:
    """Every FILE under `folder` (relative paths), any extension, trash
    excluded: an exact-set oracle, so a conflict copy or a file left at an
    old path is an extra entry."""
    base = vault_path / folder
    if not base.exists():
        return set()
    return {
        str(p.relative_to(vault_path))
        for p in base.rglob("*")
        if p.is_file() and ".trash" not in p.parts
    }
