defmodule Engram.Release.DisplayContract do
  @moduledoc """
  SQL phase 2 T4d's owner-run boot step (Engram#3054): drops the retired
  sealed copy of chunk text on `chunk_points` and its partial index, with the
  statements of migration 20270101120100 (this module parses the file, it
  never loads it, and `lib/` never names the column).

  An `Engram.Release.BootStep` (ledger and flag `display_contract`, never
  fails boot). On when the flag is absent; off when the flags source cannot
  be read, because the next boot cannot undo a drop. No release at or above
  the rollback floor names the column (`floor_test.exs`).

  It refuses, and drops nothing, when:

    * some row holds the copy but no `slice_sum`: that copy is the only chunk
      text stored for it. The next index of its note clears it;
    * the check cannot see every tenant (no maintenance credential, and FORCE
      RLS filters the migrator): it would read zero rows and pass;
    * the check does not finish in the boot budget. It reads each row that
      holds a copy, so on a large install time it read-only before the
      release.

  A refusal leaves the ledger open and the next boot tries again. Nothing
  writes the copy, so a row cannot start to need it after the check. The drop
  is catalog only; `chunk_points` is hot, so its lock wait is 1 s, retried
  (`BootStep.exclusive/5`), then deferred.
  """

  alias Engram.Release.BootStep

  @migration_file "priv/repo/migrations/20270101120100_drop_chunk_points_display_ct_drops.exs"

  @doc "The ledger name."
  def name, do: "display_contract"

  @doc "The step, for `Engram.Release.boot_steps/0`."
  @spec step() :: BootStep.t()
  def step do
    %BootStep{
      name: name(),
      version: 1,
      flag: :display_contract,
      on_unreadable: false,
      apply: &contract/1
    }
  end

  defp contract(session) do
    [present, unchecked, drop] = BootStep.migration_statements(@migration_file)

    case BootStep.query(session, present) do
      {:ok, %{rows: [[true]]}} ->
        with :ok <- every_row_checked(session, unchecked) do
          BootStep.short_lock_wait(session, fn ->
            BootStep.exclusive(session, drop, name(), "drop")
          end)
        end

      # A rerun whose drop committed but whose ledger write did not.
      {:ok, %{rows: [[false]]}} ->
        :ok

      {:error, e} ->
        {:defer, e}
    end
  end

  defp every_row_checked(session, unchecked) do
    if BootStep.sees_every_tenant?(session, "chunk_points") do
      case BootStep.cross_tenant(session, & &1.query!(unchecked).rows) do
        {:ok, [[false]]} -> :ok
        {:ok, [[true]]} -> {:defer, :rows_without_checksum}
        {:error, e} -> {:defer, e}
      end
    else
      {:defer, :rls_filters_migrator}
    end
  end
end
