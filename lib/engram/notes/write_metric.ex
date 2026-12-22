defmodule Engram.Notes.WriteMetric do
  @moduledoc """
  `[:engram, :notes, :write]`, one per update of a note row, by cause: the save rate the
  `notes.version` gauge (`CrdtBloatSweep`) cannot attribute (#2523 S5,
  #3060). A closed set, since it becomes a Prometheus label.

  `sync`, `mcp`, `api`, `link_rewrite`, `maintenance` and `system` are the
  history actor of a row write. `checkpoint` is a CRDT room or tail being
  materialized, whoever wrote the tail: a link rewrite through the CRDT counts
  once as `link_rewrite` and once as the `checkpoint` that stores it.
  A note's first insert is not counted (the gauge counts version bumps, and an
  insert makes none), so an import of new notes adds nothing here. Emitted
  inside the write's transaction, so a rolled-back write still counts.
  """

  @event [:engram, :notes, :write]
  @causes ~w(sync mcp api link_rewrite maintenance system checkpoint)

  # No @spec: dialyzer's :underspecs flags [atom()] against the literal list.
  def event, do: @event

  @doc "Count one update by `actor` (`Notes.upsert_note/4`'s, or `\"checkpoint\"`)."
  @spec count(String.t()) :: :ok
  def count(actor), do: :telemetry.execute(@event, %{count: 1}, %{cause: cause(actor)})

  defp cause("api:" <> _key_id), do: "api"
  defp cause(actor) when actor in @causes, do: actor
  defp cause(_), do: "other"
end
