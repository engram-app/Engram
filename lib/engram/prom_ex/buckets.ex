defmodule Engram.PromEx.Buckets do
  @moduledoc """
  Compiled Peep bucket calculators for our histograms.

  A distribution without `:peep_bucket_calculator` makes
  `PromEx.MetricTypes.Event.build/2` `Module.create/3` a `<group>.Bucket_N`
  module on every `event_metrics/1` call. Every call after the first is a
  redefinition, and the code server loads a redefinition with a purge that
  checks every process in the VM while answering nothing else. Under load
  that stalled callers of the code server past ExUnit's 60 s timeout.

      defmodule MyBuckets do
        use Engram.PromEx.Buckets, [1, 5, 10]
      end

      reporter_options: Engram.PromEx.Buckets.opts(MyBuckets)

  A sample lands in the first bucket whose boundary is at or above it, as
  Prometheus defines `le` (less than or equal). `Peep.Buckets.Custom` compares
  with `<`, so a sample equal to a boundary landed one bucket up: a 100%
  overlap counted in `+Inf`, not `le="100"`. Every integer-valued histogram
  had the same skew on its boundaries; latencies in float ms almost never hit
  one exactly.

  Pinned by Engram.PromEx.FixedBucketsTest.
  """

  @doc false
  defmacro __using__(buckets) do
    quote bind_quoted: [buckets: buckets] do
      @behaviour Peep.Buckets

      bounds = :lists.usort(buckets)

      unless Enum.all?(bounds, &is_number/1) do
        raise ArgumentError, "expected buckets to be a list of numbers, got: #{inspect(buckets)}"
      end

      @impl true
      def config(_), do: %{}

      @impl true
      def number_of_buckets(_), do: unquote(length(bounds))

      # Linear guards: our histograms have at most a dozen boundaries.
      @impl true
      def bucket_for(val, config)

      for {top, idx} <- Enum.with_index(bounds) do
        def bucket_for(val, _) when val <= unquote(top), do: unquote(idx)
      end

      def bucket_for(_, _), do: unquote(length(bounds))

      @impl true
      def upper_bound(idx, config)

      for {top, idx} <- Enum.with_index(bounds) do
        def upper_bound(unquote(idx), _), do: unquote(to_string(top * 1.0))
      end

      def upper_bound(_, _), do: "+Inf"

      @doc "The `le` boundaries, also passed as `buckets:` for the Core reporter."
      def buckets, do: unquote(buckets)
    end
  end

  @doc "Reporter options naming `mod` as the calculator for its own boundaries."
  def opts(mod), do: [buckets: mod.buckets(), peep_bucket_calculator: mod]
end
