defmodule Engram.Release.OwnerOneoff do
  @moduledoc """
  The one-off commands that need the table owner (the migrator login):
  `entrypoint.sh <command>` runs `main/1` as its own eval in a one-off ECS
  task, then exits. No migrations, no app. An engram-infra workflow starts the
  task when a reviewed flags PR changes the command's flag; ECS Exec and a
  hand-run `eval` are never needed.

  A command is a module with this behaviour: `oneoff/1` gets the repo started
  on the migrator login and returns the exit code. Adding one means an entry
  in `@commands` and its name in `entrypoint.sh` (entrypoint_test.exs runs
  every name).
  """

  alias Engram.Release.BootStep

  require Logger

  @commands %{
    "notes-repack" => Engram.Release.NotesRepack,
    "index-window" => Engram.Release.IndexWindow
  }

  @doc "Runs the command on `repo` and returns the task's exit code."
  @callback oneoff(repo :: module()) :: 0 | 1

  @doc "The command names `entrypoint.sh` accepts."
  @spec commands() :: [String.t()]
  def commands, do: Map.keys(@commands)

  @doc "The eval entry: starts the repo on the migrator login, runs, halts."
  @spec main(String.t()) :: no_return()
  def main(command) do
    module = Map.fetch!(@commands, command)
    _ = Application.load(:engram)
    {:ok, _} = Application.ensure_all_started([:req, :ex_aws, :sweet_xml])
    repo = Engram.Repo

    Application.put_env(
      :engram,
      repo,
      Engram.Release.migrator_config(Application.get_env(:engram, repo, []))
    )

    {:ok, code, _} = Ecto.Migrator.with_repo(repo, &module.oneoff/1, pool_size: 3)
    # System.halt/1 does not wait for the log handler: without the flush the
    # exit line was lost (staging table Q1 row 8).
    Logger.flush()
    System.halt(code)
  end

  @doc """
  One read of the flags source, as `{source, values}` with `values` in the
  order of `keys`: `true`, `false`, `:absent` or `:unreadable`.
  """
  @spec read_flags([atom()]) :: {String.t(), [boolean() | :absent | :unreadable]}
  def read_flags(keys) do
    case BootStep.read_flags() do
      {:ok, source, flags} -> {source, Enum.map(keys, &Map.get(flags, &1, :absent))}
      :none -> {"none", Enum.map(keys, fn _ -> :absent end)}
      {:error, source, _reason} -> {source, Enum.map(keys, fn _ -> :unreadable end)}
    end
  end
end
