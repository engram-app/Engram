defmodule Engram.Workers.CrdtCompact do
  @moduledoc """
  Compacts notes whose Yjs doc is bloated (`Engram.Notes.CrdtCompaction`),
  daily and off-peak, a bounded batch per run. Also purges expired lineage
  archives.

  Off unless BOTH hold:
    * the `crdt_compaction` service flag is `true` (flags-only, default off);
    * the plugin floor admits only plugins that speak `gen`
      (`Engram.Notes.CrdtGeneration.compaction_allowed?/1`). A plugin that
      predates generations is fenced anyway (it is generation 0), but it
      would sit refused on every compacted note instead of updating.

  Discovery reads `note_index_state` (the narrow size copy `NoteSizes`
  keeps; no run before it is filled), worst first, `@scan` rows: state at
  least `CrdtBloat.alert_min_state_bytes/0`, more than `CrdtCompaction.min_ratio/0`
  times its content, content at least `CrdtBloat.min_content_bytes/0`. Each
  note is one `compact/3`: one locked row, constant work per note. A note
  that is skipped (a live room, a tail, a legacy row) is retried on a later
  run; one compacted is under the ratio and leaves the scan.

  Tenancy: discovery is cross-tenant on `Repo.maintenance()`, refused where
  RLS is enforced with no maintenance pool (`Repo.maintenance_only/3`); each
  compaction runs in its owner's tenant transaction.
  """
  use Oban.Worker, queue: :maintenance, max_attempts: 1

  import Ecto.Query, only: [from: 2]

  alias Engram.{Accounts, PluginVersion, Repo, ServiceConfig}
  alias Engram.DataMigrations.NoteSizes
  alias Engram.Logger.Metadata
  alias Engram.Notes.{CrdtBloat, CrdtCompaction, CrdtGeneration, NoteIndexState}

  require Logger

  @scan 100
  @batch 25

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(10)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    _ = Repo.maintenance_only("crdt_compact", unsafe_reason(), &CrdtCompaction.purge_expired/0)

    if enabled?(), do: run(@batch), else: :ok
  end

  @doc "Whether compaction may run now: the flag and the plugin floor."
  @spec enabled?() :: boolean()
  def enabled? do
    ServiceConfig.get(:crdt_compaction, false) == true and
      CrdtGeneration.compaction_allowed?(PluginVersion.minimum())
  end

  @doc false
  @spec run(pos_integer(), keyword()) :: :ok | {:error, :tenancy_unsafe}
  def run(batch, opts \\ []) do
    Repo.maintenance_only("crdt_compact", unsafe_reason(), fn -> compact_batch(batch, opts) end)
  end

  defp unsafe_reason,
    do: "RLS is enforced and no maintenance pool is configured, so discovery would read zero rows"

  defp compact_batch(batch, opts) do
    counts =
      candidates(opts)
      |> Enum.take(batch)
      |> Enum.map(fn {note_id, user_id} -> compact_one(note_id, user_id, opts) end)
      |> Enum.frequencies()

    Logger.info(
      "crdt_compact compacted=#{counts[:compacted] || 0} skipped=#{counts[:skipped] || 0} " <>
        "failed=#{counts[:failed] || 0}",
      Metadata.with_category(:info, :oban, [])
    )

    :ok
  end

  # `{note_id, user_id}` of the worst over-threshold notes. Empty until
  # NoteSizes has filled the narrow sizes: the wide scan is the bloat sweep's
  # alone.
  defp candidates(opts) do
    if NoteSizes.done?() do
      min_state = Keyword.get(opts, :min_state_bytes, CrdtBloat.alert_min_state_bytes())
      ratio = Keyword.get(opts, :min_ratio, CrdtCompaction.min_ratio()) * 1.0
      min_content = CrdtBloat.min_content_bytes()

      query =
        from(s in NoteIndexState,
          where: s.note_live and s.has_state,
          where: s.state_bytes >= ^min_state and s.content_bytes >= ^min_content,
          where:
            fragment("?::float8 > ?::float8 * ?::float8", s.state_bytes, ^ratio, s.content_bytes),
          order_by: [desc: s.state_bytes, asc: s.note_id],
          limit: ^@scan,
          select: {s.note_id, s.user_id}
        )

      # Cross-tenant on the maintenance pool (refused above it where RLS is
      # enforced with no such pool, `Repo.maintenance_only/3`).
      Repo.cross_tenant(fn -> Repo.maintenance().all(query, timeout: :timer.minutes(2)) end)
    else
      []
    end
  end

  defp compact_one(note_id, user_id, opts) do
    case Accounts.get_user(user_id) do
      nil ->
        :skipped

      user ->
        case CrdtCompaction.compact(
               user,
               note_id,
               Keyword.take(opts, [:min_state_bytes, :min_ratio])
             ) do
          {:ok, _} -> :compacted
          {:skip, _} -> :skipped
          {:error, _} -> :failed
        end
    end
  end
end
