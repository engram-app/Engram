"""Fixtures for every suite that runs against a live backend (not e2e/unit)."""

import pytest
from helpers.folder_ops import finish_boot_migrations


@pytest.fixture(scope="session", autouse=True)
def _folder_moves_ready():
    """Any folder test can be a shard's first, seconds after boot. Until the
    note_name ledger is filled the server refuses folder moves (`not_ready`),
    and a plugin's retries break the one-operation counts."""
    finish_boot_migrations()
