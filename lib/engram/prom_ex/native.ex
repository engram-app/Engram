defmodule Engram.PromEx.Native do
  @moduledoc """
  PromEx plugin for native (Rust NIF) code, the exported half of the NIF
  memory standard (see `Engram.Native`):

    * `[:engram, :nif, :call, :stop]`, per call: a call count and summed
      duration, tagged by `:nif` and `:dirty` (which scheduler ran it), plus a
      per-call duration histogram for `@histogram_nifs` only (series cost).
      The event also carries native peak and input bytes; they are not
      exported (series cost with no reader).
      Envelope calls that stay inline and write or read format 0 (seal
      `:none` up to 16 KB, a successful inline open) emit no event, so the
      envelope series cover format-1 seals (`dirty="false"` for small inline
      ones) and every dirty seal or open.
    * `[:engram, :nif, :envelope]`, polled: envelope seal/open calls and
      input bytes since the NIF loaded (`Engram.Native.envelope_counts/0`),
      every call. Inline format-0 calls emit no per-call event, so this is
      their only count. Cumulative: read with `rate()`/`increase()`; a
      restart resets them.
    * `[:engram, :vm, :native_memory]`, polled: OS RSS against the BEAM's
      own total. `unaccounted` (cgroup anon + shmem, else RSS, minus
      everything the BEAM's allocators know about) is the only signal for native memory held OUTSIDE them:
      a third-party NIF on its own allocator (y_ex, mjml) shows up only
      there. Alert on its growth, not its level: shared libraries and code
      already put tens of MB there at boot, and it can even go negative,
      because the BEAM counts allocated memory the OS has not made resident.

  Cardinality contract: `:nif` is a closed set of atoms named in
  `Engram.Native`, `:dirty` a boolean. Never tag with user, vault or note ids.
  """
  use PromEx.Plugin

  alias Engram.PromEx.Buckets

  @call_event [:engram, :nif, :call, :stop]
  # A histogram costs 10 series per (nif, dirty) pair (7 buckets, +Inf, sum,
  # count); storage_test.exs budgets one NIF event at 2. Widen this list
  # deliberately, one NIF at a time.
  @histogram_nifs [:keyword_encode, :chunk]
  @memory_event [:engram, :vm, :native_memory]
  @envelope_event [:engram, :nif, :envelope]

  @impl true
  def event_metrics(opts) do
    prefix = PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :nif)

    Event.build(:engram_nif_event_metrics, [
      counter(prefix ++ [:call, :total],
        event_name: @call_event,
        description: "NIF calls.",
        tags: [:nif, :dirty]
      ),
      # Integer microseconds, not a histogram: Peep rounds each Sum sample,
      # and most NIF calls are sub-millisecond. Average = sum / count.
      sum(prefix ++ [:call, :duration, :microseconds, :total],
        event_name: @call_event,
        measurement: fn %{duration: native} ->
          System.convert_time_unit(native, :native, :microsecond)
        end,
        description: "NIF call wall time, microseconds.",
        tags: [:nif, :dirty]
      ),
      # Per-call max for the suspect NIFs: the sum above hides one huge call (a
      # ~9 MB note in keyword_encode). Peep rounds each sample to an integer
      # `_sum`, so sub-ms calls add 0 and the ms `_sum` under-reads: use the
      # microsecond counter for averages and these buckets for the per-call max.
      distribution(prefix ++ [:call, :duration, :milliseconds],
        event_name: @call_event,
        measurement: :duration,
        unit: {:native, :millisecond},
        description: "NIF call wall time per call, milliseconds (keyword_encode, chunk only).",
        reporter_options: Buckets.opts(Engram.PromEx.Native.DurationBuckets),
        keep: &(&1.nif in @histogram_nifs),
        tags: [:nif, :dirty]
      )
    ])
  end

  @impl true
  def polling_metrics(opts) do
    prefix = PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :native_memory)
    poll_rate = Keyword.get(opts, :native_memory_poll_rate, 15_000)

    envelope = PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :nif) ++ [:envelope]

    [
      Polling.build(
        :engram_nif_envelope_polling_metrics,
        poll_rate,
        {__MODULE__, :execute_envelope_counts, []},
        [
          last_value(envelope ++ [:calls],
            event_name: @envelope_event,
            measurement: :calls,
            description: "Envelope NIF calls since boot, inline and dirty.",
            tags: [:nif]
          ),
          last_value(envelope ++ [:input, :bytes],
            event_name: @envelope_event,
            measurement: :input_bytes,
            description: "Bytes handed to envelope NIF calls since boot.",
            tags: [:nif]
          )
        ]
      ),
      Polling.build(
        :engram_native_memory_polling_metrics,
        poll_rate,
        {__MODULE__, :execute_native_memory, []},
        for {key, description} <- [
              rss: "OS resident set size of the BEAM process.",
              charged:
                "Memory counted once: cgroup anon + shmem, else RSS (see unaccounted source tag).",
              allocated:
                "Sum of ERTS allocator carrier sizes; minus erlang_total is allocator slack.",
              erlang_total: "Everything the BEAM's own allocators account for.",
              nif_live: "Live Rust heap bytes of the in-house NIF library.",
              unaccounted:
                "Charged memory (cgroup, else RSS) the BEAM cannot attribute; tag source says which."
            ] do
          last_value(prefix ++ [key, :bytes],
            event_name: @memory_event,
            measurement: key,
            description: description,
            tags: if(key == :unaccounted, do: [:source], else: [])
          )
        end
      )
    ]
  end

  @doc "Polled emitter for `[:engram, :nif, :envelope]`, one event per envelope NIF."
  @spec execute_envelope_counts() :: :ok
  def execute_envelope_counts do
    for {nif, calls, bytes} <- Engram.Native.envelope_counts() do
      :telemetry.execute(@envelope_event, %{calls: calls, input_bytes: bytes}, %{nif: nif})
    end

    :ok
  end

  @doc "Polled emitter for `[:engram, :vm, :native_memory]`."
  @spec execute_native_memory() :: :ok
  def execute_native_memory do
    # nil (no /proc RSS) is passed through, not dropped: the Peep reporter
    # skips a nil measurement but records 1 for an absent key.
    {measurements, meta} = Engram.Native.memory_snapshot()
    :telemetry.execute(@memory_event, measurements, meta)
  end
end

defmodule Engram.PromEx.Native.DurationBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [10, 100, 500, 1_000, 2_500, 10_000, 60_000]
end
