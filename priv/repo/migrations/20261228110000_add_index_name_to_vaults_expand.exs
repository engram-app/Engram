defmodule Engram.Repo.Migrations.AddIndexNameToVaultsExpand do
  use Ecto.Migration

  @moduledoc """
  `vaults.index_name_ciphertext` / `index_name_nonce`: the name the vault's
  index notes have (`Engram.Vaults.IndexName`), encrypted like the vault's own
  name. NULL means nobody chose one, true of every existing row: the default
  `_index.md`.

  Nullable, no default, no backfill. A metadata-only ALTER; purely additive.

  The vaults_changed UPDATE trigger names its columns (20261024100000), so it
  is re-created with the two new ones: a new name must evict the `:vaults`
  cache on every node.
  """

  @old_cols ~w(id user_id description slug client_id is_default deleted_at created_at
               name_ciphertext name_nonce name_hmac dek_version slug_hmac slug_suffixed
               purge_started_at plugin_version plugin_version_seen_at)

  @new_cols @old_cols ++ ~w(index_name_ciphertext index_name_nonce)

  # lock_timeout FIRST: both statements take an ACCESS EXCLUSIVE lock on vaults,
  # and one queued behind a long transaction would stall every note write. A
  # busy table fails the migration (retried on next boot) instead.
  def up do
    execute "SET LOCAL lock_timeout = '5s'"

    alter table(:vaults) do
      add :index_name_ciphertext, :binary
      add :index_name_nonce, :binary
    end

    flush()
    replace_trigger(@new_cols)
  end

  def down do
    execute "SET LOCAL lock_timeout = '5s'"
    replace_trigger(@old_cols)

    alter table(:vaults) do
      remove :index_name_ciphertext
      remove :index_name_nonce
    end
  end

  defp replace_trigger(cols) do
    old = Enum.map_join(cols, ", ", &"OLD.#{&1}")
    new = Enum.map_join(cols, ", ", &"NEW.#{&1}")

    execute """
    CREATE OR REPLACE TRIGGER vaults_cache_notify_1
    AFTER UPDATE ON vaults
    FOR EACH ROW WHEN (ROW(#{old}) IS DISTINCT FROM ROW(#{new}))
    EXECUTE FUNCTION notify_vaults_changed();
    """
  end
end
