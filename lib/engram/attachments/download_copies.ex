defmodule Engram.Attachments.DownloadCopies do
  @moduledoc """
  Direct downloads for MCP agents (spec
  `docs/superpowers/specs/2026-12-24-mcp-direct-downloads.md`). Stored files
  are sealed and an agent holds no key, so a worker decrypts the file into a
  random key of the private staging bucket and the agent GETs it there with
  a presigned URL. The web server never carries the bytes.

  Life of a copy (`Engram.Attachments.DownloadCopy`):

    * `request/4` (web node) reuses the live copy of exactly the stored
      object the row names now, or inserts one with its
      `Engram.Workers.CopyAttachment` job, and waits a few seconds for it.
    * `run/1` (worker) re-checks the owner, the vault and the version, then
      streams the file through `Attachments.load_content/3`, the read every
      download uses (formats 1, 2 and 3), into one multipart upload.
    * Each URL lives 600 s and moves `expires_at`; a copy is handed out for
      an hour at most, then a fresh one is made.
    * `Engram.Workers.DropDownloadCopy` deletes the bytes shortly after the
      last URL expired, or at once when the file, vault or account goes
      (`drop_attachments/2`, `drop_vault/2`, `purge/2`). The hourly expiry
      sweep (`sweep/2`) retries what is left, and the bucket's 1-day
      lifecycle rule is the last backstop.

  Storage first, then the pointer: `object_key` is cleared only once the
  bytes are gone. A job that finishes after its copy was dropped deletes its
  own object, so no order of the two leaves one behind.

  URLs, keys and names never reach a log line, a job arg or telemetry.
  """

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Accounts.Export.InterruptedError
  alias Engram.Accounts.Export.Store
  alias Engram.Accounts.User
  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Direct
  alias Engram.Attachments.DownloadCopy
  alias Engram.Attachments.Format
  alias Engram.Attachments.Uploads
  alias Engram.Logger.Metadata
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage
  alias Engram.Storage.MimeWhitelist
  alias Engram.Vaults.Vault
  alias Engram.Workers.CopyAttachment
  alias Engram.Workers.DropDownloadCopy

  # A copy is handed out this long after it was made; then a new one is.
  @reuse_s 3600
  # Bytes stay this long past the last URL's expiry, for a download that
  # started just before it.
  @grace_s 300
  # How long a copy may wait for a worker, on top of its own run time.
  @queue_allowance_s 1800
  # Copies one user may have in the making: one full `read_notes` call.
  @max_preparing 20
  # Copies one user may start per rolling hour.
  @hourly_copies 600
  # Format 1 is one sealed blob, opened whole: past this it is not copied.
  @max_whole_bytes 32 * 1024 * 1024
  # After a copy failed, its file goes through the server this long.
  @failed_s 300
  # Spent rows are kept for the hourly budget, then purged.
  @keep_rows_s 7200
  @page 100
  @poll_ms 250

  @outcome_event [:engram, :attachments, :download_copy]
  @request_event [:engram, :attachments, :download_target]
  @deleted_event [:engram, :attachments, :download_copy_deleted]
  @age_event [:engram, :attachments, :download_copy_age]

  @type answer ::
          {:ready, %{url: String.t(), expires_at: DateTime.t()}}
          | {:preparing, pos_integer()}
          | :server

  @doc "One copy job's outcome (`%{count, bytes, duration_ms}`, tag `result`)."
  def outcome_event, do: @outcome_event
  @doc "One download answer (`%{count, bytes}`, tag `result`)."
  def request_event, do: @request_event
  @doc "Plaintext deleted (`%{age_s}`: how long it existed)."
  def deleted_event, do: @deleted_event
  @doc "The oldest copy whose bytes may still exist (`%{age_s}`, 0 when none)."
  def age_event, do: @age_event

  @doc "Copies one user may have in the making."
  def max_preparing, do: @max_preparing
  @doc "Copies one user may start per rolling hour."
  def hourly_copies, do: @hourly_copies
  @doc "Seconds bytes stay past the last URL's expiry."
  def grace_seconds, do: @grace_s
  @doc "Seconds a copy is handed out for."
  def reuse_seconds, do: @reuse_s

  @doc """
  Whether MCP downloads go direct: the `mcp_direct_downloads` flag (default
  off), a staging bucket (`STORAGE_STAGING_BUCKET`, unset on self-host) and
  a store that presigns. Off, live copies still expire and are deleted.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    ServiceConfig.get(:mcp_direct_downloads, false) == true and Storage.staging_bucket() != nil and
      Direct.supported?()
  end

  # ── Request ────────────────────────────────────────────────────────

  @doc """
  How the caller, already authorized for `vault`, downloads its live row
  `att` (from `Attachments.get_attachment_meta/3`):

    * `{:ready, %{url, expires_at}}`: a presigned GET of the plaintext;
    * `{:preparing, seconds}`: ask again after that long;
    * `:server`: use `GET /api/attachments/*path` (off, an empty file, a
      file too large to copy, one still being verified, a spent hourly
      budget, or a copy that just failed).

  `:wait_until` (monotonic ms) bounds the wait for a new copy; the default
  is `wait_deadline/0`.
  """
  @spec request(map(), map(), Attachment.t(), keyword()) :: answer()
  def request(user, vault, %Attachment{} = att, opts \\ []) do
    {result, answer} =
      if enabled?() do
        deadline = Keyword.get_lazy(opts, :wait_until, &wait_deadline/0)

        with :ok <- copyable(att) do
          user |> acquire(vault, att) |> await(user, vault, att, deadline) |> answer(att)
        end
      else
        server(:disabled)
      end

    :telemetry.execute(@request_event, %{count: 1, bytes: att.size_bytes}, %{result: result})
    answer
  end

  @doc "When a request that starts now stops waiting (`:download_copy_wait_ms`, 8 s)."
  @spec wait_deadline() :: integer()
  def wait_deadline do
    System.monotonic_time(:millisecond) +
      trunc(Application.get_env(:engram, :download_copy_wait_ms, 8_000))
  end

  defp server(why), do: {why, :server}

  defp copyable(%Attachment{size_bytes: size} = att) do
    cond do
      size < 1 -> server(:empty)
      size > Direct.v3_hourly_plaintext_bytes() -> server(:too_large)
      not Format.segmented?(att) and size > @max_whole_bytes -> server(:too_large)
      Attachments.servable(att) != :ok -> server(:unverified)
      true -> :ok
    end
  end

  # Polls a copy in the making until it is decided or the deadline passes.
  # Holds no connection while it sleeps.
  defp await({:preparing, %DownloadCopy{} = copy}, user, vault, att, deadline) do
    left = deadline - System.monotonic_time(:millisecond)

    if left > 0 do
      Process.sleep(min(@poll_ms, left))

      case load(copy.user_id, copy.id) do
        %DownloadCopy{ready_at: nil, dropped_at: nil} = copy ->
          await({:preparing, copy}, user, vault, att, deadline)

        # Ready, or gone: only `acquire/3` hands out a URL.
        _ ->
          acquire(user, vault, att)
      end
    else
      {:preparing, copy}
    end
  end

  defp await(other, _user, _vault, _att, _deadline), do: other

  defp answer({:ready, copy}, att) do
    url =
      Storage.adapter().sign_url(
        copy.object_key,
        [ttl: Direct.url_ttl_seconds(), method: :get, query: response_headers(att)] ++
          Storage.staging_opts()
      )

    {:ready, {:ready, %{url: url, expires_at: copy.expires_at}}}
  end

  defp answer({:preparing, _copy}, att), do: {:preparing, {:preparing, retry_after(att)}}
  defp answer({:server, why}, _att), do: server(why)

  # About 50 MB a second, so a large file is not polled every 5 s.
  defp retry_after(att), do: att.size_bytes |> div(50_000_000) |> max(5) |> min(60)

  # What S3 may set on a presigned GET. It has no `nosniff`: the forced
  # download and the storage origin (no session, no cookies of ours) stand
  # in. No file name: the URL reaches S3's access logs.
  defp response_headers(att) do
    [
      {"response-content-disposition", "attachment"},
      {"response-content-type", MimeWhitelist.servable(att.mime_type)},
      {"response-cache-control", "private, no-store"}
    ]
  end

  # The live copy of the object `att` names, its life extended for one more
  # URL, or a new one with its job, under the user's lock: `{:ready, copy}`,
  # `{:preparing, copy | nil}` or `{:server, why}`.
  defp acquire(user, vault, att) do
    {:ok, result} =
      Repo.with_tenant(user.id, fn ->
        :ok = Repo.advisory_lock!("attachment_download_copy:" <> user.id)
        now = DateTime.utc_now(:second)

        {current, stale} =
          from(c in DownloadCopy,
            where: c.user_id == ^user.id and c.attachment_id == ^att.id and is_nil(c.dropped_at)
          )
          |> Repo.all()
          |> Enum.split_with(&(&1.source_key == att.storage_key))

        # Copies of a version the file no longer has.
        :ok = drop_ids(Enum.map(stale, & &1.id))
        current(List.first(current), user, vault, att, now)
      end)

    result
  end

  defp current(nil, user, vault, att, now) do
    use_ = usage(user, att, now)

    cond do
      use_.failed > 0 ->
        {:server, :failed}

      use_.copies >= @hourly_copies or
          use_.bytes + att.size_bytes > Direct.v3_hourly_plaintext_bytes() ->
        {:server, :budget}

      # Its own files are ahead in the queue: ask again.
      use_.preparing >= @max_preparing ->
        {:preparing, nil}

      true ->
        {:preparing, insert(user, vault, att, now)}
    end
  end

  defp current(%DownloadCopy{ready_at: nil} = copy, _user, _vault, _att, now) do
    if past?(copy.expires_at, now) do
      # No worker finished it in time.
      :ok = fail_ids([copy.id])
      {:server, :failed}
    else
      {:preparing, copy}
    end
  end

  defp current(%DownloadCopy{} = copy, user, vault, att, now) do
    if past?(DateTime.add(copy.ready_at, @reuse_s), now) do
      :ok = drop_ids([copy.id])
      current(nil, user, vault, att, now)
    else
      expires = DateTime.add(now, Direct.url_ttl_seconds())

      # Guarded: the delete job may have dropped it since the read above.
      {n, _} =
        Repo.update_all(
          from(c in DownloadCopy, where: c.id == ^copy.id and is_nil(c.dropped_at)),
          set: [expires_at: expires]
        )

      if n == 1,
        do: {:ready, %{copy | expires_at: expires}},
        else: current(nil, user, vault, att, now)
    end
  end

  # One statement over the user's last hours of copies (their own index).
  defp usage(user, att, now) do
    hour = DateTime.add(now, -3600)
    failed = DateTime.add(now, -@failed_s)

    Repo.one(
      from(c in DownloadCopy,
        where: c.user_id == ^user.id and c.inserted_at > ^DateTime.add(now, -@keep_rows_s),
        select: %{
          copies: filter(count(c.id), c.inserted_at > ^hour),
          bytes: type(coalesce(filter(sum(c.size_bytes), c.inserted_at > ^hour), 0), :integer),
          preparing: filter(count(c.id), is_nil(c.ready_at) and is_nil(c.dropped_at)),
          failed:
            filter(
              count(c.id),
              c.failed_at > ^failed and c.attachment_id == ^att.id and
                c.source_key == ^att.storage_key
            )
        }
      )
    )
  end

  # The row, its copy job and a delete job at the deadline (a crash's
  # backstop), all or nothing.
  defp insert(user, vault, att, now) do
    deadline =
      DateTime.add(now, @queue_allowance_s + div(CopyAttachment.timeout_ms(att.size_bytes), 1000))

    copy =
      Repo.insert!(%DownloadCopy{
        user_id: user.id,
        vault_id: vault.id,
        attachment_id: att.id,
        source_key: att.storage_key,
        size_bytes: att.size_bytes,
        object_key: Storage.download_copy_key(user.id),
        expires_at: deadline
      })

    args = %{"copy_id" => copy.id, "user_id" => user.id}

    {:ok, _} = Oban.insert(CopyAttachment.new(Map.put(args, "size_bytes", att.size_bytes)))
    {:ok, _} = Oban.insert(DropDownloadCopy.new(args, scheduled_at: delete_at(deadline)))
    copy
  end

  defp delete_at(expires_at), do: DateTime.add(expires_at, @grace_s)
  defp past?(at, now), do: DateTime.compare(at, now) != :gt

  # ── The copy job ───────────────────────────────────────────────────

  @doc """
  One run of a copy job: `:ok` once the copy is ready, or was dropped or
  superseded meanwhile (nothing left in storage), `{:error, reason}` to
  retry. A retry starts over.
  """
  @spec run(map()) :: :ok | {:error, term()}
  def run(%{"copy_id" => id, "user_id" => user_id}) do
    with %DownloadCopy{ready_at: nil, dropped_at: nil} = copy <- load(user_id, id),
         {:ok, user, att} <- source(copy) do
      copy(copy, user, att)
    else
      # The file was deleted, moved out or overwritten since the request.
      {:stale, copy} -> end_copy(copy, :stale)
      _ -> :ok
    end
  end

  @doc """
  The last attempt failed: the copy ends, and the server route serves the
  file. An error means the storage delete failed too: the row keeps its
  pointer, so the delete job and the hourly sweep still remove the bytes.
  """
  @spec give_up(map()) :: :ok | {:error, {:storage, String.t()}}
  def give_up(%{"copy_id" => id, "user_id" => user_id}) do
    case load(user_id, id) do
      %DownloadCopy{ready_at: nil, dropped_at: nil} = copy -> end_copy(copy, :failed)
      _ -> :ok
    end
  end

  # Tenant, vault and version again, at job time.
  defp source(copy) do
    att =
      Repo.with_tenant!(copy.user_id, fn ->
        Repo.one(
          from(a in Attachment,
            join: v in Vault,
            on: v.id == a.vault_id and v.user_id == ^copy.user_id and is_nil(v.deleted_at),
            where:
              a.id == ^copy.attachment_id and a.user_id == ^copy.user_id and
                a.vault_id == ^copy.vault_id and a.storage_key == ^copy.source_key and
                is_nil(a.deleted_at)
          )
        )
      end)

    with %Attachment{} <- att,
         :ok <- Attachments.servable(att),
         %User{deleted_at: nil} = user <- Accounts.get_user_uncached(copy.user_id) do
      {:ok, user, att}
    else
      _ -> {:stale, copy}
    end
  end

  defp copy(copy, user, att) do
    started = System.monotonic_time(:millisecond)
    # An earlier attempt's upload.
    _ = Uploads.clear_staging_object(copy.object_key, copy.s3_upload_id)

    {writer, upload} = Store.open(copy.object_key, Storage.staging_bucket())

    result =
      if update_live(copy, s3_upload_id: upload["upload_id"]),
        do: fill(writer, copy, user, att),
        else: {:error, :dropped}

    case result do
      :ok ->
        if ready(copy) do
          outcome(copy, :ready, started)
        else
          lost(copy)
        end

      {:error, :dropped} ->
        _ = Store.abort(upload)
        lost(copy)

      {:error, reason} ->
        _ = Store.abort(upload)
        failed(copy, reason)
    end
  rescue
    # A storage call inside the writer. Its reason only: an exception's own
    # text could carry the key.
    e in InterruptedError -> {:error, {:storage, Metadata.safe_reason(e.reason)}}
  end

  # The object is gone for good: retrying cannot help.
  defp failed(copy, {:storage, reason}) when reason in [:not_found, :blob_missing],
    do: end_copy(copy, :failed)

  defp failed(_copy, {:storage, reason}), do: {:error, {:storage, Metadata.safe_reason(reason)}}
  defp failed(_copy, reason), do: {:error, reason}

  # One plaintext segment in memory at a time, plus the writer's part.
  defp fill(writer, copy, user, att) do
    with {:ok, %{content: content}} <- Attachments.load_content(user, att, lazy: true),
         {:ok, writer} <- write_all(items(content), writer, copy) do
      # Never finished short: the object would look whole.
      if Store.written(writer) == att.size_bytes do
        _ = Store.finish(writer)
        :ok
      else
        {:error, :size_mismatch}
      end
    end
  rescue
    e in InterruptedError -> {:error, {:storage, e.reason}}
  end

  defp items({:segments, stream}), do: stream
  defp items(bytes) when is_binary(bytes), do: [{:ok, bytes}]

  # A dropped copy (its file deleted mid-run) stops at the next part.
  defp write_all(items, writer, copy) do
    Enum.reduce_while(items, {:ok, writer}, fn
      {:ok, bytes}, {:ok, writer} ->
        if live?(copy),
          do: {:cont, {:ok, Store.write(writer, bytes, fn -> :ok end)}},
          else: {:halt, {:error, :dropped}}

      {:error, _} = err, _acc ->
        {:halt, err}
    end)
  end

  defp live?(copy) do
    match?(%DownloadCopy{dropped_at: nil}, load(copy.user_id, copy.id))
  end

  # Ready, with the delete job for its first URL, while still wanted.
  defp ready(copy) do
    now = DateTime.utc_now(:second)
    expires = DateTime.add(now, Direct.url_ttl_seconds())

    Repo.with_tenant!(copy.user_id, fn ->
      if set_live(copy, ready_at: now, expires_at: expires) do
        args = %{"copy_id" => copy.id, "user_id" => copy.user_id}
        {:ok, _} = Oban.insert(DropDownloadCopy.new(args, scheduled_at: delete_at(expires)))
        true
      else
        false
      end
    end)
  end

  # Not this run's to finish: another run made it ready (same key, same
  # bytes: leave it), or it was dropped or its row is gone, and then the
  # object this run may have finished goes.
  defp lost(copy) do
    case load(copy.user_id, copy.id) do
      %DownloadCopy{dropped_at: nil} -> :ok
      nil -> storage_result(clear(copy), :copy)
      %DownloadCopy{} -> copy |> repoint() |> release(:copy)
    end
  end

  # The delete may have run, and cleared the pointer, before this run's
  # object appeared: point at it again first, so a failed delete is retried.
  defp repoint(copy) do
    Repo.with_tenant!(copy.user_id, fn ->
      Repo.update_all(from(c in DownloadCopy, where: c.id == ^copy.id),
        set: [object_key: copy.object_key]
      )
    end)

    copy
  end

  defp clear(copy), do: Uploads.clear_staging_object(copy.object_key, copy.s3_upload_id)

  defp storage_result(:ok, _step), do: :ok

  defp storage_result({:error, reason}, step) do
    :ok = Uploads.staged_cleanup_failed(step, nil, reason)
    {:error, {:storage, Metadata.safe_reason(reason)}}
  end

  defp end_copy(copy, result) do
    now = DateTime.utc_now(:second)
    failed = if result == :failed, do: [failed_at: now], else: []
    _ = update_live(copy, [dropped_at: now] ++ failed)
    :ok = outcome(copy, result, nil)

    case load(copy.user_id, copy.id) do
      # Its row went with the vault or account, whose purge took the bytes.
      nil -> :ok
      # Another run made it ready meanwhile: that copy stays.
      %DownloadCopy{dropped_at: nil} -> :ok
      copy -> release(copy, :copy)
    end
  end

  defp outcome(copy, result, started) do
    ms = if started, do: System.monotonic_time(:millisecond) - started, else: 0

    :telemetry.execute(
      @outcome_event,
      %{count: 1, bytes: copy.size_bytes, duration_ms: ms},
      %{result: result}
    )
  end

  defp update_live(copy, set),
    do: Repo.with_tenant!(copy.user_id, fn -> set_live(copy, set) end)

  # While the copy is still in the making. In the caller's transaction.
  defp set_live(copy, set) do
    {n, _} =
      Repo.update_all(
        from(c in DownloadCopy,
          where: c.id == ^copy.id and is_nil(c.dropped_at) and is_nil(c.ready_at)
        ),
        set: set
      )

    n == 1
  end

  # ── Deletion ───────────────────────────────────────────────────────

  @doc """
  The delete job: `:ok` once the bytes are gone, `{:snooze, seconds}` when a
  later URL moved the expiry, `{:error, reason}` when storage failed.
  """
  @spec expire(map()) :: :ok | {:snooze, pos_integer()} | {:error, term()}
  def expire(%{"copy_id" => id, "user_id" => user_id}) do
    now = DateTime.utc_now(:second)
    due = DateTime.add(now, -@grace_s)

    # Marked in one statement, so a request extending it now either wins
    # (and this snoozes) or finds it dropped.
    Repo.with_tenant!(user_id, fn ->
      Repo.update_all(
        from(c in DownloadCopy,
          where: c.id == ^id and is_nil(c.dropped_at) and c.expires_at <= ^due
        ),
        set: [dropped_at: now]
      )
    end)

    case load(user_id, id) do
      nil -> :ok
      %DownloadCopy{dropped_at: nil} = c -> {:snooze, snooze_s(c, now)}
      copy -> release(copy, :expire)
    end
  end

  defp snooze_s(copy, now), do: copy.expires_at |> delete_at() |> DateTime.diff(now) |> max(1)

  @doc """
  Attachments `ids` were deleted: their copies are handed out no more and
  their bytes go in a job each. In the delete's own transaction, so both
  happen or neither. One indexed statement; none without a staging bucket.
  """
  @spec drop_attachments([Ecto.UUID.t()]) :: :ok
  def drop_attachments([]), do: :ok

  def drop_attachments(ids) do
    if Storage.staging_bucket(),
      do: drop_where(dynamic([c], c.attachment_id in ^ids)),
      else: :ok
  end

  @doc "`drop_attachments/1` for every copy in a vault being deleted."
  @spec drop_vault(Ecto.UUID.t()) :: :ok
  def drop_vault(vault_id) do
    if Storage.staging_bucket(),
      do: drop_where(dynamic([c], c.vault_id == ^vault_id)),
      else: :ok
  end

  defp drop_ids([]), do: :ok
  defp drop_ids(ids), do: drop_where(dynamic([c], c.id in ^ids))

  defp fail_ids(ids), do: drop_where(dynamic([c], c.id in ^ids), failed_at: now())

  defp drop_where(where, set \\ []) do
    {_n, copies} =
      Repo.update_all(
        from(c in DownloadCopy,
          where: is_nil(c.dropped_at),
          where: ^where,
          select: {c.id, c.user_id}
        ),
        set: [dropped_at: now()] ++ set
      )

    for {id, user_id} <- copies do
      {:ok, _} = Oban.insert(DropDownloadCopy.new(%{"copy_id" => id, "user_id" => user_id}))
    end

    :ok
  end

  defp now, do: DateTime.utc_now(:second)

  @doc """
  Deletes the bytes of every copy of `user` (`vault_or_all`: a vault, or
  `:all`) now, before the rows cascade away with a purge. Never blocks it: a
  failure is counted, and the bucket lifecycle bounds the bytes.
  """
  @spec purge(map(), map() | :all) :: :ok
  def purge(user, vault_or_all) do
    if Storage.staging_bucket() do
      where =
        case vault_or_all do
          :all -> true
          %{id: vault_id} -> dynamic([c], c.vault_id == ^vault_id)
        end

      {_n, copies} =
        Repo.with_tenant!(user.id, fn ->
          q = from(c in DownloadCopy, where: c.user_id == ^user.id and not is_nil(c.object_key))

          Repo.update_all(from(c in q, where: ^where, select: c), set: [dropped_at: now()])
        end)

      Enum.each(copies, &release(&1, :delete))
    end

    :ok
  end

  # Bytes, then the pointer. Already gone counts as deleted.
  defp release(%DownloadCopy{object_key: nil}, _step), do: :ok

  defp release(%DownloadCopy{} = copy, step) do
    with :ok <- storage_result(clear(copy), step) do
      {n, _} =
        Repo.with_tenant!(copy.user_id, fn ->
          Repo.update_all(
            from(c in DownloadCopy, where: c.id == ^copy.id and not is_nil(c.object_key)),
            set: [object_key: nil, s3_upload_id: nil]
          )
        end)

      if n == 1 and copy.ready_at do
        age = max(DateTime.diff(now(), copy.ready_at), 0)
        :telemetry.execute(@deleted_event, %{count: 1, age_s: age}, %{})
      end

      :ok
    end
  end

  @doc """
  The hourly backstop on the maintenance `repo`: deletes the bytes of copies
  whose delete job never did, reports the oldest copy's age, and purges rows
  past the budget window.
  """
  @spec sweep(module(), DateTime.t()) :: :ok
  def sweep(repo, now) do
    if Storage.staging_bucket(), do: :ok = sweep_pages(repo, now, nil)

    oldest =
      Repo.cross_tenant(fn ->
        repo.one(
          from(c in DownloadCopy, where: not is_nil(c.object_key), select: min(c.inserted_at))
        )
      end)

    age = if oldest, do: max(DateTime.diff(now, oldest), 0), else: 0
    :telemetry.execute(@age_event, %{age_s: age}, %{})
    purge_rows(repo, DateTime.add(now, -@keep_rows_s))
  end

  # Keyset pages over the rows with bytes, so one that keeps failing is
  # visited once a run and never blocks the next.
  defp sweep_pages(repo, now, last) do
    batch = Repo.cross_tenant(fn -> repo.all(page_query(last)) end)

    for copy <- batch,
        copy.dropped_at != nil or past?(delete_at(copy.expires_at), now),
        do: _ = expire(%{"copy_id" => copy.id, "user_id" => copy.user_id})

    case List.last(batch) do
      nil -> :ok
      tail -> sweep_pages(repo, now, {tail.inserted_at, tail.id})
    end
  end

  defp page_query(last) do
    from(c in DownloadCopy,
      where: not is_nil(c.object_key),
      where: ^after_page(last),
      order_by: [asc: c.inserted_at, asc: c.id],
      limit: @page
    )
  end

  defp after_page(nil), do: true

  defp after_page({at, id}),
    do: dynamic([c], c.inserted_at >= ^at and (c.inserted_at > ^at or c.id > ^id))

  defp purge_rows(repo, before) do
    ids =
      from(c in DownloadCopy,
        where: is_nil(c.object_key) and c.inserted_at < ^before,
        select: c.id,
        limit: 1_000
      )

    {n, _} =
      Repo.cross_tenant(fn ->
        repo.delete_all(from(c in DownloadCopy, where: c.id in subquery(ids)))
      end)

    if n == 1_000, do: purge_rows(repo, before), else: :ok
  end

  defp load(user_id, id) do
    Repo.with_tenant!(user_id, fn ->
      Repo.one(from(c in DownloadCopy, where: c.id == ^id and c.user_id == ^user_id))
    end)
  end
end
