defmodule Engram.Accounts.Lifecycle do
  @moduledoc """
  Soft + hard account-delete pipeline shared by user-initiated delete,
  Clerk `user.deleted` webhook, and the inactivity sweep.

  Soft = reversible (sets `deleted_at`, drops Qdrant, revokes tokens, emails).
  Hard = cascade purge of every store (sessions, Paddle, S3, PG, Clerk,
  PostHog), with Qdrant purged by a job once the PG delete commits.
  `delete_account/2` = both at once, for a user or Clerk delete.

  Both are idempotent.
  """

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Accounts.DeletedIdentities
  alias Engram.Accounts.Export
  alias Engram.Accounts.Export.Store
  alias Engram.Accounts.User
  alias Engram.Analytics
  alias Engram.Auth.SessionInvalidator
  alias Engram.Billing.Subscription
  alias Engram.Crypto.HMAC
  alias Engram.Indexing
  alias Engram.Logger.Metadata
  alias Engram.OAuth
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Workers.AccountDeletedEmail
  alias Engram.Workers.PaddleCancelSubscription
  alias Engram.Workers.PurgeExports
  alias Engram.Workers.PurgeUserVectors

  require Logger

  @type reason :: :user | :clerk | :inactivity

  @doc """
  Soft-deletes a user: stamps `users.deleted_at`, revokes refresh tokens,
  queues the account-deleted notice, then drops the Qdrant points.

  No-op on a user that already carries `deleted_at` — idempotent.

  `due?` is asked inside the marking transaction, under the user's row lock
  (`Accounts.mark_deleted_in_transaction!/2`). False returns `:not_due` with
  nothing changed, the index included: the drop runs only after the mark.

  Qdrant failures are best-effort: logged and swallowed. The user's
  vector data becomes unreachable anyway once `deleted_at` is set, and
  the hard-delete sweep wipes it later either way.
  """
  @spec soft_delete(User.t(), reason(), (User.t() -> boolean())) :: :ok | :not_due
  def soft_delete(user, reason, due? \\ fn _user -> true end)

  def soft_delete(%User{deleted_at: %DateTime{}} = user, reason, _due?),
    do: mark_deleted(user, reason)

  def soft_delete(%User{} = user, reason, due?) do
    with :ok <- mark_deleted(user, reason, true, due?) do
      _ = drop_qdrant_for_user(user)
      :ok
    end
  end

  @doc """
  Immediate account delete (user-initiated or Clerk `user.deleted`): marks the
  account deleted, then runs `hard_delete/2`.

  Skips `soft_delete/2`'s Qdrant drop on purpose. It ran inside the user's
  request and `hard_delete/2` repeated it, so a stalled Qdrant held
  `DELETE /api/me` for two timeouts (#2182). `hard_delete/2` enqueues the purge
  once the account is gone. Same returns as `hard_delete/2`; on an error the
  account stays marked deleted, and `delete_account/2` or the inactivity
  sweep's hard-delete pass finishes it.
  """
  @spec delete_account(User.t(), :user | :clerk) :: :ok | {:error, :last_admin | :pg_failed}
  def delete_account(%User{} = user, reason) when reason in [:user, :clerk] do
    # A user's own delete keeps its tokens until the cascade commits (the user
    # row's delete then removes them with it): if the cascade fails or runs
    # past the request's bound, `AccountLifecycle` lets that owner back in to
    # `DELETE /api/me` only, and `Accounts.delete_self/2` finishes it. A Clerk
    # delete has no owner left to retry, so it revokes up front.
    :ok = mark_deleted(user, reason, reason == :clerk)
    hard_delete(user, reason)
  end

  defp mark_deleted(user, reason, revoke? \\ true, due? \\ fn _user -> true end)

  defp mark_deleted(%User{deleted_at: %DateTime{}} = user, _reason, _revoke?, _due?) do
    # Idempotent retry path: tokens may have been re-issued between attempts
    # (e.g. delete_self crashed after the mark, user retried). Revoke
    # again — `revoke_all_user_tokens` is idempotent. Skip email and
    # telemetry; those already fired on the first call.
    Accounts.revoke_all_user_tokens(user)
    :ok = OAuth.revoke_account_grants(user.id)
    :ok
  end

  defp mark_deleted(%User{} = user, reason, revoke?, due?) do
    # The mark and the end of the account's OAuth grants commit together, on
    # every path (own delete included: its retry of `DELETE /api/me` rides a
    # session token, never an OAuth one), in the lock order
    # `Accounts.mark_deleted_in_transaction!/2` defines for every delete path.
    # Grant events run after the commit. Only the delete that made the mark
    # queues the notice: a racing one (a double click, the Clerk webhook, the
    # sweep) would mail the user twice.
    marking =
      Repo.transaction_after_commit(fn ->
        with {:marked, marked} <- Accounts.mark_deleted_in_transaction!(user, due?) do
          _ = AccountDeletedEmail.enqueue!(marked, reason)
          :marked
        end
      end)

    case marking do
      {:error, :not_due} ->
        :not_due

      {:ok, outcome} ->
        Accounts.evict_user(user.id)
        if revoke?, do: Accounts.revoke_all_user_tokens(user)
        if outcome == :marked, do: announce_soft_deleted(user, reason)
        :ok
    end
  end

  defp announce_soft_deleted(user, reason) do
    :telemetry.execute(
      [:engram, :account, :soft_deleted],
      %{count: 1},
      %{user_id_hmac: HMAC.hash_user_id(user.id), reason: reason}
    )

    Logger.info(
      "account soft-deleted",
      Metadata.with_category(:info, :lifecycle, user_id: user.id, reason: reason)
    )
  end

  @doc """
  Hard-deletes a user: cascade-purges every store the account touches.

  Ordering (spec §7.2) is best-effort, not transactional — it spans Qdrant +
  S3 + Postgres + Paddle + Clerk, none of which share a commit boundary.
  The user-row delete is the commitment point; everything before it is logged-and-
  continued on error, and Clerk afterward is fire-and-forget.

  Idempotent: re-entry against an already-deleted user_id short-circuits at
  the top guard (`Repo.get(User, id)` is nil → `:ok`). Re-entry against a
  still-live user re-runs the cascade — each step is itself idempotent
  (Paddle uses `idempotency_key`, Qdrant filter-delete is no-op on empty,
  S3 prefix delete is no-op on missing keys, Clerk delete returns 4xx that
  we swallow).

  Caller passes a `reason` that flows through to telemetry; the same atom
  surfaces in `[:engram, :account, :deleted]` so dashboards split
  user-initiated / Clerk-driven / inactivity sweeps without inferring.

  Returns:
    * `:ok` — purge completed (or short-circuited on missing user).
    * `{:error, :last_admin}` — refuses to purge the last active admin.
      Caller decides what to do (user-flow: surface to UI; Clerk webhook:
      log + leave soft-deleted; inactivity sweep: log + skip).
    * `{:error, :pg_failed}` — Postgres commit point rolled back.
      State is recoverable: re-running `hard_delete` retries the cascade.
  """
  @spec hard_delete(User.t(), reason()) :: :ok | {:error, :last_admin | :pg_failed}
  def hard_delete(%User{} = user, reason) do
    case Repo.get(User, user.id, skip_tenant_check: true) do
      nil ->
        :ok

      live_user ->
        case guard_last_admin(live_user) do
          :ok -> do_hard_delete(live_user, reason)
          {:error, :last_admin} = err -> err
        end
    end
  end

  # Last-admin guard at the hard-delete commit point. Mirrors the
  # `Engram.Accounts.guard_last_admin/1` pattern, but excludes the
  # candidate from the active-admin count: `Accounts.active_admin_count/0`
  # already filters `is_nil(deleted_at)`, so a user that was soft-deleted
  # by `soft_delete/2` immediately before this call is correctly skipped.
  # The guard then asks the right question — "would purging this user
  # leave zero active admins?" — without needing to inspect the
  # candidate's own state.
  #
  # Without this, hard_delete (now the commit point for Clerk + delete_self
  # + inactivity) could purge the last admin and leave the instance
  # unrecoverable.
  defp guard_last_admin(%User{role: "admin", deleted_at: nil}) do
    # Live admin: count includes self → needs ≥ 2 to be safe.
    if Accounts.active_admin_count() <= 1, do: {:error, :last_admin}, else: :ok
  end

  defp guard_last_admin(%User{role: "admin"}) do
    # Already soft-deleted: count excludes self → needs ≥ 1 to be safe.
    if Accounts.active_admin_count() < 1, do: {:error, :last_admin}, else: :ok
  end

  defp guard_last_admin(_user), do: :ok

  defp do_hard_delete(%User{} = user, reason) do
    # Scoped (#1758): an unscoped read under an enforced `subscriptions` policy
    # finds nothing, skips the Paddle cancel, and the deleted user keeps being
    # billed.
    sub =
      Repo.with_tenant!(user.id, fn ->
        Repo.one(from(s in Subscription, where: s.user_id == ^user.id))
      end)

    had_sub = not is_nil(sub && sub.paddle_subscription_id)

    # Step 0: Kick live sockets before any data wipe. Otherwise the JWT
    # cached in socket assigns keeps streaming until the connection drops.
    _ = SessionInvalidator.disconnect_user(user.id)

    # Step 1: Paddle cancel (best-effort). A failure here does NOT enqueue
    # the async retry yet: it is queued inside the Step 4 transaction.
    # Enqueueing here would let the retry job outlive a rolled-back Step 4:
    # `{:error, :pg_failed}` means the user is still live, and a queued
    # retry would later cancel a paying, non-deleted user's subscription.
    paddle_retry = cancel_paddle_subscription(user, sub)

    # Step 2 (Qdrant) is a job queued inside the Step 4 transaction.

    # Step 3: every per-user storage prefix (attachments, exports, note
    # versions). Retry once on failure.
    wiped = Storage.delete_user_blobs(user.id, &wipe_storage_prefix(user, &1))

    # Step 3b: staged (MCP) upload plaintext in the staging bucket, which
    # `user_prefixes/1` does not list (spec 2026-12-18 section 10): every
    # session with staging bytes, storage first, then one best-effort prefix
    # delete as a belt. Never blocks the delete; the 1-day lifecycle bounds
    # anything a failure leaves.
    :ok = wipe_staging(user)

    # Step 3c: exports, wherever their rows say they are (a bucket of their
    # own, or one that was configured before), open uploads included. What is
    # left goes to a job queued inside the Step 4 transaction. An export still
    # being written stops on `deleted_at` and deletes what it stored.
    exports_left = unwiped_exports(user, wiped) ++ Export.purge_user(user.id)

    # Read before Step 4 deletes the row: the answer a delete_account feedback
    # submit stashed there is sent only once the delete commits.
    profile =
      Repo.one(from(u in User, where: u.id == ^user.id, select: u.onboarding_profile),
        skip_tenant_check: true
      )

    # Same reason: erasure takes the user's PostHog history with it, so who
    # left is read now and sent, person-less, once the delete commits.
    summary = deletion_summary(user, sub, reason)

    # Step 4: COMMIT POINT — Postgres cascade, wrapped in a transaction so
    # the two writes (vault delete + user delete) either both land or both
    # roll back. Without the txn, a failure between them would leave the
    # user row with detached vault remnants — exactly the half-state the
    # cascade is meant to anchor.
    #
    # Vaults must be deleted before the user row because `notes.user_id`,
    # `attachments.user_id`, and `chunks.user_id` reference users WITHOUT
    # ON DELETE CASCADE (verified: `confdeltype = 'a'`). Deleting the user's
    # vaults transitively cascades notes/attachments/chunks (their `vault_id`
    # FKs are `'c'`), clearing the path for the final user-row delete.
    # Everything else hanging off `users` (api_keys, subscriptions,
    # refresh_tokens, usage_meters, …) does cascade directly.
    #
    # `with_tenant/2`, NOT a bare `Repo.transaction`: `vaults` carries FORCE
    # ROW LEVEL SECURITY, so under a role the policy applies to, an unscoped
    # `delete_all` is FILTERED to zero rows and reports `{0, nil}` WITHOUT
    # raising. Nothing then cascades, and the user-row delete below dies
    # on `notes_user_id_fkey` — account deletion could not complete at all,
    # and the operator saw a Postgres FK error about `notes` rather than
    # anything naming tenant scoping. `skip_tenant_check: true` did not and
    # could not help: it suppresses Engram's application-level tripwire and
    # sets no Postgres state whatsoever.
    case Repo.with_tenant(
           user.id,
           fn ->
             # First: `DeletedIdentities` takes its lock before any row lock.
             blocked_until = user.external_id && DeletedIdentities.record!(user.external_id)

             Repo.delete_all(from(v in Engram.Vaults.Vault, where: v.user_id == ^user.id))

             # No `usage_buckets` purge any more: the AI search budget moved out
             # of Postgres into the cluster-synced ETS counter
             # (`EngramWeb.RateLimiter`), and the table is dropped. An ETS
             # bucket keyed on a deleted user id ages out with its window and
             # orphans nothing.
             #
             # `delete_all`, not `delete!`: a second delete racing this one
             # (a replayed or double-clicked DELETE /api/me) blocks on the
             # first's row locks, then finds the row gone. `delete!` raised
             # StaleEntryError there and the client saw a 500 for an account
             # that was deleted. The winner already ran the side effects.
             case Repo.delete_all(from(u in User, where: u.id == ^user.id),
                    skip_tenant_check: true
                  ) do
               {1, _} ->
                 _ = enqueue_vector_purge!(user.id)
                 _ = enqueue_export_purge!(exports_left)
                 _ = enqueue_owed_jobs!(user, paddle_retry)
                 blocked_until

               {0, _} ->
                 Repo.rollback(:already_deleted)
             end
           end
         ) do
      {:error, :already_deleted} ->
        Logger.info(
          "account hard-delete lost a race to a concurrent delete; already gone",
          Metadata.with_category(:info, :lifecycle, user_id: user.id, reason: reason)
        )

        :ok

      {:ok, blocked_until} ->
        Accounts.evict_user(user.id)

        :telemetry.execute(
          [:engram, :account, :deleted],
          %{count: 1},
          %{user_id_hmac: HMAC.hash_user_id(user.id), reason: reason, had_sub: had_sub}
        )

        Logger.info(
          "account hard-deleted",
          Metadata.with_category(:info, :lifecycle, user_id: user.id, reason: reason)
        )

        # Step 5: Clerk delete (saas only). Best-effort; Clerk row may
        # outlive ours. Future Clerk webhooks find_by_external_id →
        # :user_not_found → :ok.
        # When Clerk kept the user, its owner signs in with the same id, so
        # that id is blocked only while tokens already issued live. Not when
        # Clerk itself told us the user is gone.
        if delete_clerk_identity(user) == :error and reason != :clerk,
          do: DeletedIdentities.shorten(user.external_id, blocked_until)

        _ = Engram.Feedback.capture_delete_reason(profile)

        _ =
          unless Analytics.opted_out?(user),
            do: Analytics.track_anonymous("account_deleted", summary)

        :ok

      {:error, txn_reason} ->
        Logger.error(
          "Hard-delete PG cascade failed — half-state recoverable on retry",
          Metadata.with_category(:error, :lifecycle,
            user_id: user.id,
            reason: Metadata.safe_reason(txn_reason)
          )
        )

        {:error, :pg_failed}
    end
  end

  # Returns `:ok` (nothing to cancel, or Paddle confirmed it) or
  # `{:retry, sub_id}` — the caller enqueues the async retry inside the
  # hard-delete transaction, so it exists only if the delete commits.
  # Coarse buckets only: an anonymous event must not single anyone out.
  defp deletion_summary(user, sub, reason) do
    tenure_days = DateTime.diff(DateTime.utc_now(), user.created_at, :day)

    # Scoped: both are tenant tables, so an unscoped read under enforced RLS
    # finds nothing and every summary would report no surfaces.
    {connected, api?} =
      Repo.with_tenant!(user.id, fn ->
        {Repo.all(
           from(a in Engram.Onboarding.Action,
             where: a.user_id == ^user.id and a.action in ["plugin_connected", "ai_connected"],
             select: a.action
           )
         ), Repo.exists?(from(k in Engram.Accounts.ApiKey, where: k.user_id == ^user.id))}
      end)

    used =
      [
        {"obsidian", "plugin_connected" in connected},
        {"mcp", "ai_connected" in connected},
        {"api", api?}
      ]
      |> Enum.flat_map(fn {name, used?} -> if used?, do: [name], else: [] end)
      |> Enum.sort()

    %{
      tenure_bucket:
        bucket(tenure_days, [{1, "0_1"}, {7, "1_7"}, {30, "7_30"}, {90, "30_90"}], "90_plus"),
      plan: Engram.Analytics.PersonProperties.plan(sub && sub.tier, sub && sub.status),
      notes_bucket:
        bucket(
          Engram.UsageMeters.notes_count(user.id),
          [{1, "0"}, {10, "1_10"}, {100, "10_100"}, {1000, "100_1000"}],
          "1000_plus"
        ),
      surfaces_used: used,
      trigger: Atom.to_string(reason)
    }
  end

  defp bucket(n, bounds, top) do
    Enum.find_value(bounds, top, fn {below, label} -> if n < below, do: label end)
  end

  defp cancel_paddle_subscription(_user, nil), do: :ok
  defp cancel_paddle_subscription(_user, %Subscription{paddle_subscription_id: nil}), do: :ok

  defp cancel_paddle_subscription(user, %Subscription{paddle_subscription_id: sub_id}) do
    case PaddleCancelSubscription.cancel(user.id, sub_id) do
      {:ok, _data} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Paddle cancel failed during hard-delete",
          Metadata.with_category(:error, :lifecycle,
            user_id: user.id,
            paddle_subscription_id: sub_id,
            reason: inspect(reason)
          )
        )

        {:retry, sub_id}
    end
  rescue
    e ->
      Logger.error(
        "Paddle cancel raised during hard-delete",
        Metadata.with_category(:error, :lifecycle,
          user_id: user.id,
          exception: inspect(e)
        )
      )

      {:retry, sub_id}
  end

  # Jobs owed once the account is gone commit WITH its delete, like the vector
  # purge: a rolled-back delete queues nothing (no erasure of a live user's
  # analytics, no cancel of a paying user's subscription). Queued after the
  # commit instead, a failed insert answered an error for an account already
  # gone, and the caller's retry then found no user and acked, so the job was
  # never queued. A failure here rolls the delete back and the retry redoes it.
  # The erasure covers the analytics-id person and the legacy Clerk-id one, now
  # and again 10 minutes later; the jobs retry.
  defp enqueue_owed_jobs!(user, paddle_retry) do
    with {:ok, _} <- maybe_enqueue_paddle_retry(user.id, paddle_retry),
         :ok <- Analytics.erase(user) do
      :ok
    else
      {:error, reason} -> Repo.rollback({:owed_job_enqueue, reason})
    end
  end

  defp maybe_enqueue_paddle_retry(_user_id, :ok), do: {:ok, nil}

  defp maybe_enqueue_paddle_retry(user_id, {:retry, sub_id}),
    do: PaddleCancelSubscription.enqueue(user_id, sub_id)

  defp wipe_staging(user) do
    :ok = Engram.Attachments.Uploads.drop_staged(user, :all)
    :ok = Engram.Attachments.DownloadCopies.purge(user, :all)

    if Storage.staging_bucket() do
      case Storage.adapter().delete_prefix("#{user.id}/", Storage.staging_opts()) do
        {:ok, _n} ->
          :ok

        {:error, reason} ->
          Engram.Attachments.Uploads.staged_cleanup_failed(:account, nil, reason)
      end
    end

    :ok
  end

  # The exports in the attachments bucket, when Step 3 stopped at them. Its
  # other prefixes have a backstop, the orphan sweep: that finds a departed
  # user by `<user_id>/`, which one who only ever wrote notes does not have.
  defp unwiped_exports(user, wiped) do
    left = Store.prefix_entry(user.id, nil, nil)

    case wiped do
      {:error, prefix, _reason} -> if prefix == left["prefix"], do: [left], else: []
      {:ok, _count} -> []
    end
  end

  # Single retry on first failure. Second failure: log, and
  # `Storage.delete_user_blobs/2` stops there, leaving `<user_id>/` for the
  # orphan sweep to find and retry.
  defp wipe_storage_prefix(user, prefix) do
    case Storage.adapter().delete_prefix(prefix) do
      {:ok, _count} = ok ->
        ok

      {:error, first_reason} ->
        case Storage.adapter().delete_prefix(prefix) do
          {:ok, count} ->
            Logger.warning(
              "Storage prefix delete succeeded on retry during hard-delete",
              Metadata.with_category(:warning, :lifecycle,
                user_id: user.id,
                prefix: prefix,
                first_reason: inspect(first_reason)
              )
            )

            {:ok, count}

          {:error, retry_reason} ->
            Logger.error(
              "Storage prefix delete failed twice during hard-delete",
              Metadata.with_category(:error, :lifecycle,
                user_id: user.id,
                prefix: prefix,
                first_reason: inspect(first_reason),
                retry_reason: inspect(retry_reason)
              )
            )

            {:error, retry_reason}
        end
    end
  rescue
    e ->
      Logger.error(
        "Storage prefix delete raised during hard-delete",
        Metadata.with_category(:error, :lifecycle,
          user_id: user.id,
          prefix: prefix,
          exception: inspect(e)
        )
      )

      {:error, e}
  end

  defp delete_clerk_identity(%User{external_id: nil}), do: :ok

  defp delete_clerk_identity(%User{external_id: external_id} = user)
       when is_binary(external_id) do
    case clerk_api().delete_user(external_id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Clerk delete_user failed during hard-delete",
          Metadata.with_category(:error, :lifecycle,
            user_id: user.id,
            clerk_user_id: external_id,
            reason: inspect(reason)
          )
        )

        :error
    end
  rescue
    e ->
      Logger.error(
        "Clerk delete_user raised during hard-delete",
        Metadata.with_category(:error, :lifecycle,
          user_id: user.id,
          clerk_user_id: external_id,
          exception: inspect(e)
        )
      )

      :error
  end

  defp clerk_api, do: Engram.Auth.Clerk.Api.impl()

  # Step 2: Qdrant vectors, off the request (#2182). Inserted inside the
  # commit-point transaction, so the job exists if and only if the account is
  # gone: a rolled-back delete keeps a live user's points, and a crash after
  # the commit cannot lose the purge. A failed insert rolls the delete back
  # (`{:error, :pg_failed}`, retryable) rather than strand the points.
  defp enqueue_vector_purge!(user_id) do
    case PurgeUserVectors.enqueue(user_id) do
      {:ok, job} -> job
      {:error, reason} -> Repo.rollback({:vector_purge_enqueue, reason})
    end
  end

  # Same rule for the exports Step 3c could not delete.
  defp enqueue_export_purge!([]), do: nil

  defp enqueue_export_purge!(entries) do
    case PurgeExports.enqueue(entries) do
      {:ok, job} -> job
      {:error, reason} -> Repo.rollback({:export_purge_enqueue, reason})
    end
  end

  # Inactivity soft-delete only: `delete_account/2` skips it.
  defp drop_qdrant_for_user(user) do
    # Unconditionally, before the outcome is known: the chunk rows survive this
    # call (the hard-delete sweep collects them later), and a row whose point is
    # gone but whose `context_hmac` is intact makes a later re-index "reuse" an
    # id that no longer exists in Qdrant. See `Indexing.forget_chunk_reuse_for_user/1`.
    # A partial Qdrant delete is exactly the case that must not keep markers.
    _ = Indexing.forget_chunk_reuse_for_user(user.id)

    # A background job with no request to hold, so the patient indexing
    # retries. What a failure leaves is purged after the hard delete.
    # `:soft`: reversible, so the keyword feed gets no user tombstone (that
    # would refuse every re-index for 30 days); the hard delete purges.
    case Indexing.delete_user_points(user.id, :indexing, :soft) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Qdrant clear failed during soft-delete",
          Metadata.with_category(:error, :lifecycle,
            user_id: user.id,
            reason: inspect(reason)
          )
        )

        :error
    end
  rescue
    e ->
      Logger.error(
        "Qdrant clear raised during soft-delete",
        Metadata.with_category(:error, :lifecycle,
          user_id: user.id,
          exception: inspect(e)
        )
      )

      :error
  catch
    # The account is already marked: an exit (a pool or HTTP timeout) must not
    # report that delete as failed, or the sweep's delete cap never spends.
    :exit, reason ->
      Logger.error(
        "Qdrant clear exited during soft-delete",
        Metadata.with_category(:error, :lifecycle,
          user_id: user.id,
          reason: Metadata.safe_reason(reason)
        )
      )

      :error
  end
end
