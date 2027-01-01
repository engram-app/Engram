defmodule Engram.Workers.BodyKeepRun do
  @moduledoc """
  Runs `Engram.Notes.BodyKeep` over every note, once per flip of the
  flags-only `body_keep` key (#3035): `dry_run` counts what `on` would copy
  into version history, `off` (the default) stops and forgets a run.

  The run is `Engram.Notes.NoteRun`'s; its tick is :30 of every even hour
  but 10 (UTC). A hop killed half way walks its notes again: what it had copied then
  counts as `already_saved`, not `saved`, and nothing is copied twice.

  Loki: `body keep started`, `body keep progress` (each hop), then `body keep
  done` or `body keep stopped`, with `mode` and the counts. Never a text,
  title, path or raw id.
  """
  use Oban.Worker,
    queue: :crdt_backfill,
    priority: 3,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Notes.{BodyKeep, NoteRun}

  @run %{flag: :body_keep, event: [:engram, :notes, :body_keep], walk: BodyKeep}

  @doc "The measurements of `[:engram, :notes, :body_keep]`, each a gauge."
  @spec measurements() :: [atom(), ...]
  def measurements, do: NoteRun.measurements(BodyKeep)

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: run()

  @doc false
  # Options are `NoteWalk.advance/4`'s, plus `:hop_ms`.
  def run(opts \\ []), do: NoteRun.run(@run, opts)
end
