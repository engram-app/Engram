defmodule Engram.Release.IndexContract do
  @moduledoc """
  SQL phase 2 T2a's owner-run boot step (Engram#3045), the contract of the
  T1a indexes. `Engram.Release.migrate/0` runs it after the migrations (ledger
  `index_contract` v1, flag `index_contract`, default on, never fails boot:
  `Engram.Release.BootStep`). In order:

    1. The three drops of migration 20261217120000 (`DROP INDEX
       CONCURRENTLY`, no table lock). `notes_reconcile_due_v2` and
       `chunk_points_note_id_position_index` go only while their replacement
       (`notes_reconcile_due_v3`, `chunk_points_note_position_cover`) is
       valid; otherwise the step defers.
    2. `REINDEX INDEX CONCURRENTLY` of the two `*_link_keys_stale_index`es
       when over 1 MB (21.6 MB for 0 entries on prod). They are not dropped:
       the bookkeeping drain probes are served by them.
    3. The primary key swap of `name_terms` and `chunk_points` onto the T1a
       covering unique indexes, one table at a time: a combined
       `CHECK (key IS NOT NULL) NOT VALID`, then `VALIDATE` (no exclusive
       lock), so the swap's `SET NOT NULL` is proven by the check and does not
       scan the heap under ACCESS EXCLUSIVE (`chunk_points.point_id` is NOT
       NULL only through its key, which the swap drops). Then `DROP CONSTRAINT`
       plus `ADD CONSTRAINT <same name> PRIMARY KEY USING INDEX <cover>` in
       one `ALTER` (`BootStep.exclusive/5`, a 1 s lock wait: the table is hot).
       The covering index takes the key's name, so `name_terms_key_cover` and
       `chunk_points_point_id_cover` no longer exist afterwards. Nothing
       references either key (no foreign keys).

  Every statement is idempotent or guarded, so a deferred step resumes from
  any point. A rollback to T1 reads through the same indexes; below T1 plans
  are slower but correct.
  """

  alias Engram.Release.BootStep

  @migration_file "priv/repo/migrations/20261217120000_index_contract_drops.exs"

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

  @doc "The migration's `@statements`, in order."
  @spec statements() :: [String.t(), ...]
  def statements, do: BootStep.migration_statements(@migration_file)

  @doc "The primary key swaps, `[%{table, key, cover, cols}]`."
  def swaps, do: @swaps

  @doc "The statements that swap `swap`'s key onto its covering index, in order."
  @spec swap_statements(map()) :: [String.t(), ...]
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
    with :ok <- drop_old(session),
         :ok <- reindex(session) do
      Enum.reduce_while(@swaps, :ok, fn swap, :ok ->
        case swap(session, swap) do
          :ok -> {:cont, :ok}
          defer -> {:halt, defer}
        end
      end)
    end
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
      sql = "SELECT COALESCE(pg_relation_size(to_regclass($1)) > $2, false)"

      case one(session, sql, [index, @reindex_over_bytes]) do
        true -> halt_unless_ok(BootStep.exec(session, ["REINDEX INDEX CONCURRENTLY #{index}"]))
        false -> {:cont, :ok}
        {:defer, _} = defer -> {:halt, defer}
      end
    end)
  end

  defp halt_unless_ok(:ok), do: {:cont, :ok}
  defp halt_unless_ok(defer), do: {:halt, defer}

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
        :ok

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
    [add_check, validate, alter, drop_check] = swap_statements(swap)

    with :ok <- unless_check(session, swap, add_check),
         :ok <- BootStep.exec(session, [validate]),
         :ok <-
           BootStep.short_lock_wait(session, fn ->
             BootStep.exclusive(session, alter, name(), "swap #{swap.table}")
           end) do
      BootStep.exclusive(session, drop_check, name(), "drop check #{swap.table}")
    end
  end

  defp unless_check(session, %{table: t}, add_check) do
    sql =
      "SELECT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = to_regclass($1) AND conname = $2)"

    case one(session, sql, [t, "#{t}_key_not_null"]) do
      true -> :ok
      false -> BootStep.exclusive(session, add_check, name(), "add check #{t}")
      {:defer, _} = defer -> defer
    end
  end

  defp exists?(session, index), do: one(session, "SELECT to_regclass($1) IS NOT NULL", [index])

  defp valid?(session, index) do
    one(
      session,
      "SELECT COALESCE((SELECT indisvalid AND indisready AND indisunique FROM pg_index WHERE indexrelid = to_regclass($1)), false)",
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
