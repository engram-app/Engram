defmodule Engram.Release.IndexContract do
  @moduledoc """
  SQL phase 2 T2a's owner-run boot step (Engram#3045), the contract of the
  T1a indexes (the drops and the reindex; the key swap is `swap_keys/0`). `Engram.Release.migrate/0` runs it after the migrations (ledger
  `index_contract` v1, flag `index_contract`, default on, never fails boot:
  `Engram.Release.BootStep`). In order:

    1. The two drops of migration 20261221120000 (`DROP INDEX
       CONCURRENTLY`, no table lock). `notes_reconcile_due_v2` and
       `chunk_points_note_id_position_index` go only while their replacement
       (`notes_reconcile_due_v3`, `chunk_points_note_position_cover`) is
       valid; otherwise the step defers.
    2. `REINDEX INDEX CONCURRENTLY` of the two `*_link_keys_stale_index`es
       when over 1 MB (21.6 MB for 0 entries on prod). They are not dropped:
       the bookkeeping drain probes are served by them. A REINDEX that fails
       or times out leaves an INVALID `<index>_ccnew<n>` (or `_ccold<n>`) copy that every
       write still maintains; it is dropped at once, and any left by an
       earlier boot before the next attempt (as `BootStep.build_index/3`).

  The primary key swap of `name_terms` and `chunk_points` onto the T1a
  covering unique indexes is NOT a boot step: `swap_keys/0` runs it by hand
  in the quiet window (`bin/engram eval "Engram.Release.IndexContract.swap_keys()"`,
  eval not rpc: it needs the owner credential), as its own ledger
  `index_key_swap` v1 with a 120 s statement timeout, because the validation
  scans the heap (an estimated 4 to 12 s on prod, too close to the boot cap).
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
  resumes from any point. A rollback to T1 reads through the same indexes; below T1 plans
  are slower but correct.
  """

  alias Engram.Release.BootStep

  @migration_file "priv/repo/migrations/20261221120000_index_contract_drops.exs"

  @replacements %{
    "notes_reconcile_due_v2" => "notes_reconcile_due_v3",
    "chunk_points_note_id_position_index" => "chunk_points_note_position_cover"
  }

  @reindex ~w(note_links_link_keys_stale_index attachments_link_keys_stale_index)
  @reindex_over_bytes 1_048_576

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

  @doc "The ledger name."
  def name, do: "index_contract"

  @doc "The step, for `Engram.Release.boot_steps/0`."
  @spec step() :: BootStep.t()
  def step, do: %BootStep{name: name(), version: 1, flag: :index_contract, apply: &contract/1}

  @swap_statement_ms 120_000
  @swap_budget_ms 300_000

  @doc "The key swap step (ledger `index_key_swap`), run by `swap_keys/0`."
  @spec swap_step() :: BootStep.t()
  def swap_step do
    %BootStep{
      name: "index_key_swap",
      version: 1,
      flag: :index_contract,
      apply: &swap_all/1,
      max_statement_ms: @swap_statement_ms
    }
  end

  @doc """
  The one-off key swap, for the quiet window: `bin/engram eval
  "Engram.Release.IndexContract.swap_keys()"`. Returns `[{"index_key_swap",
  :done | :deferred | :skipped | :disabled | :busy}]`; a deferred run is safe
  to repeat (it resumes). Needs the T1a covering indexes (run after the
  release's boot has built them).
  """
  @spec swap_keys() :: [{String.t(), BootStep.result()}]
  def swap_keys, do: Engram.Release.run_owner_steps([swap_step()], budget_ms: @swap_budget_ms)

  @doc """
  `swap_keys/0` on `repo` (a migrator-credential repo), for tests.
  """
  @spec swap_keys(module()) :: BootStep.result()
  def swap_keys(repo) do
    [{_, result}] = BootStep.run_all(repo, [swap_step()], budget_ms: @swap_budget_ms)
    result
  end

  @doc "The migration's `@statements`, in order."
  @spec statements() :: [String.t(), ...]
  def statements, do: BootStep.migration_statements(@migration_file)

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
    with :ok <- drop_old(session), do: reindex(session)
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

  defp reindex(session) do
    Enum.reduce_while(@reindex, :ok, fn index, :ok ->
      # An earlier boot's leftover goes first, whatever the size now.
      with :ok <- drop_ccnew(session, index, []),
           :ok <- reindex_if_large(session, index) do
        {:cont, :ok}
      else
        defer -> {:halt, defer}
      end
    end)
  end

  defp reindex_if_large(session, index) do
    sql = "SELECT COALESCE(pg_relation_size(to_regclass($1)) > $2, false)"

    case one(session, sql, [index, @reindex_over_bytes]) do
      true -> reindex_one(session, index)
      false -> :ok
      {:defer, _} = defer -> defer
    end
  end

  defp reindex_one(session, index) do
    case BootStep.exec(session, ["REINDEX INDEX CONCURRENTLY #{index}"]) do
      :ok ->
        :ok

      defer ->
        _ = drop_ccnew(session, index, cleanup: true)
        defer
    end
  end

  # The INVALID copies a failed `REINDEX CONCURRENTLY` of `index` leaves
  # (`<index>_ccnew`, `<index>_ccnew1`, ..., or `_ccold` when it failed
  # after the swap): writes keep maintaining them.
  defp drop_ccnew(session, index, opts) do
    case BootStep.query(
           session,
           """
           SELECT c.relname FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
           JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE n.nspname = 'public' AND NOT i.indisvalid AND c.relname ~ $1
           """,
           ["^" <> index <> "_cc(new|old)[0-9]*$"],
           opts
         ) do
      {:ok, %{rows: rows}} ->
        BootStep.exec(
          session,
          Enum.map(rows, fn [n] -> "DROP INDEX CONCURRENTLY IF EXISTS #{n}" end),
          opts
        )

      {:error, e} ->
        {:defer, e}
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
