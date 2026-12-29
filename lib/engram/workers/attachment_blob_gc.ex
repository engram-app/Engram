defmodule Engram.Workers.AttachmentBlobGC do
  @moduledoc """
  Hourly reaper for the blobs of soft-deleted attachments (#2159).

  A soft delete never touches storage. It used to delete the blob in the same
  request, which is irreversible, while the row change it followed could still
  roll back (a folder cascade wrapping it in a longer transaction). The result
  was live rows with no bytes. Now the database reference goes first and the
  bytes go later, here, the way GitLab LFS, Nextcloud and Immich do it.

  A tombstone is reaped once it is past its window, still holds a
  `storage_key`, and no live row references that key. The window: the
  owner's trash retention (`Engram.Billing.trash_retention_days/1`, #609)
  for a row an undoable delete stamped (`delete_op_id`), since a restore can
  bring it back until then; a day (`Trash.plain_attachment_cutoff/1`) for
  every other tombstone (plugin and REST deletes). Those can be restored for
  that day from the web Trash page (`Engram.Folders.restore_item/4`, which
  shows and refuses by the same cutoff), so shortening it takes restores away
  from users. Per vault and batch,
  in three phases so no transaction is held across S3 and no crash orphans
  a blob:

    1. claim: one short transaction locks the vault row, then the tombstones
       `FOR UPDATE SKIP LOCKED`, re-checks the live-row condition under those
       locks, and stamps `blob_gc_claimed_at`. The key stays on the row.
    2. delete the claimed blobs, outside any transaction.
    3. finalize: clear `storage_key` and the stamp for the keys S3 confirmed,
       guarded by key and stamp; clear only the stamp for failed keys so the
       next run retries.

  A run that dies between 1 and 3 leaves stamp and key in place; once the
  stamp is older than `@stale_claim_minutes` the row is eligible again and
  is re-claimed (re-checked) and re-deleted, which is idempotent. Pages are
  keyset by id, so a stuck key never blocks the rows after it.

  Recovery window: the window above, plus the bucket's
  noncurrent-version retention once the blob is gone.

  A user's "delete forever" (`erase_page/4`) runs the same three phases on
  the rows it names, in the owner's tenant.

  The sweep refuses under `Repo.tenancy_unsafe?/0`. A blind role reads zero rows, so
  today that would reap nothing rather than something wrong; the guard keeps
  it that way if the tombstone read and the live-row check ever stop being
  blind together (one on a pool that sees, one that does not), and makes the
  misconfiguration loud instead of a silent no-op.
  """
  use Oban.Worker, queue: :maintenance, max_attempts: 1

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Attachments.Attachment
  alias Engram.Billing
  alias Engram.Logger.Metadata
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Trash
  alias Engram.Vaults.Vault

  require Logger

  # Well above the 15 min job timeout: a claim this old belongs to a run
  # that died, so it may be taken again.
  @stale_claim_minutes 60
  @batch 1_000

  @doc "Seconds a dead run's claim blocks its files (`Engram.Workers.EmptyTrash.backoff/1`)."
  # No `@spec`: a constant body makes pos_integer() a dialyzer `contract_supertype`.
  def stale_claim_seconds, do: @stale_claim_minutes * 60

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  @impl Oban.Worker
  def perform(_job) do
    Repo.maintenance_only(
      "attachment_blob_gc",
      "RLS is enforced and no maintenance pool is configured, so every blob would look " <>
        "unreferenced",
      fn ->
        reaped = sweep()

        Logger.info(
          "attachment_blob_gc complete",
          Metadata.with_category(:info, :oban, total_count: reaped)
        )

        :ok
      end
    )
  end

  @doc """
  Erases one page of the files `narrow` picks from `user_id`'s trash in
  `vault_id`, now instead of at the end of their window (a user's "delete
  forever", `Engram.Trash.Erase`): the same claim, delete and finalize, in the
  owner's own tenant. `narrow` gets the reapable tombstones and may only filter.

  Returns how many are gone and the id to pass as `after_id` for the next page
  (nil: that was the last). A file storage would not delete is back in the
  trash when this returns: its claim is released, or, when the client raised
  and nobody knows, settled by asking storage (`settle_vault/3`).
  """
  @spec erase_page(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          (Ecto.Query.t() -> Ecto.Query.t()),
          Ecto.UUID.t() | nil
        ) :: {non_neg_integer(), Ecto.UUID.t() | nil}
  def erase_page(user_id, vault_id, narrow, after_id \\ nil) do
    db = {:owner, user_id}
    # The tenant setting alone would not filter on an install without RLS.
    mine = fn query -> query |> narrow.() |> where([a], a.user_id == ^user_id) end
    {claimed, claimed_at, last} = claim(db, vault_id, mine, after_id)

    case finish(db, claimed, claimed_at) do
      {:ok, n} ->
        {n, last}

      :storage_raised ->
        rows =
          for {id, key} <- claimed,
              do: %{id: id, key: key, claimed_at: claimed_at, vault_id: vault_id}

        _ = settle_vault(db, vault_id, rows)
        {0, last}
    end
  end

  @doc "Reaps every eligible tombstone blob. Returns how many were reaped."
  @spec sweep() :: non_neg_integer()
  def sweep do
    now = DateTime.utc_now()
    # Unstamped tombstones. Also the floor for candidate discovery: no
    # retention is shorter (`Billing.trash_retention_days/1` floors at 1 day).
    grace = Trash.plain_attachment_cutoff(now)
    switch_at = Trash.switch_at()
    _ = settle_stranded_claims(now, grace, switch_at)

    {grace, grace}
    |> candidate_vaults()
    |> Enum.reduce(0, fn {vault_id, user_id}, reaped ->
      retention = retention_cutoff(user_id, now, grace, switch_at)
      reaped + sweep_vault(vault_id, {grace, retention}, nil, 0)
    end)
  end

  # The owner's retention, read through the same resolver a restore uses so
  # the two windows cannot disagree. Read on the maintenance pool: the GC
  # has no tenant. A vanished owner has nobody to restore for: the grace.
  defp retention_cutoff(user_id, now, grace, switch_at) do
    case Repo.cross_tenant(fn -> Repo.maintenance().get(User, user_id) end) do
      %User{} = user -> Trash.cutoff(now, Billing.trash_retention_days(user), switch_at)
      nil -> grace
    end
  end

  # A STALE claim on a row that is no longer due: the run died or its S3 call
  # raised, and the owner's retention went up since (an upgrade, an override).
  # The normal path never re-claims it (it is inside its window), and
  # `Attachments.revive_tombstones/4` refuses every claimed row, so without
  # this it would stay unrestorable for the rest of its window while its
  # bytes may well exist. Settle it by asking storage: blob gone, finalize the
  # row the way a finished delete would (`storage_key` cleared); blob there,
  # drop the claim so the row is restorable (and reapable once due) again.
  # The write is guarded by the observed claim stamp, under the vault lock,
  # so a run that re-claimed in between is left alone. A storage error is
  # "unknown": the row keeps its claim and key, and the next run asks again.
  #
  # ponytail: the query takes @batch rows unordered and drops the due ones in
  # Elixir, so past @batch stale due claims a not-due row can wait one run
  # (the normal sweep clears the due ones meanwhile). Filter `due?` in SQL if
  # that ever matters.
  defp settle_stranded_claims(now, grace, switch_at) do
    stale = DateTime.add(now, -stale_claim_seconds(), :second)

    query =
      from(a in Attachment,
        where:
          not is_nil(a.deleted_at) and not is_nil(a.storage_key) and
            a.blob_gc_claimed_at < ^stale,
        limit: @batch,
        select: %{
          id: a.id,
          vault_id: a.vault_id,
          user_id: a.user_id,
          key: a.storage_key,
          claimed_at: a.blob_gc_claimed_at,
          deleted_at: a.deleted_at,
          stamped?: not is_nil(a.delete_op_id)
        }
      )

    rows = Repo.cross_tenant(fn -> Repo.maintenance().all(query) end)

    retention =
      rows
      |> Enum.map(& &1.user_id)
      |> Enum.uniq()
      |> Map.new(&{&1, retention_cutoff(&1, now, grace, switch_at)})

    rows
    |> Enum.reject(&due?(&1, grace, retention[&1.user_id]))
    |> Enum.group_by(& &1.vault_id)
    |> Enum.reduce(0, fn {vault_id, stranded}, n ->
      n + settle_vault(:sweep, vault_id, stranded)
    end)
  end

  # `eligible/2`'s window, for one row already in hand.
  defp due?(row, grace, retention) do
    DateTime.compare(row.deleted_at, grace) == :lt and
      (not row.stamped? or DateTime.compare(row.deleted_at, retention) == :lt)
  end

  defp settle_vault(db, vault_id, stranded) do
    # Storage first, outside the transaction (no I/O under the lock).
    checked =
      Enum.flat_map(stranded, fn row ->
        case Storage.presence(row.key) do
          {:error, reason} -> unknown(row, reason)
          presence -> [{row, presence}]
        end
      end)

    settled =
      transact(db, fn repo ->
        :ok = lock_vault(repo, vault_id)

        Enum.reduce(checked, 0, fn {row, presence}, n ->
          set =
            if presence == :present,
              do: [blob_gc_claimed_at: nil],
              else: [storage_key: nil, blob_gc_claimed_at: nil]

          {count, _} =
            repo.update_all(
              from(a in Attachment,
                where:
                  a.id == ^row.id and a.blob_gc_claimed_at == ^row.claimed_at and
                    not is_nil(a.deleted_at)
              ),
              set: set
            )

          n + count
        end)
      end)

    if settled > 0 do
      Logger.info(
        "attachment_blob_gc: settled stale claims on rows no longer due",
        Metadata.with_category(:info, :oban, total_count: settled)
      )
    end

    settled
  end

  # `:sweep`: every tenant, on the maintenance pool. `{:owner, user_id}`: one
  # user's own rows, in their tenant.
  defp transact(:sweep, fun) do
    repo = Repo.maintenance()
    {:ok, result} = Repo.cross_tenant(fn -> repo.transaction(fn -> fun.(repo) end) end)
    result
  end

  defp transact({:owner, user_id}, fun), do: Repo.with_tenant!(user_id, fn -> fun.(Repo) end)

  defp lock_vault(repo, vault_id) do
    _ =
      repo.all(
        from(v in Vault, where: v.id == ^vault_id, lock: "FOR NO KEY UPDATE", select: v.id)
      )

    :ok
  end

  defp unknown(row, reason) do
    Logger.warning(
      "attachment_blob_gc: blob probe failed, settling the stale claim next run",
      Metadata.with_category(:warning, :oban,
        vault_id: row.vault_id,
        attachment_id: row.id,
        reason: Metadata.safe_reason(reason)
      )
    )

    []
  end

  # Unlocked, and only to find work: every decision is re-made under the
  # locks in `claim/4`.
  defp candidate_vaults(cutoff) do
    stale = DateTime.add(DateTime.utc_now(), -stale_claim_seconds(), :second)

    query =
      from(a in eligible(reapable(stale), cutoff),
        distinct: true,
        order_by: a.vault_id,
        select: {a.vault_id, a.user_id}
      )

    Repo.cross_tenant(fn -> Repo.maintenance().all(query) end)
  end

  defp sweep_vault(vault_id, cutoff, after_id, reaped) do
    case claim(:sweep, vault_id, &eligible(&1, cutoff), after_id) do
      {[], _claimed_at, _last} ->
        reaped

      {claimed, claimed_at, last} ->
        case finish(:sweep, claimed, claimed_at) do
          {:ok, n} when is_binary(last) -> sweep_vault(vault_id, cutoff, last, reaped + n)
          {:ok, n} -> reaped + n
          # The storage client raised: stop this vault (pages already reaped
          # count), leave this batch's claims for the stale threshold, and go
          # on to the next vault.
          :storage_raised -> reaped
        end
    end
  end

  # Phase 1, the claim: ONE short transaction with no I/O.
  #   1. the vault row, FOR NO KEY UPDATE (see the invariant below);
  #   2. the eligible tombstones, FOR UPDATE SKIP LOCKED, with the "no live
  #      row has this key" check re-made as a fresh statement under the lock;
  #   3. `blob_gc_claimed_at` stamped on them. `storage_key` is KEPT.
  # Returns `{[{id, key}], claimed_at, last_id}`; `last_id` is nil on the
  # vault's last page.
  #
  # Invariant the vault lock relies on: a key is only ever minted fresh (every
  # upload) or kept by its own live row (rename, restore, DEK rotation); no
  # path copies a tombstone's key onto a live row. Writers commit key changes
  # under the vault row lock (via `next_seq!`/`lock_seq!`). A future path that
  # copies a tombstone's key must read it AFTER taking that lock, or this
  # re-check cannot see it. Likewise a future undelete must take the vault
  # lock and must not revive a row that carries a fresh `blob_gc_claimed_at`
  # (its blob may be mid-delete, or gone if the run died after it);
  # `Attachments.revive_tombstones/4` is that path, takes the lock and refuses
  # every claimed row (#2195). Finalize also refuses to touch a live row.
  defp claim(db, vault_id, narrow, after_id) do
    claimed_at = DateTime.utc_now()
    stale = DateTime.add(claimed_at, -stale_claim_seconds(), :second)

    transact(db, fn repo ->
      :ok = lock_vault(repo, vault_id)

      query =
        from(a in narrow.(reapable(stale)),
          where: a.vault_id == ^vault_id,
          order_by: a.id,
          limit: @batch,
          lock: "FOR UPDATE SKIP LOCKED",
          select: {a.id, a.storage_key}
        )

      query = if after_id, do: where(query, [a], a.id > ^after_id), else: query
      rows = repo.all(query)
      ids = Enum.map(rows, &elem(&1, 0))

      {_n, _} =
        repo.update_all(from(a in Attachment, where: a.id in ^ids),
          set: [blob_gc_claimed_at: claimed_at]
        )

      {rows, claimed_at, if(length(rows) == @batch, do: List.last(ids))}
    end)
  end

  # The rows of `query` past their window: `grace` for every row, and
  # `retention` too for one an undoable delete stamped. `retention` is never
  # after `grace` (retention floors at a day).
  defp eligible(query, {grace, retention}) do
    where(
      query,
      [a],
      a.deleted_at < ^grace and (is_nil(a.delete_op_id) or a.deleted_at < ^retention)
    )
  end

  # Tombstones that still hold a key no live row has, unclaimed or holding a
  # claim older than the stale threshold (a run that died between claim and
  # finalize).
  defp reapable(stale) do
    from(a in Attachment,
      as: :tomb,
      where:
        not is_nil(a.deleted_at) and not is_nil(a.storage_key) and
          (is_nil(a.blob_gc_claimed_at) or a.blob_gc_claimed_at < ^stale) and
          not exists(
            from(l in Attachment,
              where: l.storage_key == parent_as(:tomb).storage_key and is_nil(l.deleted_at),
              select: 1
            )
          )
    )
  end

  # Phases 2 and 3: delete the claimed blobs outside any transaction, then
  # finalize. Deleted keys: `storage_key` and the stamp cleared, guarded by
  # the key AND this run's stamp, so a row that changed or was re-claimed
  # since is left alone. Failed keys: the stamp cleared, so the next run
  # retries. A crash anywhere here leaves the stamp and the key, and the
  # stale threshold brings the row back. Returns how many were reaped.
  defp finish(db, claimed, claimed_at) do
    case deleted_keys(claimed) do
      {:ok, gone} ->
        {done, failed} = Enum.split_with(claimed, fn {_id, key} -> MapSet.member?(gone, key) end)

        reaped =
          finalize(db, done, claimed_at,
            set: [storage_key: nil, blob_gc_claimed_at: nil],
            label: "deleted"
          )

        _ = finalize(db, failed, claimed_at, set: [blob_gc_claimed_at: nil], label: "released")
        {:ok, reaped}

      :storage_raised ->
        :storage_raised
    end
  end

  defp finalize(_db, [], _claimed_at, _opts), do: 0

  defp finalize(db, rows, claimed_at, set: set, label: label) do
    ids = Enum.map(rows, &elem(&1, 0))
    keys = Enum.map(rows, &elem(&1, 1))

    {_n, matched} =
      transact(db, fn repo ->
        repo.update_all(
          from(a in Attachment,
            where:
              a.id in ^ids and a.storage_key in ^keys and a.blob_gc_claimed_at == ^claimed_at and
                not is_nil(a.deleted_at),
            select: a.id
          ),
          set: set
        )
      end)

    if length(matched) < length(rows), do: log_unmatched(label, ids -- matched, length(rows))

    length(matched)
  end

  # A deleted key whose row no longer matches (went live, changed key, or was
  # re-claimed) may be a live row whose blob is now gone: error, with the ids,
  # so it can be restored from the bucket's noncurrent versions.
  defp log_unmatched("deleted", unmatched, key_count) do
    Logger.error(
      "attachment_blob_gc: blob deleted but its row was not finalized; check these rows",
      Metadata.with_category(:error, :oban,
        key_count: key_count,
        # Joined: the console formatter drops list values.
        attachment_ids: unmatched |> Enum.take(50) |> Enum.join(",")
      )
    )
  end

  defp log_unmatched(label, unmatched, key_count) do
    Logger.warning(
      "attachment_blob_gc: finalize matched fewer rows than it #{label}",
      Metadata.with_category(:warning, :oban,
        key_count: key_count,
        total_count: key_count - length(unmatched)
      )
    )
  end

  # The keys whose blob is gone (`Storage.delete_keys/1`).
  #
  # Only this storage call is rescued: a client that raises is the S3 side
  # failing, and it must not stop the other vaults. Database errors in the
  # claim and finalize are NOT rescued, so the job fails and Oban records it.
  defp deleted_keys(rows) do
    {gone, failed} = rows |> Enum.map(&elem(&1, 1)) |> Storage.delete_keys()

    Enum.each(failed, fn {key, reason} ->
      Logger.warning(
        "attachment_blob_gc: blob delete failed, retrying next run",
        Metadata.with_category(:warning, :oban,
          storage_key: key,
          reason: Metadata.safe_reason(reason)
        )
      )
    end)

    {:ok, gone}
  rescue
    e ->
      Logger.warning(
        "attachment_blob_gc: blob delete raised, its claims retry after the stale threshold",
        Metadata.with_category(:warning, :oban,
          key_count: length(rows),
          reason: Metadata.safe_reason(e)
        )
      )

      :storage_raised
  end
end
