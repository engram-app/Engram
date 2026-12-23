"""Print the test files one CI shard of an e2e suite runs (verify.yml
e2e-clerk-shard and e2e-crdt-shard).

Whole files only, in the suite's usual (sorted) order: the devices and vault
are session-scoped, so tests of one file share state. Files go to the lightest
shard, heaviest first. A file missing from SECONDS still runs; it only counts
as DEFAULT_SECONDS until someone measures it.

Usage: shard_tests.py <dir> <shard> <shards> [seconds of other work on shard 1]
"""

import sys
from pathlib import Path

DEFAULT_SECONDS = 4

# Measured on run 156822423931 / 156822423977 (2026-12-21). Rough is fine.
SECONDS = {
    "test_108_uncascaded_folder_moves.py": 159,
    # Run 51338082498: 129, of which 60 was the kill case waiting for a signed-out
    # device. That wait is gone; the case has one more restart (about 5) instead.
    "test_113_rename_restart.py": 75,
    "test_107_plugin_folder_ops.py": 61,
    "test_77_bulk_first_sync.py": 31,
    "test_112_attachment_row_at_note_path.py": 30,  # run 51016221416
    "test_110_outside_vault_files.py": 25,
    "test_88_rename_link_rewrite.py": 16,
    "test_82_resumed_device_stale_idmap.py": 14,
    "test_80_web_attachment_upload.py": 11,
    "test_47_oauth_websocket_live_sync.py": 10,
    "test_109_name_conflict_create_terminal.py": 9,
    "test_86_advanced_sync_choices.py": 9,
    "test_105_plugin_first_journey.py": 9,
    "test_48_oauth_reconnect_catchup.py": 8,
    "test_98_resync_to_fresh_vault_single_lineage.py": 8,
    "test_49_cross_auth_sync.py": 7,
    "test_crlf_frontmatter.py": 140,
    "test_live_bound_both_ends.py": 48,
    "test_cold_heal_room_budget.py": 45,
    "test_frontmatter_bidirectional.py": 37,
    "test_own_create_merge.py": 34,
    "test_crdt_sync.py": 20,
    "test_web_to_obsidian_live.py": 9,
    "test_orphaned_index_claim.py": 8,
    "test_table_cell_live_binding.py": 7,
}


def assign(names: list[str], shards: int, shard1_extra: int = 0) -> list[list[str]]:
    """Split file names over `shards` lists; every name lands in exactly one."""
    load = [shard1_extra] + [0] * (shards - 1)
    out: list[list[str]] = [[] for _ in range(shards)]
    for name in sorted(names, key=lambda n: (-SECONDS.get(n, DEFAULT_SECONDS), n)):
        i = load.index(min(load))
        load[i] += SECONDS.get(name, DEFAULT_SECONDS)
        out[i].append(name)
    return [sorted(files) for files in out]


def main(argv: list[str]) -> int:
    root, shard, shards = Path(argv[0]), int(argv[1]), int(argv[2])
    extra = int(argv[3]) if len(argv) > 3 else 0
    names = [p.name for p in root.glob("test_*.py")]
    if not 1 <= shard <= shards or not names:
        print(f"no shard {shard}/{shards} of {len(names)} files in {root}", file=sys.stderr)
        return 2
    files = assign(names, shards, extra)[shard - 1]
    if not files:
        print(f"shard {shard}/{shards} is empty", file=sys.stderr)
        return 2
    print("\n".join(str(root / f) for f in files))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
