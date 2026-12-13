defmodule Engram.Webhooks.Idempotency do
  @moduledoc """
  Replay/idempotency guard for inbound webhooks, keyed on the provider's event
  id (Paddle `event_id`, Clerk and Resend `svix-id`).

  Signature verification + the timestamp window stop *forged* and *stale*
  requests, but a validly-signed request captured within the window (leaked
  proxy log, retried delivery, misrouted tunnel) can be replayed verbatim and
  passes every check. Webhook handlers are state-convergent, so a replay is not
  catastrophic — but recording processed event ids makes replays explicit
  no-ops instead of re-running side effects (re-issuing PostHog events,
  re-touching subscription state, etc.).

  Backed by the `processed_webhook_events` table (#862) so dedup is
  cross-node and restart-proof — the previous ETS backing was node-local,
  and a provider retry routed to the other node re-ran side effects. Rows
  older than 7 days (well past provider retry windows) are pruned by
  `Engram.Workers.IdempotencyPrune`. A blank/missing id can't be deduped,
  so it always proceeds (signature + timestamp remain the floor).
  """

  import Ecto.Query

  alias Engram.Repo

  @type source :: :paddle | :clerk | :resend

  @retention_days 7
  # Claims on a Paddle object (not a delivery) outlive the replay window: an
  # adjustment is updated for weeks. Same retention as the analytics events
  # they guard.
  @claim_sources ["paddle_adjustment"]
  @claim_retention_days 730

  @doc "Returns `:proceed` if this event hasn't been processed, else `:duplicate`."
  @spec check(source(), String.t() | nil) :: :proceed | :duplicate
  def check(source, id) when is_binary(id) and id != "" do
    exists =
      Repo.exists?(
        from(e in "processed_webhook_events",
          where: e.provider == ^to_string(source) and e.event_id == ^id
        )
      )

    if exists, do: :duplicate, else: :proceed
  end

  def check(_source, _id), do: :proceed

  @doc """
  Records an event id as processed. Call only AFTER successful handling so a
  transient failure leaves the event eligible for the provider's retry.
  """
  @spec mark_processed(source(), String.t() | nil) :: :ok
  def mark_processed(source, id) when is_binary(id) and id != "" do
    _ =
      Repo.insert_all(
        "processed_webhook_events",
        [%{provider: to_string(source), event_id: id}],
        on_conflict: :nothing
      )

    :ok
  end

  def mark_processed(_source, _id), do: :ok

  @doc """
  Claim `id` once: true the first time (the caller acts), false after. For a
  side effect owed once per provider OBJECT rather than per delivery (a
  refund per adjustment, however many `adjustment.updated` events it gets).
  A blank/missing id cannot be deduped, so it is always true.
  """
  @spec claim(:paddle_adjustment, String.t() | nil) :: boolean()
  def claim(source, id) when is_binary(id) and id != "" do
    {n, _} =
      Repo.insert_all(
        "processed_webhook_events",
        [%{provider: to_string(source), event_id: id}],
        on_conflict: :nothing
      )

    n == 1
  end

  def claim(_source, _id), do: true

  @doc """
  Deletes rows past the retention window, by the `inserted_at` index, in
  batches of `batch`, at most `max_batches` per run. Called by IdempotencyPrune
  (hourly). 7 days covers Paddle's retry window (up to 60 attempts over about
  two days, `docs/context/paddle-integration.md`) with margin.
  """
  @spec prune(pos_integer(), pos_integer()) :: {:ok, non_neg_integer()}
  def prune(batch \\ 5_000, max_batches \\ Engram.Maintenance.Prune.max_batches()) do
    now = DateTime.utc_now()
    cutoff = DateTime.add(now, -@retention_days, :day)
    claim_cutoff = DateTime.add(now, -@claim_retention_days, :day)

    # Two predicates, each the head of the `inserted_at` index: the 730-day
    # claims never sit in front of the 7-day rows a batch deletes.
    n =
      delete_batched(
        "inserted_at < $1 AND provider <> ALL($2)",
        [cutoff, @claim_sources],
        batch,
        max_batches
      ) + delete_batched("inserted_at < $1", [claim_cutoff], batch, max_batches)

    {:ok, n}
  end

  # `where` is one of the two literal predicates above, never input.
  # sobelow_skip ["SQL.Query"]
  defp delete_batched(where, params, batch, max_batches) do
    limit = "$#{length(params) + 1}"

    Engram.Maintenance.Prune.batched(
      fn batch ->
        %{num_rows: n} =
          Repo.query!(
            """
            DELETE FROM processed_webhook_events WHERE (provider, event_id) IN (
              SELECT provider, event_id FROM processed_webhook_events
              WHERE #{where} ORDER BY inserted_at LIMIT #{limit})
            """,
            params ++ [batch]
          )

        n
      end,
      batch,
      max_batches
    )
  end
end
