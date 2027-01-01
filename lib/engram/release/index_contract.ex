defmodule Engram.Release.IndexContract do
  @moduledoc """
  SQL phase 2 T2a's owner-run boot step (Engram#3045), the contract of the
  T1a indexes: the drops at boot, the key swap in the index window (`swap_keys/1`).
  `Engram.Release.migrate/0` runs the step after the migrations (ledger
  `index_contract` v2, flag `index_contract`, never fails boot:
  `Engram.Release.BootStep`). On when the flag is absent; off when the flags
  source cannot be read, because the next boot cannot undo a drop.

  The step is the drops of migrations 20261222150000 and (version 2, T4b,
  Engram#3054) 20270101120000 (`DROP INDEX CONCURRENTLY`, no table lock).
  `notes_reconcile_due_v2`, `chunk_points_note_id_position_index` and
  `notes_folder_live` go only while their replacement
  (`notes_reconcile_due_v3`, `chunk_points_note_position_cover`,
  `notes_folder_ref_live_id`) is valid; otherwise the step defers. Version 2
  reruns version 1's drops, which are no-ops once done.

  The `*_link_keys_stale_index`es are not dropped (the bookkeeping drain
  probes are served by them); the W1 window reindexes them
  (`entrypoint.sh index-window`, Engram#3147).

  The primary key swap of `name_terms` and `chunk_points` onto the T1a
  covering unique indexes is NOT a boot step: `swap_keys/1` runs it in the
  quiet window, with a 120 s statement timeout, because the validation scans
  the heap (an estimated 4 to 12 s on prod, too close to the boot cap).
  Per table: a combined `CHECK (key IS NOT NULL) NOT VALID`, then `VALIDATE`
  (no exclusive lock), so the swap's `SET NOT NULL` is proven by the check
  and does not scan under ACCESS EXCLUSIVE (`chunk_points.point_id` is NOT
  NULL only through its key, which the swap drops). Then `DROP CONSTRAINT`
  plus `ADD CONSTRAINT <same name> PRIMARY KEY USING INDEX <cover>` in one
  `ALTER`, then the check is dropped. Adding and dropping the check and the
  swap take ACCESS EXCLUSIVE, so each runs under `BootStep.exclusive/5` with
  a 1 s lock wait (the tables are hot). The covering index takes the key's
  name, so `name_terms_key_cover` and `chunk_points_point_id_cover` no longer
  exist afterwards. Nothing references either key (no foreign keys).

  Every statement is idempotent or guarded, so a deferred step (either one)
  resumes from any point. A rollback to T1 reads through the same indexes;
  below T1 plans are slower but correct.
  """

  alias Engram.Release.BootStep

  @migration_files [
    "priv/repo/migrations/20261222150000_index_contract_drops.exs",
    "priv/repo/migrations/20270101120000_drop_notes_folder_live_drops.exs"
  ]

  @replacements %{
    "notes_reconcile_due_v2" => "notes_reconcile_due_v3",
    "chunk_points_note_id_position_index" => "chunk_points_note_position_cover",
    "notes_folder_live" => "notes_folder_ref_live_id"
  }

  @swaps [
    %{
      table: "name_terms",
      key: "name_terms_pkey",
      cover: "name_terms_key_cover",
      cols: ~w(vault_id dim ref_kind ref_id)
    },
    %{
      table: "chunk_points",
      key: "chunk_points_pkey",
      cover: "chunk_points_point_id_cover",
      cols: ~w(point_id)
    }
  ]

  @swap_name "index_key_swap"
  @swap_statement_ms 120_000
  @swap_budget_ms 300_000

  @doc "The ledger name."
  def name, do: "index_contract"

  @doc "The step, for `Engram.Release.boot_steps/0`."
  @spec step() :: BootStep.t()
  def step do
    %BootStep{
      name: name(),
      version: 2,
      flag: :index_contract,
      on_unreadable: false,
      apply: &contract/1
    }
  end

  @doc """
  The key swap, on `repo` (a migrator-credential repo), for the quiet window:
  the second step of the index window (Engram#3147), never a boot step.
  `{:defer, reason}` is safe to repeat (it resumes). Needs the T1a covering
  indexes (the release's boot builds them).
  """
  @spec swap_keys(module()) :: :ok | {:defer, term()}
  def swap_keys(repo) do
    session = %{
      repo: repo,
      deadline: System.monotonic_time(:millisecond) + @swap_budget_ms,
      max_statement_ms: @swap_statement_ms
    }

    case BootStep.in_session(repo, @swap_name, session, &swap_all/1) do
      :busy -> {:defer, :busy}
      result -> result
    end
  end

  @doc "The migrations' `@statements`, in order."
  @spec statements() :: [String.t(), ...]
  def statements, do: Enum.flat_map(@migration_files, &BootStep.migration_statements/1)

  @doc "The primary key swaps, `[%{table, key, cover, cols}]`."
  def swaps, do: @swaps

  @doc "The statements that swap `swap`'s key onto its covering index, in order."
  @spec swap_statements(%{
          table: String.t(),
          key: String.t(),
          cover: String.t(),
          cols: [String.t()]
        }) ::
          [String.t(), ...]
  def swap_statements(%{table: t, key: key, cover: cover, cols: cols}) do
    check = "#{t}_key_not_null"
    not_null = Enum.map_join(cols, " AND ", &"#{&1} IS NOT NULL")

    [
      "ALTER TABLE #{t} ADD CONSTRAINT #{check} CHECK (#{not_null}) NOT VALID",
      "ALTER TABLE #{t} VALIDATE CONSTRAINT #{check}",
      "ALTER TABLE #{t} DROP CONSTRAINT #{key}, ADD CONSTRAINT #{key} PRIMARY KEY USING INDEX #{cover}",
      "ALTER TABLE #{t} DROP CONSTRAINT IF EXISTS #{check}"
    ]
  end

  defp contract(session) do
    drop_old(session)
  end

  defp swap_all(session) do
    Enum.reduce_while(@swaps, :ok, fn swap, :ok ->
      case swap(session, swap) do
        :ok -> {:cont, :ok}
        defer -> {:halt, defer}
      end
    end)
  end

  defp drop_old(session) do
    Enum.reduce_while(statements(), :ok, fn sql, :ok ->
      [_, index] = Regex.run(~r/IF EXISTS (\w+)$/, sql)

      with :ok <- replacement_ready(session, index),
           :ok <- BootStep.exec(session, [sql]) do
        {:cont, :ok}
      else
        defer -> {:halt, defer}
      end
    end)
  end

  defp replacement_ready(session, index) do
    cover = @replacements[index]

    case cover && exists?(session, index) do
      true -> if valid?(session, cover), do: :ok, else: {:defer, {:replacement_not_valid, cover}}
      {:defer, _} = defer -> defer
      _ -> :ok
    end
  end

  defp swap(session, %{table: t, key: key, cover: cover} = swap) do
    case one(
           session,
           """
           SELECT i.indnatts > i.indnkeyatts FROM pg_constraint c
           JOIN pg_index i ON i.indexrelid = c.conindid
           WHERE c.conrelid = to_regclass($1) AND c.conname = $2 AND c.contype = 'p'
           """,
           [t, key]
         ) do
      true ->
        drop_check(session, swap)

      nil ->
        {:defer, {:no_primary_key, key}}

      false ->
        if valid?(session, cover),
          do: do_swap(session, swap),
          else: {:defer, {:cover_missing, cover}}

      {:defer, _} = defer ->
        defer
    end
  end

  defp do_swap(session, swap) do
    [add_check, validate, alter, _drop_check] = swap_statements(swap)

    with :ok <- unless_check(session, swap, add_check),
         :ok <- BootStep.exec(session, [validate]),
         :ok <- hot_exclusive(session, alter, "swap #{swap.table}") do
      drop_check(session, swap)
    end
  end

  # After the swap, and on a rerun whose swap is already done: a check a
  # deferred earlier run left behind (the drop timed out) is dropped too.
  defp drop_check(session, %{table: t} = swap) do
    case check?(session, t) do
      true -> hot_exclusive(session, List.last(swap_statements(swap)), "drop check #{t}")
      false -> :ok
      {:defer, _} = defer -> defer
    end
  end

  defp unless_check(session, %{table: t}, add_check) do
    case check?(session, t) do
      true -> :ok
      false -> hot_exclusive(session, add_check, "add check #{t}")
      {:defer, _} = defer -> defer
    end
  end

  defp check?(session, t) do
    sql =
      "SELECT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = to_regclass($1) AND conname = $2)"

    one(session, sql, [t, "#{t}_key_not_null"])
  end

  # ACCESS EXCLUSIVE on a hot table: a 1 s lock wait, so a busy table costs
  # a deferral, not a 5 s stall of every read queued behind the wait.
  defp hot_exclusive(session, sql, what),
    do:
      BootStep.short_lock_wait(session, fn -> BootStep.exclusive(session, sql, name(), what) end)

  defp exists?(session, index), do: one(session, "SELECT to_regclass($1) IS NOT NULL", [index])

  defp valid?(session, index) do
    one(
      session,
      "SELECT COALESCE((SELECT indisvalid AND indisready FROM pg_index WHERE indexrelid = to_regclass($1)), false)",
      [index]
    ) == true
  end

  # The first column of the first row, or `{:defer, error}` on a failed query.
  defp one(session, sql, params) do
    case BootStep.query(session, sql, params) do
      {:ok, %{rows: [[v]]}} -> v
      {:ok, %{rows: []}} -> nil
      {:error, e} -> {:defer, e}
    end
  end
end
