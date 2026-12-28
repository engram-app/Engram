defmodule Engram.Accounts.DeletedIdentities do
  @moduledoc """
  Clerk ids whose account was just deleted, so nothing creates it again (#2893).

  A session token stays valid for up to a minute after the delete, and a
  `user.created` webhook can still be on its way. Both create a user when they
  find none (`Accounts.find_or_create_by_external_id/2`), and that empty
  account then holds the person's email: signing up again answered 403.

  Each row is a keyed hash of the id and the time it stops counting. A person
  who signs up again gets a new Clerk id, so a row never stands in their way.

  ## The race with a request in flight

  Every write that gives a Clerk id a user runs inside `unless_deleted/2`, and
  every delete calls `record!/1` before it looks for the user to remove. Both
  take the same lock, so either the user commits first and the delete finds it,
  or the record commits first and the write is refused.
  """

  alias Engram.Crypto.HMAC
  alias Engram.Maintenance.Prune
  alias Engram.Repo

  # The last thing that can still arrive is a webhook: Svix retries one message
  # for 27 h 35 min after the first attempt. Rounded up to two days. A session
  # token lives 60 seconds.
  @blocked_seconds 2 * 24 * 3600

  # Clerk kept the user (our delete call failed), so its owner signs in with
  # the same id: only the tokens already out there must be refused.
  @token_seconds 5 * 60

  @prune_batch 5_000

  @doc "What is stored for `clerk_id`."
  @spec hash(String.t()) :: String.t()
  def hash(clerk_id) when is_binary(clerk_id), do: HMAC.hash_id("clerk_identity:" <> clerk_id)

  @doc """
  Blocks `clerk_id` from now on. Inside a transaction, call it before touching
  the user's rows: `unless_deleted/2` takes the lock first too, so the two
  cannot deadlock. Returns when the block ends, for `shorten/2`.
  """
  @spec record!(String.t()) :: DateTime.t()
  def record!(clerk_id) when is_binary(clerk_id) do
    hash = hash(clerk_id)

    {:ok, expires_at} =
      Repo.transaction(fn ->
        :ok = lock!(hash)

        # clock_timestamp(): now() is when the transaction began, before the
        # wait for the lock.
        %{rows: [[expires_at]]} =
          Repo.query!(
            """
            INSERT INTO deleted_clerk_ids (id_hash, expires_at)
            VALUES ($1, clock_timestamp() + make_interval(secs => $2))
            ON CONFLICT (id_hash) DO UPDATE SET expires_at = EXCLUDED.expires_at
            RETURNING expires_at
            """,
            [hash, @blocked_seconds]
          )

        expires_at
      end)

    expires_at
  end

  @doc """
  Ends the block written by the `record!/1` that returned `recorded` once the
  tokens already issued have expired. A later record (Clerk's own webhook said
  the user is gone) is left as it is.
  """
  @spec shorten(String.t(), DateTime.t()) :: :ok
  def shorten(clerk_id, %DateTime{} = recorded) when is_binary(clerk_id) do
    _ =
      Repo.query!(
        """
        UPDATE deleted_clerk_ids
        SET expires_at = clock_timestamp() + make_interval(secs => $3)
        WHERE id_hash = $1 AND expires_at = $2
        """,
        [hash(clerk_id), recorded, @token_seconds]
      )

    :ok
  end

  @doc "Whether `clerk_id` belongs to an account that was just deleted."
  @spec deleted?(String.t()) :: boolean()
  def deleted?(clerk_id) when is_binary(clerk_id), do: blocked?(hash(clerk_id))

  @doc """
  Runs `write`, which gives `clerk_id` a user, unless that id was just deleted:
  `{:error, :account_deleted}`. One transaction, so an `{:error, _}` from
  `write` rolls back and comes back unchanged.
  """
  @spec unless_deleted(String.t(), (-> {:ok, result} | {:error, reason})) ::
          {:ok, result} | {:error, reason | :account_deleted}
        when result: term(), reason: term()
  def unless_deleted(clerk_id, write) when is_binary(clerk_id) and is_function(write, 0) do
    hash = hash(clerk_id)

    Repo.transaction(fn ->
      :ok = lock!(hash)
      if blocked?(hash), do: Repo.rollback(:account_deleted)

      case write.() do
        {:ok, result} -> result
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc "Drops the rows that no longer count, in capped batches. Returns how many."
  @spec prune(pos_integer(), non_neg_integer()) :: non_neg_integer()
  def prune(batch \\ @prune_batch, max_batches \\ Prune.max_batches()) do
    Prune.batched(
      fn batch ->
        %{num_rows: n} =
          Repo.query!(
            """
            DELETE FROM deleted_clerk_ids WHERE id_hash IN (
              SELECT id_hash FROM deleted_clerk_ids
              WHERE expires_at <= now() ORDER BY expires_at LIMIT $1
            )
            """,
            [batch]
          )

        n
      end,
      batch,
      max_batches
    )
  end

  defp lock!(hash), do: Repo.advisory_lock!("deleted_clerk_id:" <> hash)

  defp blocked?(hash) do
    %{rows: [[blocked]]} =
      Repo.query!(
        "SELECT EXISTS (SELECT 1 FROM deleted_clerk_ids WHERE id_hash = $1 AND expires_at > clock_timestamp())",
        [hash]
      )

    blocked
  end
end
