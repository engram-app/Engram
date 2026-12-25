defmodule Engram.Workers.AttachmentUploadExpiry do
  @moduledoc """
  Hourly sweep of abandoned chunked-upload sessions. A session idle for 24h
  (`put_part` bumps `updated_at`, so active uploads are kept) is dropped
  through `Uploads.expire/1`: the row is deleted first, then the multipart
  upload is aborted (or the assembled object deleted). A completed session
  (kept so a retried complete gets its attachment) loses only its row, 24h
  after it completed: its blob is the attachment's. Storage failures are
  logged and skipped; the bucket lifecycle rule is the backstop. Also
  deletes upload links past their `purge_after`
  (`Engram.Attachments.UploadLinks`).

  A second paged pass covers staged (MCP) sessions whose plaintext may
  still be in the staging bucket (`staging_key` set; spec 2026-12-18
  section 10), by start time whatever their `updated_at`: open at
  #{12} h, not committed at #{24} h, or already ended with bytes left (a
  failed delete to retry). Storage first: the row keeps its pointer until
  the staging delete succeeds. It also reports the age of the oldest such
  session, the plaintext-exposure gauge (alert at 2 h).

  Last, the decrypted copies made for MCP downloads whose delete job never
  finished (`Engram.Attachments.DownloadCopies.sweep/2`), and the objects a
  re-seal left behind (`Engram.Attachments.Reseal.sweep/1`).
  """
  use Oban.Worker, queue: :maintenance, max_attempts: 3

  import Ecto.Query

  alias Engram.Attachments.DownloadCopies
  alias Engram.Attachments.Reseal
  alias Engram.Attachments.Upload
  alias Engram.Attachments.UploadLinks
  alias Engram.Attachments.Uploads
  alias Engram.DataMigrations.AttachmentReseal
  alias Engram.Logger.Metadata
  alias Engram.Repo
  alias Engram.Workers.ResealAttachments

  require Logger

  @cutoff_hours 24
  @batch 100
  @link_page 1_000
  @staged_open_hours 12
  @staged_uncommitted_hours 24
  @gauge_event [:engram, :attachments, :staged_plaintext_age]

  @doc "The plaintext-exposure gauge event (`%{age_s: seconds}`, 0 when none)."
  def gauge_event, do: @gauge_event

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(10)

  @impl Oban.Worker
  def perform(_job) do
    # Filtered by the tenant policy, the scan would return [] and report success.
    Repo.maintenance_only(
      "attachment_upload_expiry",
      "RLS is enforced and no maintenance pool is configured",
      fn ->
        now = DateTime.utc_now()
        :ok = sweep(DateTime.add(now, -@cutoff_hours * 3600, :second))
        :ok = sweep_staged(now)
        :ok = staged_gauge(now)
        :ok = DownloadCopies.sweep(Repo.maintenance(), now)
        :ok = Reseal.sweep(now, AttachmentReseal.undo?())
        :ok = ResealAttachments.start_undo()
        purge_links(now)
      end
    )
  end

  # Staged sessions with staging bytes (the `staging_key IS NOT NULL`
  # partial index on `inserted_at`), paged by start time. Each is ended and
  # cleaned (`Uploads.expire_staged/1`) when it is open past 12 h, not
  # committed past 24 h, or already ended; a sealing one under 24 h is left
  # to its job. Keyset paging on `(inserted_at, id)`: each page costs the
  # same however many rows came before, and a row is visited once per run.
  defp sweep_staged(now, last \\ nil) do
    repo = Repo.maintenance()
    open_cut = DateTime.add(now, -@staged_open_hours * 3600, :second)
    sealing_cut = DateTime.add(now, -@staged_uncommitted_hours * 3600, :second)

    batch =
      Repo.cross_tenant(fn ->
        repo.all(staged_page_query(last))
      end)

    if batch == [] do
      :ok
    else
      for up <- batch do
        _ =
          case staged_due(up, open_cut, sealing_cut) do
            # Kept for the status route; the idle pass deletes the row later.
            :retry_delete -> _ = Uploads.release_staging(up)
            :expire -> expire(up)
            :wait -> :ok
          end
      end

      tail = List.last(batch)
      sweep_staged(now, {tail.inserted_at, tail.id})
    end
  end

  @doc false
  # One page of the staged sweep after the `{inserted_at, id}` cursor. The
  # bare `inserted_at >= at` is what lets the `inserted_at` index start the
  # scan at the cursor; the OR alone is a filter, read from the index start.
  def staged_page_query(last) do
    from(u in Upload,
      where: not is_nil(u.staging_key),
      where: ^after_page(last),
      order_by: [asc: u.inserted_at, asc: u.id],
      limit: @batch
    )
  end

  defp after_page(nil), do: true

  defp after_page({at, id}),
    do: dynamic([u], u.inserted_at >= ^at and (u.inserted_at > ^at or u.id > ^id))

  defp staged_due(up, open_cut, sealing_cut) do
    ended? = up.completed_at != nil or up.superseded_at != nil or up.seal_error != nil
    cut = if up.sealing_at == nil, do: open_cut, else: sealing_cut

    cond do
      ended? -> :retry_delete
      DateTime.compare(up.inserted_at, cut) == :lt -> :expire
      true -> :wait
    end
  end

  # The age of the oldest session whose plaintext may still be in the
  # staging bucket (the pointer index's minimum).
  defp staged_gauge(now) do
    repo = Repo.maintenance()

    oldest =
      Repo.cross_tenant(fn ->
        repo.one(from(u in Upload, where: not is_nil(u.staging_key), select: min(u.inserted_at)))
      end)

    age = if oldest, do: max(DateTime.diff(now, oldest, :second), 0), else: 0
    :telemetry.execute(@gauge_event, %{age_s: age}, %{})
    :ok
  end

  # Upload links past `purge_after` (never `expires_at`, the redeem
  # deadline: a redeemed session lives on to its own cap), one page at a
  # time on the `purge_after` index.
  defp purge_links(now) do
    if UploadLinks.purge_expired(Repo.maintenance(), now, @link_page) == @link_page,
      do: purge_links(now),
      else: :ok
  end

  # Pages until a scan finds nothing. Terminates: expire/1 removes the row even
  # when storage fails, and a raising row is skipped via `seen`.
  defp sweep(cutoff, seen \\ []) do
    repo = Repo.maintenance()

    batch =
      Repo.cross_tenant(fn ->
        repo.all(
          from(u in Upload,
            where: u.updated_at < ^cutoff and u.id not in ^seen,
            order_by: u.updated_at,
            limit: @batch
          )
        )
      end)

    if batch == [] do
      :ok
    else
      Enum.each(batch, &expire/1)
      sweep(cutoff, seen ++ Enum.map(batch, & &1.id))
    end
  end

  defp expire(up) do
    Uploads.expire(up)
  rescue
    error ->
      Logger.error(
        "attachment_upload_expiry: expire raised, continuing",
        Metadata.with_category(:error, :sync,
          user_id: up.user_id,
          reason: Metadata.safe_reason(error)
        )
      )
  end
end
