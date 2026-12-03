defmodule Engram.LegacyNullRefs do
  @moduledoc """
  Lifts `notes_live_folder_ref_check` (release Q3) for one test, so it can
  seed a LIVE note with a NULL `folder_ref_id`: a row an earlier release
  wrote (a root note before root writes, a drift row), or one a folder
  row's death NULLs (`folders_release_refs`, `folder_ref_live_only`). The
  NOT VALID check leaves such rows in place until it is validated, and the
  drift readers, the drain and the ledgers still handle them, so their
  tests need them.

  `async: false` modules only: the drop holds ACCESS EXCLUSIVE on `notes`.
  """

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Repo

  @name "notes_live_folder_ref_check"

  @doc """
  Sandboxed test: the drop runs in the test's sandbox transaction and rolls
  back with it. Call before the write that NULLs a live note's reference.
  """
  def allow! do
    Repo.query!("ALTER TABLE notes DROP CONSTRAINT IF EXISTS #{@name}")
    :ok
  end

  @doc """
  Test on real connections (committed fixtures): the drop commits, and
  `on_exit` puts the check back as the catalog held it (the migration's
  text, NOT VALID), so no later test runs without it. `:unboxed` for a
  sandboxed test that commits through `Sandbox.unboxed_run/2`; `:real` for
  one checked out with `sandbox: false` (`Engram.CheckpointInterleave`).
  """
  def allow_committed!(mode) do
    run = runner(mode)

    check =
      run.(fn ->
        %{rows: [[check]]} =
          Repo.query!(
            "SELECT pg_get_constraintdef(oid) FROM pg_constraint " <>
              "WHERE conrelid = 'notes'::regclass AND conname = $1",
            [@name]
          )

        Repo.query!("ALTER TABLE notes DROP CONSTRAINT #{@name}")
        check
      end)

    ExUnit.Callbacks.on_exit(fn ->
      run.(fn -> Repo.query!("ALTER TABLE notes ADD CONSTRAINT #{@name} #{check}") end)
    end)

    :ok
  end

  defp runner(:unboxed), do: &Sandbox.unboxed_run(Repo, &1)

  defp runner(:real) do
    fn fun ->
      Engram.CheckpointInterleave.checkout_real!()
      fun.()
    end
  end
end
