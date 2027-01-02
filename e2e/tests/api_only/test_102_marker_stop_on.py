"""Test 102: on the prod-built e2e backend a folder create writes no
`kind = 'folder'` marker row and the folder is still listed (from
`folders.explicit`), whether or not the `folder_table` ledger has closed yet
(Engram#2523). API-only.
"""

from __future__ import annotations

import uuid

from helpers.backend_rpc import backend_rpc, vault_user_expr
from helpers.folder_ops import _lines

# One rpc, scoped to THIS test's folder (the e2e vault is shared by ~110
# tests, so a vault-wide count is not a signal): live markers at the
# folder's path hash or with its row's id (a marker keeps its folder row's
# UUID), and the folder row's explicit flag.
_PROBE = (
    "{:ok, fk} = Engram.Crypto.dek_filter_key(u); "
    'h = Engram.Folders.Rows.path_hmac(fk, "FOLDER"); '
    "r = Engram.Repo.with_tenant!(u.id, fn -> "
    '[id] = Engram.Folders.Rows.ids_at(u, "VAULT", ["FOLDER"]); '
    "{:ok, m} = Ecto.Adapters.SQL.query(Engram.Repo, "
    "\"select count(*) from notes where vault_id = $1 and kind = 'folder' "
    'and deleted_at is null and (folder_hmac = $2 or id = $3)", '
    "[vb, h, Ecto.UUID.dump!(id)]); "
    "{:ok, f} = Ecto.Adapters.SQL.query(Engram.Repo, "
    '"select explicit from folders where id = $1 and deleted_at is null", '
    "[Ecto.UUID.dump!(id)]); "
    "{hd(hd(m.rows)), f.rows} end); "
    'IO.puts("probe=#{inspect(r)}")'
)


class TestMarkerStopOn:
    def test_folder_create_writes_no_marker_row(self, api_sync):
        vaults = api_sync.list_vaults()
        assert vaults, "api_sync should have a registered vault"
        vault_id = vaults[0]["id"]
        client = api_sync.with_vault(vault_id)

        folder = f"marker-stop-{uuid.uuid4().hex}"
        assert client.create_folder(folder) in (200, 201)

        expr = vault_user_expr(vault_id) + _PROBE.replace("FOLDER", folder).replace(
            "VAULT", vault_id
        )
        lines = _lines(backend_rpc(expr))
        assert "probe={0, [[true]]}" in lines, (
            f"want no live marker for {folder} and its row explicit, got {lines}"
        )

        assert folder in client.get_explicit_folders()
