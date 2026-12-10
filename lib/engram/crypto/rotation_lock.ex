defmodule Engram.Crypto.RotationLock do
  @moduledoc """
  T3.7 — per-user rotation lock. Held on `users.dek_rotation_locked_at`
  with a Postgres advisory lock guarding the acquire-or-takeover
  transition.

  Lifecycle:

      acquire(user_id)    # sets locked_at = now()
      ... rotation work ...
      release(user_id)    # clears locked_at

  Stale-lock takeover: if `locked_at` is older than `@stale_after_seconds`,
  a new `acquire/1` overwrites the timestamp (assumes prior attempt crashed).
  The advisory lock is auto-released on transaction commit/rollback because
  we use `pg_advisory_xact_lock`.

  Stale-takeover SAFETY: if the prior crashed run left any
  `attachments.dek_version_pending` non-null for this user, takeover is
  REFUSED with `{:error, :half_state_pending}`. The S3 blob for those
  attachments is encrypted under a DEK that is no longer reachable
  (held only in the dead BEAM's heap). A fresh rotation would generate a
  different DEK and corrupt those blobs irreversibly. Operator must
  restore from S3 versioning + clear `dek_version_pending` + clear
  `dek_rotation_locked_at` manually before retry. See runbook
  § T3.7.4 "Half-state recovery".

  That refusal depends on `half_state_pending?/1` being TENANT-SCOPED. It
  counts `attachments`, which carries FORCE ROW LEVEL SECURITY, and an
  unscoped count is filtered to 0 rather than rejected — which inverts the
  guard into a permit. Do not remove the `with_tenant` there; see the comment
  on that function.
  """

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts.User
  alias Engram.Attachments.Attachment
  alias Engram.Repo

  @stale_after_seconds 10 * 60

  # Direct-to-S3 attachments (#2896, spec section 4): a deferred rotation
  # starts the drain after this long, and a request older than the cap is
  # ignored (an abandoned rotation must not block direct uploads forever;
  # 16 h is past the slow-failure bound of about 15.5 h).
  @drain_after_seconds 10 * 60
  @drain_cap_seconds 16 * 3600

  @doc """
  Takes the user's rotation lock: `{:ok, locked_at}`.

  Waits for pending attachment verifies (#2896): a verify job compares a
  hash made under the current DEK, so a rotation landing under it would
  brand a correct file failed. While the user has any row with
  `verified IS NULL AND storage_key IS NOT NULL` (live or tombstone), the
  acquire returns `{:error, :verify_pending}` (the caller snoozes) after
  committing `dek_rotation_requested_at`, the drain clock
  (`draining?/1`). The user row is locked `FOR UPDATE` before that check,
  so a direct complete holding it `FOR SHARE` either committed its pending
  row first or is refused afterwards.
  """
  @spec acquire(Ecto.UUID.t()) ::
          {:ok, DateTime.t()}
          | {:error, :rotation_in_progress | :not_found | :half_state_pending | :verify_pending}
  def acquire(user_id) when is_binary(user_id) do
    Repo.transaction(fn ->
      # Postgres advisory lock keyed on the user — serializes concurrent
      # acquire/1 callers without holding a row-level lock that would
      # also block the rotation worker's per-batch FOR UPDATE on the same row.
      key = :erlang.phash2({user_id, :dek_rotation}, 2_147_483_647)
      _ = Repo.query!("SELECT pg_advisory_xact_lock($1)", [key])

      case Repo.one(from(u in User, where: u.id == ^user_id, lock: "FOR UPDATE"),
             skip_tenant_check: true
           ) do
        nil ->
          Repo.rollback(:not_found)

        %User{dek_rotation_locked_at: nil} = u ->
          lock_unless_verify_pending(u)

        %User{dek_rotation_locked_at: at} = u ->
          if stale?(at) do
            if half_state_pending?(user_id) do
              Repo.rollback(:half_state_pending)
            else
              lock_unless_verify_pending(u)
            end
          else
            Repo.rollback(:rotation_in_progress)
          end
      end
    end)
    |> case do
      # Committed only the drain clock; the lock is not taken.
      {:ok, :verify_pending} ->
        Engram.Accounts.evict_user(user_id)
        {:error, :verify_pending}

      # Post-commit: evict now so cached-user readers on this node do not wait
      # for the NOTIFY. Write gates read the lock fresh (RotationGate.check/1).
      {:ok, _} = ok ->
        Engram.Accounts.evict_user(user_id)
        ok

      err ->
        err
    end
  end

  @spec release(Ecto.UUID.t()) :: :ok
  def release(user_id) when is_binary(user_id) do
    case from(u in User, where: u.id == ^user_id)
         |> Repo.update_all([set: [dek_rotation_locked_at: nil]], skip_tenant_check: true) do
      {1, _} ->
        Engram.Accounts.evict_user(user_id)

      {0, _} ->
        require Logger

        Logger.error(
          "T3.7 RotationLock.release: user row vanished",
          Engram.Logger.Metadata.with_category(:error, :crypto,
            user_id: user_id,
            table: :users,
            row_id: user_id,
            phase: :release
          )
        )

        raise "T3.7 RotationLock.release: row vanished mid-rotation user_id=#{user_id}"
    end
  end

  @spec locked?(Ecto.UUID.t()) :: boolean()
  def locked?(user_id) when is_binary(user_id) do
    Repo.one(
      from(u in User, where: u.id == ^user_id, select: not is_nil(u.dek_rotation_locked_at)),
      skip_tenant_check: true
    ) || false
  end

  @doc """
  Whether a deferred DEK rotation is draining `user`'s direct uploads: it
  first waited on pending verifies more than 10 minutes ago, and less than
  16 hours ago. Direct start, part-urls and complete then answer 503
  `rotation_in_progress` (a fallback to the server route, which creates no
  pending row), so the pending rows drain and the rotation can start.
  Server-route writes are never refused by it. Read under the users row
  `FOR SHARE` inside a transaction, ordered against `acquire/1`.
  """
  @spec draining?(Ecto.UUID.t(), DateTime.t()) :: boolean()
  def draining?(user_id, now \\ DateTime.utc_now()) when is_binary(user_id) do
    query = from(u in User, where: u.id == ^user_id, select: u.dek_rotation_requested_at)
    query = if Repo.in_transaction?(), do: from(u in query, lock: "FOR SHARE"), else: query

    case Repo.one(query, skip_tenant_check: true) do
      %DateTime{} = at ->
        age = DateTime.diff(now, at, :second)
        age > @drain_after_seconds and age <= @drain_cap_seconds

      nil ->
        false
    end
  end

  # ── private ─────────────────────────────────────────────────────────────

  # Pending verifies defer the rotation (see `acquire/1`): the drain clock is
  # set once and kept, unless older than the cap (an abandoned request),
  # then reset. Returned as a value, not a rollback, so it commits.
  defp lock_unless_verify_pending(%User{} = user) do
    if verify_pending?(user.id) do
      now = DateTime.utc_now(:microsecond)

      requested =
        case user.dek_rotation_requested_at do
          %DateTime{} = at ->
            if DateTime.diff(now, at, :second) > @drain_cap_seconds, do: now, else: at

          nil ->
            now
        end

      {1, _} =
        from(u in User, where: u.id == ^user.id)
        |> Repo.update_all([set: [dek_rotation_requested_at: requested]],
          skip_tenant_check: true
        )

      :verify_pending
    else
      set_locked(user)
    end
  end

  # Tenant-scoped for the reason `half_state_pending?/1` gives: `attachments`
  # is FORCE RLS, and an unscoped read would see no row and let the rotation
  # brand correct files failed. Served by `attachments_verify_pending_user`.
  defp verify_pending?(user_id) do
    Repo.with_tenant!(user_id, fn ->
      Repo.exists?(
        from(a in Attachment,
          where: a.user_id == ^user_id and is_nil(a.verified) and not is_nil(a.storage_key)
        )
      )
    end)
  end

  defp set_locked(%User{} = user) do
    now = DateTime.utc_now(:microsecond)

    case from(u in User, where: u.id == ^user.id)
         |> Repo.update_all(
           [set: [dek_rotation_locked_at: now, dek_rotation_requested_at: nil]],
           skip_tenant_check: true
         ) do
      {1, _} ->
        now

      {0, _} ->
        # User was deleted between the SELECT and the UPDATE inside the advisory lock.
        # Roll back so acquire/1 returns {:error, :not_found} to the caller.
        Repo.rollback(:not_found)
    end
  end

  defp stale?(%DateTime{} = at) do
    DateTime.diff(DateTime.utc_now(), at, :second) > @stale_after_seconds
  end

  # MUST be tenant-scoped, and this is the one query in this module where that
  # is true — the other four read and write `users`, which carries no policy.
  #
  # `attachments` carries FORCE ROW LEVEL SECURITY, and an unscoped count is
  # FILTERED to 0 rather than rejected. No error, no warning. So this returned
  # `false`, takeover proceeded, and the blobs whose DEK died with the crashed
  # BEAM were re-encrypted under a fresh one: the safety check became the thing
  # that permitted the corruption it exists to prevent.
  #
  # `skip_tenant_check: true` was on this query and did not help. It suppresses
  # only Engram's application-level tripwire and sets no Postgres state.
  #
  # `rotation_lock_rls_test.exs` pins this under a dropped role. The superuser
  # suite cannot see it — `rotation_lock_test.exs` already asserts the correct
  # refusal and passes either way.
  defp half_state_pending?(user_id) do
    count =
      Repo.with_tenant!(user_id, fn ->
        Repo.one(
          from(a in Attachment,
            where: a.user_id == ^user_id and not is_nil(a.dek_version_pending),
            select: count(a.id)
          )
        )
      end)

    count > 0
  end
end
