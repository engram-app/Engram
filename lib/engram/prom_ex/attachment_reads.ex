defmodule Engram.PromEx.AttachmentReads do
  @moduledoc """
  PromEx plugin for server reads of attachment bytes (spec 2026-12-16
  section 11), and the two calls that emit them.

  Metrics:

    * `engram_prom_ex_attachment_reads_served_bytes_total{format}`:
      plaintext bytes `?raw=1` served (or started serving), by the row's
      format (1, 2 or 3). How much server inflate old clients still cost.
    * `engram_prom_ex_attachment_reads_busy_total`: v3 reads the inflate
      gate refused before headers (`503 verify_pending`, `reason:
      read_busy`).

  Cardinality contract: `format` is 1, 2 or 3. NEVER add a user, an
  attachment id, a path or a size: sealed and plaintext sizes are never
  tied to an identifier (spec section 7).
  """

  use PromEx.Plugin

  alias Engram.Attachments.Format

  @served [:engram, :attachments, :served]
  @busy [:engram, :attachments, :read_busy]

  @doc "Counts `bytes` of plaintext served from row `att` through `?raw=1`."
  @spec served(map(), non_neg_integer()) :: :ok
  def served(att, bytes),
    do: :telemetry.execute(@served, %{bytes: bytes}, %{format: Format.version!(att)})

  @doc "Counts one read the inflate gate refused (`read_busy`)."
  @spec busy() :: :ok
  def busy, do: :telemetry.execute(@busy, %{count: 1}, %{})

  @impl true
  def event_metrics(opts) do
    prefix = PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :attachment_reads)

    Event.build(:engram_attachment_reads_event_metrics, [
      sum(prefix ++ [:served_bytes, :total],
        event_name: @served,
        measurement: :bytes,
        description: "Plaintext attachment bytes served through ?raw=1, by row format.",
        tags: [:format]
      ),
      counter(prefix ++ [:busy, :total],
        event_name: @busy,
        description: "v3 attachment reads refused by the inflate gate (read_busy)."
      )
    ])
  end
end
