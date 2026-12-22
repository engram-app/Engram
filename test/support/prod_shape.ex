defmodule Engram.ProdShape do
  @moduledoc """
  Brings the test database to the schema shape prod runs on (#3048):

    * release P's `notes.path_*` contract and release R5's `chunks` drop,
      which `mix engram.migrate` holds back under `:contract_floors`
      `:hold` (config/test.exs);
    * `notes_name_live`, built in prod and off by default on a fresh install;
    * no PUBLIC privilege on `public`: the PG18 wipe recreated prod's schema
      with grants to named roles only (#3096).

  A suite that needs an older shape restores it itself and puts this one back
  (`recontract!/1`). Runs before the app and the sandbox start.
  """
  alias Engram.DataMigrations
  alias Engram.Release.{BootStep, ChunksContract, NotesPathContract, NotesPathExpand}

  @contracts [NotesPathContract, ChunksContract]

  @spec apply!(module()) :: :ok
  def apply!(repo) do
    repo.query!("REVOKE ALL ON SCHEMA public FROM PUBLIC")

    :ok = recontract!(repo, NotesPathExpand)

    floors = Application.fetch_env!(:engram, :contract_floors)
    Application.put_env(:engram, :contract_floors, :assume)
    # The name ledgers the path drop waits for. Removed again afterwards:
    # config/test.exs already answers "done" for the code that reads them.
    opened = for {n, v} <- NotesPathContract.prior(), not DataMigrations.done?(n, v), do: {n, v}
    Enum.each(opened, fn {n, v} -> :ok = DataMigrations.mark_done(n, v) end)

    try do
      results = BootStep.run_all(repo, Enum.map(@contracts, & &1.step()))

      unless Enum.all?(results, fn {_, r} -> r in [:done, :skipped] end) do
        raise "test DB is not on prod's schema shape: #{inspect(results)}"
      end

      :ok
    after
      Application.put_env(:engram, :contract_floors, floors)

      # `done?/2` cached these in this VM, which the suite goes on to use.
      # Erased here, not with `reset_cache/0`: that also calls a process of
      # the app, which has not started yet.
      Enum.each(opened, fn {n, v} ->
        repo.query!("DELETE FROM data_migrations WHERE name = $1", [n])
        :persistent_term.erase({DataMigrations, n, v})
      end)
    end
  end

  @doc """
  Raises unless `notes_name_live` is still there and valid. Run after the
  suite: a test that drops it for good leaves every later one accepting a
  second live note at one folder and name, and nothing else notices.
  """
  @spec assert_name_guard!(module()) :: :ok
  def assert_name_guard!(repo) do
    case BootStep.index_state(%{repo: repo}, NotesPathExpand.unique_index()) do
      :valid ->
        :ok

      state ->
        raise "a test left #{NotesPathExpand.unique_index()} #{state}: restore it with " <>
                "Engram.ProdShape.recontract!(repo, Engram.Release.NotesPathExpand)"
    end
  end

  @doc """
  Re-applies one contract's DDL after a suite restored the older shape.
  Idempotent. `repo` must be outside the sandbox (CONCURRENTLY).
  """
  @spec recontract!(module(), module()) :: :ok
  def recontract!(repo, NotesPathExpand) do
    repo.query!(
      "CREATE UNIQUE INDEX IF NOT EXISTS #{NotesPathExpand.unique_index()} " <>
        NotesPathExpand.unique_on()
    )

    :ok
  end

  def recontract!(repo, NotesPathContract),
    do: Enum.each(NotesPathContract.statements(), &repo.query!/1)

  def recontract!(repo, ChunksContract) do
    {_copy, _left, drops} = ChunksContract.split(ChunksContract.statements())
    Enum.each(drops, &repo.query!/1)
  end
end
