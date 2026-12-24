defmodule Engram.Accounts.Export do
  @moduledoc """
  Account data export: request one, see where it is, download it.

  A request queues `Engram.Workers.AccountExport`, which writes one zip per
  vault to storage. It is a full copy of the user's notes, so it lives
  `ready_ttl_seconds/0` and is then deleted by `ExportExpirySweep`.

  Quotas are `LimitKeys` (free: one ever, paid: one per 24 h, and a size cap).
  Only an export the user got something out of counts, see `spent/1`.
  """

  import Ecto.Query

  alias Engram.Accounts.Export.Estimate
  alias Engram.Accounts.Export.Schema
  alias Engram.Accounts.Export.Store
  alias Engram.Accounts.User
  alias Engram.Billing
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage
  alias Engram.Workers.AccountExport

  # Pre-signed download URL TTL: long enough to start the download, which may
  # then run past it. Re-minted per click and never stored on the row.
  @download_url_ttl_seconds 300

  @ready_ttl_seconds 3 * 86_400

  @doc "Seconds a ready export can be downloaded before it is deleted."
  # No `@spec`: a constant body makes pos_integer() a dialyzer `contract_supertype`.
  def ready_ttl_seconds, do: @ready_ttl_seconds

  @doc """
  Whether exports are offered at all: the `account_export` flag (default off),
  and on SaaS a bucket of their own. The attachments bucket keeps deleted
  versions for weeks there, so an "expired" export would not be gone.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    ServiceConfig.get(:account_export, false) == true and
      (Storage.export_bucket() != nil or
         Application.get_env(:engram, :billing_enabled, false) != true)
  end

  @doc """
  What Settings shows: the newest exports and whether a new one can be
  requested now. `blocked` is nil or the reason `request/1` would give;
  `retry_at` says when a `:rate_exceeded` ends.
  """
  @spec overview(User.t()) :: %{
          exports: [Schema.t()],
          blocked: atom() | nil,
          retry_at: DateTime.t() | nil
        }
  def overview(%User{} = user) do
    exports = list(user, 5)

    blocked =
      if Enum.any?(exports, &(&1.status in [:pending, :running])),
        do: :already_running,
        else: with(:ok <- admit(user), do: nil)

    case blocked do
      {:error, reason} -> %{exports: exports, blocked: reason, retry_at: retry_at(user, reason)}
      reason -> %{exports: exports, blocked: reason, retry_at: nil}
    end
  end

  @doc "Whether `export` holds an archive that can be downloaded now."
  @spec downloadable?(Schema.t()) :: boolean()
  def downloadable?(%Schema{status: :ready, s3_keys: [_ | _], expires_at: at}),
    do: is_nil(at) or DateTime.after?(at, DateTime.utc_now())

  def downloadable?(%Schema{}), do: false

  @doc "Why an export failed, where the user can be told more than that it did."
  @spec failure(Schema.t()) :: :too_large | nil
  def failure(%Schema{status: :failed, error_reason: "too_large"}), do: :too_large
  def failure(%Schema{}), do: nil

  @spec list(User.t(), pos_integer()) :: [Schema.t()]
  def list(%User{} = user, limit \\ 10) do
    Repo.with_tenant!(user.id, fn ->
      Repo.all(
        from(e in Schema,
          where: e.user_id == ^user.id,
          order_by: [desc: e.inserted_at],
          limit: ^limit
        )
      )
    end)
  end

  @spec get(User.t(), String.t()) :: {:ok, Schema.t()} | {:error, :not_found}
  def get(%User{} = user, export_id) do
    with {:ok, id} <- Ecto.UUID.cast(export_id),
         %Schema{} = export <-
           Repo.with_tenant!(user.id, fn -> Repo.get_by(Schema, id: id, user_id: user.id) end) do
      {:ok, export}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Starts the owner's download of archive `part`: a URL that works for a few
  minutes, or `:stream` where the browser cannot reach storage and the app has
  to send the bytes (`open_stream/3`).
  """
  @spec download(User.t(), String.t(), pos_integer()) ::
          {:ok, {:url, String.t()} | :stream} | {:error, atom()}
  def download(%User{} = user, export_id, part) do
    with {:ok, export} <- get(user, export_id) do
      case mint_download_url(export, part) do
        {:ok, %{^part => url}} ->
          :ok = mark_downloaded(export)
          {:ok, {:url, url}}

        {:error, :selfhost_uses_stream} ->
          with {:ok, _entry} <- entry(export, part), do: {:ok, :stream}

        {:error, _} = error ->
          error
      end
    end
  end

  @doc "The bytes of the owner's archive `part`, for a store without download URLs."
  @spec open_stream(User.t(), String.t(), pos_integer()) ::
          {:ok, %{stream: Enumerable.t(), filename: String.t(), size_bytes: non_neg_integer()}}
          | {:error, atom()}
  def open_stream(%User{} = user, export_id, part) do
    with {:ok, export} <- get(user, export_id),
         :ok <- if(downloadable?(export), do: :ok, else: {:error, :not_ready}),
         {:ok, entry} <- entry(export, part) do
      :ok = mark_downloaded(export)

      {:ok,
       %{
         stream: Store.stream(entry),
         filename: filename(export, part),
         size_bytes: entry["size_bytes"]
       }}
    end
  end

  # The first download is what makes a free user's one export count (`spent/1`).
  defp mark_downloaded(export) do
    now = DateTime.utc_now()

    query = from(e in Schema, where: e.id == ^export.id and is_nil(e.downloaded_at))

    _ =
      Repo.with_tenant!(export.user_id, fn ->
        Repo.update_all(query, set: [downloaded_at: now, updated_at: now])
      end)

    :ok
  end

  @doc """
  Marks `export` failed and deletes what it had written. What cannot be deleted
  now stays on the row for `ExportExpirySweep`. An error means the row is gone
  and its archives could not be deleted: nothing remembers them but the caller.
  """
  @spec fail(Schema.t(), String.t()) :: :ok | {:error, term()}
  def fail(%Schema{} = export, reason) do
    save = fn changeset ->
      Repo.with_tenant!(export.user_id, fn -> Repo.update(changeset, stale_error_field: :id) end)
    end

    case save.(Schema.changeset(export, %{status: :failed, error_reason: reason})) do
      {:ok, failed} ->
        _ = purge(failed, save)
        :ok

      # Deleted with its account meanwhile.
      {:error, _} ->
        Store.delete_all(export.user_id, export.id)
    end
  end

  @doc """
  Deletes the archives and open uploads `export` names and saves the row
  (through `save`) with only what could not be deleted, so nothing is ever
  forgotten while it may still exist. Returns those with their reasons.
  """
  @spec purge(Schema.t(), (Ecto.Changeset.t() -> term())) :: [{map(), term()}]
  def purge(%Schema{} = export, save) do
    keys = Store.purge(export.s3_keys || [])
    uploads = Store.purge(export.s3_upload_ids || [])
    changeset = Schema.changeset(export, %{s3_keys: kept(keys), s3_upload_ids: kept(uploads)})
    # `updated_at` says when a failed export failed (`too_large_at/1`).
    _ = save.(Ecto.Changeset.force_change(changeset, :updated_at, export.updated_at))
    keys ++ uploads
  end

  @doc """
  `purge/2` for the open uploads alone, of an export whose archives stay:
  attempts that were cut left them, and they could not be dropped then.
  """
  @spec purge_uploads(Schema.t(), (Ecto.Changeset.t() -> term())) :: [{map(), term()}]
  def purge_uploads(%Schema{} = export, save) do
    uploads = Store.purge(export.s3_upload_ids || [], export.s3_keys || [])
    _ = save.(Schema.changeset(export, %{s3_upload_ids: kept(uploads)}))
    uploads
  end

  defp kept(failed), do: Enum.map(failed, &elem(&1, 0))

  @doc """
  Deletes everything stored of the user's exports, for an account being
  deleted: the rows go with it, so what is returned (for `PurgeExports`) is
  all that remembers an archive that could not be deleted.
  """
  @spec purge_user(Ecto.UUID.t()) :: [map()]
  def purge_user(user_id) do
    exports =
      Repo.with_tenant!(user_id, fn ->
        Repo.all(from(e in Schema, where: e.user_id == ^user_id))
      end)

    user_id |> Store.user_entries(exports) |> Store.purge() |> kept()
  end

  @doc """
  Mint a fresh pre-signed download URL for `part` of a ready export.

  Always re-mints (no caching) so the URL window stays at
  `#{@download_url_ttl_seconds}s` from the moment the user clicks. On
  storage the browser cannot reach (`Store.presign?/0`) returns
  `{:error, :selfhost_uses_stream}` so the caller streams the bytes instead.

  Returns `{:error, :not_ready}` if the export is in any status other
  than `:ready` — non-:ready exports either have no `s3_keys` yet
  (`:pending` / `:running`) or have had them swept (`:expired` /
  `:failed`), and minting a URL would either 404 or expose a stale key.
  """
  @spec mint_download_url(Schema.t(), pos_integer()) ::
          {:ok, %{pos_integer() => String.t()}} | {:error, atom()}
  def mint_download_url(%Schema{status: status}, _part) when status != :ready,
    do: {:error, :not_ready}

  # The download window must not depend on `ExportExpirySweep` having run: it
  # refuses to where RLS is enforced and no maintenance pool is configured.
  def mint_download_url(%Schema{expires_at: %DateTime{} = expires_at} = export, part) do
    if DateTime.before?(expires_at, DateTime.utc_now()),
      do: {:error, :not_ready},
      else: mint_ready_url(export, part)
  end

  def mint_download_url(%Schema{} = export, part), do: mint_ready_url(export, part)

  defp mint_ready_url(%Schema{} = export, part) do
    if Store.presign?() do
      with {:ok, entry} <- entry(export, part) do
        {:ok, %{part => Store.url(entry, filename(export, part), @download_url_ttl_seconds)}}
      end
    else
      {:error, :selfhost_uses_stream}
    end
  end

  defp entry(%Schema{s3_keys: keys}, part) do
    case Enum.find(keys, &(&1["part"] == part)) do
      nil -> {:error, :no_such_part}
      entry -> {:ok, entry}
    end
  end

  # No vault name: it would sit in the URL, and so in storage access logs.
  defp filename(export, part) do
    date = DateTime.to_date(export.ready_at || export.inserted_at)
    "engram-export-#{date}-#{part}.zip"
  end

  @spec request(User.t()) :: {:ok, Schema.t()} | {:error, atom()}
  def request(%User{} = user) do
    with :ok <- admit(user), do: insert_pending(user)
  end

  defp admit(user) do
    with :ok <- if(enabled?(), do: :ok, else: {:error, :disabled}),
         :ok <- rate_limit_check(user),
         do: size_estimate_check(user)
  end

  # `mode: :savepoint` is load-bearing. A concurrent request trips the partial
  # unique index inside `with_tenant/2`'s transaction; without a savepoint to
  # roll back to, its trailing role reset dies with 25P02 and the caller gets a
  # 500 instead of `:already_running`. Same trap as `Vaults.create_vault/2`.
  defp insert_pending(user) do
    changeset =
      Schema.changeset(%Schema{}, %{user_id: user.id, status: :pending, reason: :user_request})

    # Row and job commit together: a row without a job would block the next
    # request until the sweep failed it.
    Repo.with_tenant!(user.id, fn ->
      with {:ok, export} <- Repo.insert(changeset, mode: :savepoint) do
        _job = Oban.insert!(worker_job(export))
        {:ok, export}
      end
    end)
    |> case do
      {:ok, export} ->
        {:ok, export}

      {:error, %Ecto.Changeset{errors: errors} = cs} ->
        if unique_constraint_violation?(errors),
          do: {:error, :already_running},
          else: {:error, cs}
    end
  end

  defp unique_constraint_violation?(errors) do
    Enum.any?(errors, fn {_field, {_msg, opts}} ->
      Keyword.get(opts, :constraint) == :unique
    end)
  end

  # `user_id` lets the worker scope every query with `with_tenant/2` instead of
  # discovering the owner from a row the tenant policy hides from it.
  defp worker_job(export),
    do: AccountExport.new(%{"export_id" => export.id, "user_id" => export.user_id})

  # ── Rate limiting ────────────────────────────────────────────────
  #
  # Two caps are configured in LimitKeys (mutually exclusive by plan default,
  # but an operator override can set both):
  #   - account_exports_lifetime   (free: 1, paid: nil)
  #   - account_export_rate_per_24h (free: nil, paid: 1)
  #
  # In-flight (:pending / :running) rows are excluded from the 24h window too;
  # the unique partial index handles concurrent requests separately so an
  # in-flight retry surfaces as :already_running rather than :rate_exceeded.

  # `Billing.cap/2` returns nil for every "no cap" spelling but hands a MALFORMED
  # override back unchanged (it must, to agree with `check_limit/3` — see its
  # docs). Guarding on `is_integer/1` rather than truthiness keeps a corrupt row
  # from acting as a ceiling: `count >= "5"` is a valid Elixir comparison that
  # silently answers false, which looked fine only by accident of term ordering.
  defp rate_limit_check(%User{} = user) do
    # Each cap guards independently: an operator override can set both on one
    # user, and a first-match `cond` would silently skip the 24h cap.
    with :ok <- check_lifetime_cap(user),
         :ok <- check_24h_cap(user),
         do: if(too_large_at(user), do: {:error, :rate_exceeded}, else: :ok)
  end

  defp check_lifetime_cap(user) do
    case Billing.cap(user, :account_exports_lifetime) do
      cap when is_integer(cap) ->
        if count_exports(user, spent(user)) >= cap,
          do: {:error, :lifetime_exceeded},
          else: :ok

      _ ->
        :ok
    end
  end

  defp check_24h_cap(user) do
    case Billing.cap(user, :account_export_rate_per_24h) do
      cap when is_integer(cap) ->
        if count_exports(user, recent_24h_q(user)) >= cap,
          do: {:error, :rate_exceeded},
          else: :ok

      _ ->
        :ok
    end
  end

  # Filtered to zero these counts would grant unlimited exports, silently.
  defp count_exports(user, query),
    do: Repo.with_tenant!(user.id, fn -> Repo.aggregate(query, :count) end)

  # The exports a user got something out of: downloaded, or still there to be
  # downloaded and not empty. A failed one, an empty one and one that
  # expired before the user came for it leave the quota as it was, so a free
  # user never loses their only export to a missed email.
  defp spent(user) do
    now = DateTime.utc_now()

    from(e in Schema,
      where: e.user_id == ^user.id,
      where:
        (e.status in [:ready, :expired] and not is_nil(e.downloaded_at)) or
          (e.status == :ready and (is_nil(e.size_bytes) or e.size_bytes > 0) and
             (is_nil(e.expires_at) or e.expires_at > ^now))
    )
  end

  defp recent_24h_q(user) do
    from(e in spent(user), where: e.inserted_at >= ^day_ago())
  end

  # When an export of the last 24 h ran out of time, on any plan: it held the
  # export slot for a whole attempt, and would again.
  defp too_large_at(user) do
    query =
      from(e in Schema,
        where: e.user_id == ^user.id and e.status == :failed and e.error_reason == "too_large",
        where: e.updated_at >= ^day_ago(),
        select: max(e.updated_at)
      )

    Repo.with_tenant!(user.id, fn -> Repo.one(query) end)
  end

  defp day_ago, do: DateTime.add(DateTime.utc_now(), -86_400, :second)

  # When the last thing in the way leaves the 24 h window.
  defp retry_at(user, :rate_exceeded) do
    [cap_filled_at(user), too_large_at(user)]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
    |> then(&(&1 && DateTime.add(&1, 86_400, :second)))
  end

  defp retry_at(_user, _reason), do: nil

  # The oldest export that fills the 24 h cap.
  defp cap_filled_at(user) do
    cap = Billing.cap(user, :account_export_rate_per_24h)

    if is_integer(cap) and cap > 0 do
      query =
        from(e in recent_24h_q(user),
          order_by: [desc: e.inserted_at],
          offset: ^(cap - 1),
          limit: 1,
          select: e.inserted_at
        )

      Repo.with_tenant!(user.id, fn -> Repo.one(query) end)
    end
  end

  # ── Size cap ──────────────────────────────────────────────

  defp size_estimate_check(%User{} = user) do
    case Billing.cap(user, :account_export_max_bytes) do
      cap when is_integer(cap) ->
        if Estimate.account_bytes(user.id) <= cap,
          do: :ok,
          else: {:error, :too_large}

      # nil (no cap) or a malformed override. Fails OPEN on purpose: this is a
      # user pulling their own data out, and a corrupt limit row must not be the
      # thing that traps it. Without this clause the case raised, which is a 500
      # rather than an export.
      _ ->
        :ok
    end
  end
end
