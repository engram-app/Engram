defmodule Engram.Workers.ToolFolderCleanup do
  @moduledoc """
  Deletes the folders already stored under a name only tools use
  (`Engram.Folders.ToolFolders`), once per flip of the flags-only
  `tool_folder_cleanup` key: `dry_run` counts, `on` deletes, `off` (the
  default) forgets the run. A create refuses new ones since 2026-12-23.

  Folders only, never a note or file: one that holds any, at any depth, and
  the folders above it stay (`kept`). The delete is a soft one stamped with
  the logged `op_id`, so `Engram.Folders.restore_op/3` undoes it per vault.

  ## Old plugins

  A plugin without the machine-folder rule trashes, on the user's disk, an
  empty folder the server stops listing, and Obsidian shows it a
  `node_modules` full of `.js` files as empty. So `on` refuses to run while
  the plugin floor admits a version below `safe_plugin/0`.

  A cron tick (:02 of the hours in `config.exs`) starts it, one at a time
  fleet-wide. A run a deploy cuts short starts over under the same `op_id`;
  what it had deleted is no longer found. Loki: `tool folder cleanup`, a line
  per vault that holds any, then `done` with the totals.
  """
  use Oban.Worker,
    queue: :crdt_backfill,
    priority: 3,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.{Crypto, DataMigration, PluginVersion, Repo, ServiceConfig}
  alias Engram.Crypto.HMAC
  alias Engram.Folders.{Folder, Rows, ToolFolders}
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.NoteScan
  alias Engram.Vaults.Vault

  require Logger

  @cursor "tool_folder_cleanup"
  @page 50
  # Tool folders per transaction: each holds the vault's write lock.
  @roots 50
  # The first plugin release that keeps a tool folder the server dropped
  # (Engram-obsidian#853). Check its changelog before raising the floor to it.
  @safe_plugin "1.47.0"

  @doc "The lowest plugin version `on` may run beside."
  @spec safe_plugin() :: String.t()
  def safe_plugin, do: @safe_plugin

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(30)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    mode = ServiceConfig.get(:tool_folder_cleanup, "off")

    case {mode, Cursor.get(@cursor)} do
      {mode, nil} when mode in ["dry_run", "on"] -> start(mode, Ecto.UUID.generate())
      {mode, %{"mode" => mode, "state" => "done"}} -> :ok
      {mode, %{"mode" => mode, "op_id" => op_id}} -> start(mode, op_id)
      {_off, nil} -> :ok
      {mode, _other} -> with :ok <- Cursor.reset(@cursor), do: restart(mode)
    end
  end

  defp restart(mode) when mode in ["dry_run", "on"], do: start(mode, Ecto.UUID.generate())
  defp restart(_off), do: :ok

  defp start(mode, op_id) do
    with :ok <- NoteScan.guard(), :ok <- plugins_safe(mode) do
      :ok = Cursor.put(@cursor, %{"mode" => mode, "state" => "running", "op_id" => op_id})
      totals = walk(nil, mode, op_id, %{vaults: 0, removed: 0, kept: 0, failed: 0})
      finish(totals, mode, op_id)
    else
      {:error, reason} ->
        Logger.error(
          "tool folder cleanup cannot run",
          Metadata.with_category(:error, :data, reason: reason)
        )

        {:cancel, reason}
    end
  end

  defp plugins_safe("dry_run"), do: :ok

  defp plugins_safe("on") do
    if Version.compare(PluginVersion.effective_minimum().min, @safe_plugin) == :lt,
      do: {:error, :plugin_floor_too_low},
      else: :ok
  end

  # A flag moved mid-run ends it unfinished: the next tick reads the new value.
  defp walk(:stopped, _mode, _op_id, _totals), do: :stopped

  defp walk(after_id, mode, op_id, totals) do
    case page(after_id) do
      [] ->
        totals

      rows ->
        {last, totals} =
          Enum.reduce_while(rows, {after_id, totals}, fn {user, vault, id}, {_, acc} ->
            if ServiceConfig.get(:tool_folder_cleanup, "off") == mode,
              do: {:cont, {id, add(acc, clean(user, vault, mode, op_id))}},
              else: {:halt, {:stopped, acc}}
          end)

        walk(last, mode, op_id, totals)
    end
  end

  # Only vaults with an explicit folder can hold an uploaded empty one: one
  # probe of `folders_explicit_vault_live` a vault.
  defp page(after_id) do
    query =
      from(v in Vault,
        as: :vault,
        where:
          is_nil(v.deleted_at) and
            exists(
              from(f in Folder,
                where: f.vault_id == parent_as(:vault).id and f.explicit and is_nil(f.deleted_at)
              )
            ),
        order_by: v.id,
        limit: @page,
        select: {v.user_id, v.id, v.id}
      )

    query = if after_id, do: where(query, [v], v.id > ^after_id), else: query
    NoteScan.owned(query)
  end

  # One unreadable vault is counted and the run goes on.
  defp clean(user, vault, mode, op_id) do
    case NoteScan.safe(fn -> clean_vault(user, vault, mode, op_id) end) do
      {:error, _reason} ->
        Logger.warning(
          "tool folder cleanup vault failed",
          Metadata.with_category(:warning, :data, [])
        )

        %{failed: 1}

      counts ->
        counts
    end
  end

  defp clean_vault(%User{} = user, %Vault{} = vault, mode, op_id) do
    roots = tool_roots(user, vault)

    counts =
      roots
      |> Map.keys()
      |> Enum.chunk_every(@roots)
      |> Enum.reduce(%{removed: 0, kept: 0}, fn folders, acc ->
        add(acc, Repo.with_tenant!(user.id, fn -> remove(user, vault, folders, mode, op_id) end))
      end)

    if roots == %{}, do: %{}, else: counts |> Map.put(:vaults, 1) |> log_vault(vault, roots, mode)
  end

  defp clean_vault(_user, _vault, _mode, _op_id), do: {:error, :owner_missing}

  # `%{topmost tool folder's path => its tool name}`.
  defp tool_roots(user, vault) do
    {:ok, dek} = Crypto.get_dek(user)
    rows = Repo.with_tenant!(user.id, fn -> Rows.live_rows(user.id, vault.id) end)

    for folder <- Rows.decrypt_tree(dek, rows),
        root = ToolFolders.root(folder.path),
        into: %{},
        do: root
  end

  defp remove(user, vault, folders, "dry_run", _op_id),
    do: Rows.count_deletable(user, vault.id, folders)

  defp remove(user, vault, folders, "on", op_id) do
    %{kept: kept} = Rows.count_deletable(user, vault.id, folders)
    %{removed: Rows.soft_delete(user, vault.id, folders, op_id), kept: kept}
  end

  defp add(a, b), do: Map.merge(a, b, fn _key, x, y -> x + y end)

  defp finish(:stopped, _mode, _op_id), do: :ok

  defp finish(totals, mode, op_id) do
    log("tool folder cleanup done", totals, mode: mode, op_id: op_id)
    Cursor.put(@cursor, %{"mode" => mode, "state" => "done", "op_id" => op_id})
  end

  # The names are this module's own list, never a user's text.
  defp log_vault(counts, vault, roots, mode) do
    why =
      roots
      |> Map.values()
      |> Enum.frequencies()
      |> Enum.sort()
      |> Enum.map_join(" ", fn {name, n} -> "#{name}=#{n}" end)

    log("tool folder cleanup vault", counts,
      mode: mode,
      why: why,
      vault_id: HMAC.hash_id(to_string(vault.id))
    )

    counts
  end

  defp log(line, counts, meta) do
    said = counts |> Enum.sort() |> Enum.map_join(" ", fn {k, n} -> "#{k}=#{n}" end)
    Logger.info("#{line} #{said}", DataMigration.progress_metadata(meta))
  end
end
