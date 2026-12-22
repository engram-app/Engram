defmodule Engram.Workers.RebuildReport do
  @moduledoc """
  One log line about the index rebuild, every half hour while the flags-only
  `rebuild_report` flag is on: prod has no rpc access, so this is how an
  operator reads the state before each step of
  `docs/context/index-version-self-heal.md`.

  Counts, versions and settings only: no note, user or node name.

    * `nodes`: how many nodes hold which settings, e.g.
      `mode=dry_run build=6,5 target=5,5 read=tantivy sparse_write=false disk=75 flags=true: 4`,
      and `unreachable: 1` for a node that did not answer.
    * `sealed`, `budget_tokens`, `spent_tokens`, `halted`: the ledger. The
      budget holds 15% over the estimate; `estimate_usd` is without it.
    * `skipped`: notes the dry run could not plan, counted as free.
    * `planners`: dry-run jobs by state.
    * `notes`: live notes by chunker and keyword version, e.g. `5,5=370000`.
      A negative keyword version was written while the keyword write stop was on.
  """
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: Engram.Jobs.unique(__MODULE__)

  import Ecto.Query

  alias Engram.DataMigration
  alias Engram.DataMigrations.IndexVersions
  alias Engram.KeywordStore
  alias Engram.Rebuild
  alias Engram.Rebuild.Manifest
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags
  alias Engram.Workers.RebuildDryRun

  require Logger

  @query_ms 60_000
  @erpc_ms 5_000

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if ServiceConfig.get(:rebuild_report, false) == true,
      do: Logger.info("rebuild report", DataMigration.progress_metadata(fields())),
      else: :ok
  end

  defp fields do
    ledger = Rebuild.ledger() || %{budget_tokens: nil, spent_tokens: nil, halted?: nil}

    [
      nodes: nodes(),
      sealed: Rebuild.sealed?(),
      budget_tokens: ledger.budget_tokens,
      spent_tokens: ledger.spent_tokens,
      halted: ledger.halted?,
      estimate_usd: Rebuild.estimate_usd(ledger.budget_tokens),
      skipped: skipped(),
      planners: planners(),
      notes: notes()
    ]
  end

  defp nodes do
    [node() | Node.list()]
    |> :erpc.multicall(__MODULE__, :node_state, [], @erpc_ms)
    |> Enum.map(fn
      {:ok, state} -> state
      _error -> "unreachable"
    end)
    |> Enum.frequencies()
    |> Enum.sort()
    |> Enum.map_join("; ", fn {state, count} -> "#{state}: #{count}" end)
  end

  @doc "This node's settings, as `nodes` groups them."
  @spec node_state() :: String.t()
  def node_state do
    "mode=#{Rebuild.mode()} build=#{pair(Rebuild.build_versions())} " <>
      "target=#{pair(Rebuild.target_versions())} read=#{KeywordStore.read()} " <>
      "sparse_write=#{KeywordStore.sparse_written?()} " <>
      "disk=#{ServiceConfig.get(:rebuild_max_disk_percent, 75)} flags=#{Flags.loaded?()}"
  end

  defp skipped do
    fn repo ->
      repo.aggregate(from(m in Manifest, where: is_nil(m.planned_at)), :count, timeout: @query_ms)
    end
    |> Rebuild.each_tenant()
    |> Enum.sum()
  end

  defp planners do
    from(j in Oban.Job,
      where: j.worker == ^inspect(RebuildDryRun),
      group_by: j.state,
      order_by: j.state,
      select: {j.state, count()}
    )
    |> Repo.all()
    |> Enum.map_join(" ", fn {state, count} -> "#{state}=#{count}" end)
  end

  defp notes do
    query =
      from(n in IndexVersions.live_notes(),
        group_by: [n.chunker_version, n.keyword_version],
        select: {{n.chunker_version, n.keyword_version}, count()}
      )

    Rebuild.each_tenant(& &1.all(query, timeout: @query_ms))
    |> List.flatten()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
    |> Enum.map_join(" ", fn {versions, counts} -> "#{pair(versions)}=#{Enum.sum(counts)}" end)
  end

  defp pair({chunker, keyword}), do: "#{chunker || "none"},#{keyword || "none"}"
end
