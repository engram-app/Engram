defmodule Engram.Workers.BodyStampBackfillRun do
  @moduledoc """
  Runs `Engram.Notes.BodyStampBackfill` over every note, once per flip of the
  `body_stamp_backfill` key (#3039): `dry_run` counts what `on` would empty,
  `off` (the default) stops after the note in hand and forgets the run.

  `on` acts only while saves themselves store stamps (`BodyWrite.on?/0`:
  `body_from_state` and `body_write_stop`); otherwise it waits, keeping its
  place. `dry_run` needs neither.

  The run is `Engram.Notes.NoteRun`'s; its tick is :30 of every odd hour
  (UTC). A hop
  killed half way walks its notes again: what it had stamped then counts as
  `already_stamped`.

  Loki: `body stamp backfill started|progress|done|stopped|waiting`, with
  `mode` and the counts. Never a text, title, path or raw id.
  """
  use Oban.Worker,
    queue: :crdt_backfill,
    priority: 3,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Notes.{BodyStampBackfill, BodyWrite, NoteRun}

  @flag :body_stamp_backfill
  @event [:engram, :notes, :body_stamp_backfill]

  @doc "The measurements of `[:engram, :notes, :body_stamp_backfill]`, each a gauge."
  @spec measurements() :: [atom(), ...]
  def measurements, do: NoteRun.measurements(BodyStampBackfill)

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: run()

  @doc false
  # Options are `NoteWalk.advance/4`'s, plus `:hop_ms`.
  def run(opts \\ []) do
    NoteRun.run(
      %{flag: @flag, event: @event, walk: BodyStampBackfill, ready?: &ready?/1},
      opts
    )
  end

  defp ready?(:dry_run), do: true
  defp ready?(:on), do: BodyWrite.on?()
end
