defmodule Engram.Workers.ToolFolderCleanup do
  @moduledoc """
  Deletes the empty folders already stored under a name only tools use
  (`Engram.Folders.ToolFolders`), and EVERY empty folder of a vault that holds
  more than its plan's folder limit (Todd, 2027-01-01), once per flip of the
  flags-only `tool_folder_cleanup` key: `dry_run` counts, `on` deletes, `off`
  (the default) forgets the run. A create refuses both since 2026-12-23.

  A vault is over its limit or not when its turn comes. One that fails half way
  and is under the limit by the next walk keeps the rest of its empty folders.

  Folders only, never a note or file: one that holds any, at any depth, and
  the folders above it stay (`kept`). The delete is a soft one stamped with
  the logged `op_id`, so `Engram.Folders.restore_op/3` undoes it per vault.

  ## Old plugins

  A plugin below `safe_plugin/0` trashes, on the user's disk, a folder the
  server stops listing when Obsidian shows it empty, and Obsidian shows a folder
  full of `.js` files as empty. Later ones look at the disk first. So while the
  plugin floor this release was built with admits an older one, `on` first
  raises the minimum of each owner it would delete for
  (`Engram.Admin.ClientLocks.require_plugin/4`, no expiry: the delete has none)
  and leaves the vault (`waiting`). The next tick's walk deletes, once every
  node must have seen the new minimum. Nobody else's plugin is refused.

  A release without `require_plugin/4` ignores that minimum, so the rollback
  floor has to be at the first one that holds it before `on`
  (`docs/context/service-flags.md`).

  ## Known limits

  A vault whose folders with notes or files alone pass the limit stays over it.
  A new note in a folder this run removed is then refused
  (`:folders_cap_reached`), where the empty folder took it before.

  A cron tick (:02 of the hours in `config.exs`) starts it, one at a time
  fleet-wide. A run cut short (deploy, timeout) goes on after the last vault it
  finished, under the same `op_id`. A run in which a vault failed is walked
  again by the next ticks, three walks at most; `waiting` is no failure. Loki: `tool folder cleanup`:
  `started`, a line per vault that holds any, then `done` or `stopped` with the
  totals, all with the `op_id`.
  """
  use Oban.Worker,
    queue: :crdt_backfill,
    priority: 3,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Admin.ClientLocks
  alias Engram.{Crypto, DataMigration, Folders, PluginVersion, Repo, ServiceConfig}
  alias Engram.Crypto.HMAC
  alias Engram.Folders.{Folder, Rows, ToolFolders}
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.NoteScan
  alias Engram.Vaults.Vault

  require Logger

  @cursor "tool_folder_cleanup"
  @page 50
  # Folders per transaction: each holds the vault's write lock, and one
  # `node_modules` can hold 56k. ~2k rows a second.
  @rows 1_000
  @walks 3
  @zero %{"vaults" => 0, "removed" => 0, "kept" => 0, "failed" => 0, "waiting" => 0}
  # What the logs call a folder with no tool's name: never the user's own.
  @over_limit "over-limit"
  # The first plugin release that lists the disk before it trashes a folder the
  # server dropped, whatever its name (Engram-obsidian#853).
  @safe_plugin "1.47.0"

  @doc "The lowest plugin version `on` may delete beside."
  @spec safe_plugin() :: String.t()
  def safe_plugin, do: @safe_plugin

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(30)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: tick()

  @doc "One cron tick. Options are for tests: `safe_plugin:`, `rows:`."
  @spec tick(keyword()) :: :ok | {:cancel, atom()}
  def tick(opts \\ []) do
    mode = ServiceConfig.get(:tool_folder_cleanup, "off")

    case {mode, Cursor.get(@cursor)} do
      {mode, %{"mode" => mode, "state" => "done"}} -> :ok
      {mode, %{"mode" => mode} = run} -> run |> with_all_totals() |> start(opts)
      {mode, _other} when mode in ["dry_run", "on"] -> start(new_run(mode), opts)
      {_off, nil} -> :ok
      {_off, _run} -> Cursor.reset(@cursor)
    end
  end

  # A run an older release began has fewer of them.
  defp with_all_totals(run), do: Map.update!(run, "totals", &Map.merge(@zero, &1))

  defp new_run(mode) do
    %{
      "mode" => mode,
      "state" => "running",
      "op_id" => Ecto.UUID.generate(),
      "walks" => 1,
      "after" => nil,
      "totals" => @zero
    }
  end

  defp start(run, opts) do
    case NoteScan.guard() do
      :ok ->
        :ok = Cursor.put(@cursor, run)
        # First, so a run stopped or lost at any later point can be undone.
        log("started", run, %{}, [])
        run |> walk(opts) |> finish()

      {:error, reason} ->
        Logger.error(
          "tool folder cleanup cannot run",
          Metadata.with_category(:error, :data, reason: reason)
        )

        {:cancel, reason}
    end
  end

  # `{:ended | :stopped, run}`. A flag moved mid-run stops it: the next tick
  # reads the new value.
  defp walk(run, opts) do
    case page(run["after"]) do
      [] ->
        {:ended, run}

      rows ->
        rows
        |> Enum.reduce_while({:next, run}, fn {user, vault, id}, {:next, run} ->
          if ServiceConfig.get(:tool_folder_cleanup, "off") == run["mode"],
            do: {:cont, {:next, step(run, user, vault, id, opts)}},
            else: {:halt, {:stopped, run}}
        end)
        |> case do
          {:next, run} ->
            :ok = Cursor.put(@cursor, run)
            walk(run, opts)

          stopped ->
            stopped
        end
    end
  end

  # Saved after each vault that held any, and each page (`walk/2`).
  defp step(run, user, vault, id, opts) do
    counts = clean(run, user, vault, id, opts)
    run = %{run | "after" => id, "totals" => add(run["totals"], counts)}
    if counts != %{}, do: :ok = Cursor.put(@cursor, run)
    run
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
  defp clean(run, user, vault, id, opts) do
    case NoteScan.safe(fn -> clean_vault(run, user, vault, opts) end) do
      {:error, _reason} ->
        Logger.warning(
          "tool folder cleanup vault failed",
          Metadata.with_category(:warning, :data,
            op_id: run["op_id"],
            vault_id: HMAC.hash_id(to_string(id))
          )
        )

        %{"failed" => 1}

      counts ->
        counts
    end
  end

  defp clean_vault(run, %User{} = user, %Vault{} = vault, opts) do
    over? = over_limit?(user, vault)

    case rows(user, vault, over?) do
      [] ->
        %{}

      rows ->
        counts = run |> clean_rows(user, vault, rows, over?, opts) |> Map.put("vaults", 1)
        why = rows |> Map.new(& &1.root) |> Map.values() |> Enum.frequencies()
        log("vault", run, counts, vault_id: HMAC.hash_id(to_string(vault.id)), why: said(why))
        counts
    end
  end

  defp clean_vault(_run, _user, _vault, _opts), do: {:error, :owner_missing}

  defp over_limit?(user, vault) do
    cap = Folders.cap(user)
    cap != nil and Repo.with_tenant!(user.id, fn -> Rows.over_cap?(user.id, vault.id, cap) end)
  end

  defp clean_rows(%{"mode" => "dry_run"}, user, vault, rows, _over?, opts),
    do: count(user, vault, rows, opts)

  # No plugin that would trash the folders on disk can connect as `user` once
  # `remove/6` runs. An owner with nothing to delete is not asked to update, and
  # nothing is deleted for them: a folder emptied since the count waits for a
  # later run.
  defp clean_rows(%{"mode" => "on"} = run, user, vault, rows, over?, opts) do
    safe = Keyword.get(opts, :safe_plugin, @safe_plugin)

    if PluginVersion.below?(PluginVersion.compiled_minimum(), safe) do
      case count(user, vault, rows, opts) do
        %{"removed" => 0} = counts ->
          counts

        _some ->
          {:ok, state} = ClientLocks.require_plugin(user.id, safe, "folder cleanup", by: @cursor)

          if state == :settled,
            do: remove(run, user, vault, rows, over?, opts),
            else: %{"waiting" => 1}
      end
    else
      remove(run, user, vault, rows, over?, opts)
    end
  end

  # The live folders that are or are in a tool folder; all of them in a vault
  # over its limit. `root` is `ToolFolders.root/1`, or the folder itself as
  # `@over_limit`: the name in it is never a user's.
  # `holds_unreadable?`: a live folder whose name does not open sits in it. That
  # one is not listed, and the delete keeps the folders above it.
  defp rows(user, vault, over?) do
    {:ok, dek} = Crypto.get_dek(user)
    rows = Repo.with_tenant!(user.id, fn -> Rows.live_rows(user.id, vault.id) end)

    tree = Rows.decrypt_tree(dek, rows)
    read = MapSet.new(tree, & &1.id)
    above_unreadable = for r <- rows, r.id not in read, into: MapSet.new(), do: r.parent_id

    for f <- tree,
        root = ToolFolders.root(f.path) || (over? && {f.path, @over_limit}),
        do: %{
          id: f.id,
          parent_id: f.parent_id,
          root: root,
          holds_unreadable?: f.id in above_unreadable,
          depth: length(String.split(f.path, "/"))
        }
  end

  # A page of ids at a time, as `on` deletes: one read of a whole
  # `node_modules` held about 14 KB a folder (staging, 2026-12-24).
  defp count(user, vault, rows, opts) do
    unreadable = for r <- rows, r.holds_unreadable?, into: MapSet.new(), do: r.id

    filled =
      rows
      |> Enum.map(& &1.id)
      |> Enum.chunk_every(Keyword.get(opts, :rows, @rows))
      |> Enum.reduce(unreadable, fn ids, acc ->
        MapSet.union(
          acc,
          Repo.with_tenant!(user.id, fn -> Rows.filled(user, vault.id, ids) end)
        )
      end)

    held = Rows.with_ancestors(filled, Map.new(rows, &{&1.id, &1.parent_id}))
    kept = Enum.count(rows, &MapSet.member?(held, &1.id))
    %{"removed" => length(rows) - kept, "kept" => kept}
  end

  # Deepest first, so a folder's own are gone when its turn comes. A page is
  # one depth: two rows of a chain never share a transaction.
  defp remove(%{"op_id" => op_id}, user, vault, rows, over?, opts) do
    match? = if over?, do: fn _path -> true end, else: &ToolFolders.in_tool_folder?/1

    pages =
      rows
      |> Enum.group_by(& &1.depth, & &1.id)
      |> Enum.sort(:desc)
      |> Enum.flat_map(fn {_depth, ids} ->
        Enum.chunk_every(ids, Keyword.get(opts, :rows, @rows))
      end)

    remove_pages(pages, 0, length(rows), fn ids ->
      Repo.with_tenant!(user.id, fn ->
        Rows.soft_delete_bare(user, vault.id, ids, op_id, match?)
      end)
    end)
  end

  defp remove_pages([], removed, all, _delete),
    do: %{"removed" => removed, "kept" => all - removed}

  # A page that fails ends the vault for this walk. The pages before it are
  # gone, so they are counted, and the vault's line names it for an undo.
  defp remove_pages([ids | rest], removed, all, delete) do
    case NoteScan.safe(fn -> delete.(ids) end) do
      {:error, _reason} -> %{"removed" => removed, "failed" => 1}
      n -> remove_pages(rest, removed + n, all, delete)
    end
  end

  defp add(a, b), do: Map.merge(a, b, fn _key, x, y -> x + y end)

  defp finish({:stopped, run}), do: log("stopped", run, run["totals"], [])

  defp finish({:ended, %{"totals" => %{"failed" => n, "waiting" => w}, "walks" => walks} = run})
       when w > 0 or (n > 0 and walks < @walks) do
    log("walk ended, waiting or failed vaults are tried again", run, run["totals"], [])
    walks = if n > 0, do: walks + 1, else: walks
    # The next walk counts vaults and kept rows again; what `on` removed stays.
    removed = if run["mode"] == "on", do: run["totals"]["removed"], else: 0
    totals = %{@zero | "removed" => removed}
    Cursor.put(@cursor, %{run | "after" => nil, "walks" => walks, "totals" => totals})
  end

  defp finish({:ended, run}) do
    log("done", run, run["totals"], [])
    Cursor.put(@cursor, %{run | "state" => "done"})
  end

  defp log(what, run, counts, meta) do
    Logger.info(
      String.trim("tool folder cleanup #{what} #{said(counts)}"),
      DataMigration.progress_metadata([mode: run["mode"], op_id: run["op_id"]] ++ meta)
    )
  end

  defp said(counts),
    do: counts |> Enum.sort() |> Enum.map_join(" ", fn {k, n} -> "#{k}=#{n}" end)
end
