defmodule Engram.Workers.ExportExpirySweepTest do
  @moduledoc """
  #859: an account export is a complete archive of a user's personal data.
  Expired exports (past the 3-day download window) previously persisted in
  S3 indefinitely; the sweep was only ever a TODO comment in AccountExport
  ("Task 15"). GDPR-retention bug, not hygiene.

  Failure semantics under test: a row flips :expired BEFORE its blobs are
  deleted (mint_download_url gates on :ready, so a half-deleted archive is
  never downloadable), failed/malformed keys are RETAINED on the row and
  retried by the next run, and one export's crash never blocks the rest.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.Accounts.Export.Schema
  alias Engram.Storage.InMemory
  alias Engram.Workers.ExportExpirySweep

  defmodule FlakyAdapter do
    @moduledoc false
    def delete(key) do
      cond do
        key in Application.get_env(:engram, :test_raise_keys, []) ->
          raise "kaboom: #{key}"

        key in Application.get_env(:engram, :test_fail_keys, []) ->
          {:error, :signature_mismatch}

        true ->
          InMemory.delete(key)
      end
    end
  end

  setup do
    on_exit(fn ->
      Application.put_env(:engram, :storage, InMemory)
      Application.delete_env(:engram, :test_fail_keys)
      Application.delete_env(:engram, :test_raise_keys)
    end)

    %{user: insert(:user)}
  end

  defp insert_export!(user, attrs) do
    defaults = %{
      user_id: user.id,
      status: :ready,
      reason: :user_request,
      s3_keys: [],
      ready_at: DateTime.utc_now(),
      expires_at: DateTime.add(DateTime.utc_now(), 7, :day)
    }

    %Schema{}
    |> Schema.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!(skip_tenant_check: true)
  end

  defp put_blob!(key) do
    {:ok, _} = InMemory.put(key, "zip-bytes")
    key
  end

  defp reload!(export), do: Repo.get!(Schema, export.id, skip_tenant_check: true)

  test "deletes blobs and expires rows past expires_at", %{user: user} do
    k1 = put_blob!("exports/#{user.id}/part-1.zip")
    k2 = put_blob!("exports/#{user.id}/part-2.zip")

    export =
      insert_export!(user, %{
        s3_keys: [%{"key" => k1}, %{"key" => k2}],
        expires_at: DateTime.add(DateTime.utc_now(), -1, :hour)
      })

    assert :ok = perform_job(ExportExpirySweep, %{})

    refute InMemory.exists?(k1)
    refute InMemory.exists?(k2)

    row = reload!(export)
    assert row.status == :expired
    assert row.s3_keys == []
  end

  test "leaves unexpired ready exports untouched", %{user: user} do
    k = put_blob!("exports/#{user.id}/live.zip")

    export =
      insert_export!(user, %{
        s3_keys: [%{"key" => k}],
        expires_at: DateTime.add(DateTime.utc_now(), 3, :day)
      })

    assert :ok = perform_job(ExportExpirySweep, %{})

    assert InMemory.exists?(k)
    assert reload!(export).status == :ready
  end

  test "ignores non-ready rows with no retained keys", %{user: user} do
    export =
      insert_export!(user, %{
        status: :failed,
        error_reason: "boom",
        expires_at: DateTime.add(DateTime.utc_now(), -3, :day)
      })

    assert :ok = perform_job(ExportExpirySweep, %{})
    assert reload!(export).status == :failed
  end

  test "partial delete failure: row flips :expired, failed key retained and retried",
       %{user: user} do
    k_ok = put_blob!("exports/#{user.id}/ok.zip")
    k_bad = put_blob!("exports/#{user.id}/bad.zip")
    Application.put_env(:engram, :storage, FlakyAdapter)
    Application.put_env(:engram, :test_fail_keys, [k_bad])

    export =
      insert_export!(user, %{
        s3_keys: [%{"key" => k_ok}, %{"key" => k_bad}],
        expires_at: DateTime.add(DateTime.utc_now(), -1, :hour)
      })

    assert :ok = perform_job(ExportExpirySweep, %{})

    refute InMemory.exists?(k_ok)
    assert InMemory.exists?(k_bad)

    row = reload!(export)
    # :expired even though a key survives: mint_download_url gates on
    # :ready, so the half-deleted archive is never offered for download.
    assert row.status == :expired
    assert row.s3_keys == [%{"key" => k_bad}]

    # Next run with the failure cleared reaps the remainder.
    Application.put_env(:engram, :test_fail_keys, [])
    assert :ok = perform_job(ExportExpirySweep, %{})
    refute InMemory.exists?(k_bad)
    assert reload!(export).s3_keys == []
  end

  test "malformed s3_keys entry (no key) is retained + never silently orphaned",
       %{user: user} do
    export =
      insert_export!(user, %{
        s3_keys: [%{"part" => 1}],
        expires_at: DateTime.add(DateTime.utc_now(), -1, :hour)
      })

    assert :ok = perform_job(ExportExpirySweep, %{})

    row = reload!(export)
    assert row.status == :expired
    assert row.s3_keys == [%{"part" => 1}]
  end

  test "what a failed export left behind goes too: archives and open uploads", %{user: user} do
    k = put_blob!("exports/#{user.id}/left.zip")
    open = "exports/#{user.id}/open.zip"
    {:ok, upload_id} = InMemory.start_multipart(open, [])

    export =
      insert_export!(user, %{
        status: :failed,
        s3_keys: [%{"key" => k}],
        s3_upload_ids: [%{"key" => open, "upload_id" => upload_id}]
      })

    assert :ok = perform_job(ExportExpirySweep, %{})
    refute InMemory.exists?(k)
    refute InMemory.multipart_open?(open)
    assert %{status: :failed, s3_keys: [], s3_upload_ids: []} = reload!(export)
  end

  test "a late cleanup does not start the wait after a too-large export again", %{user: user} do
    key = put_blob!("exports/#{user.id}/part-1.zip")

    export =
      user
      |> insert_export!(%{status: :failed, s3_keys: [%{"key" => key}]})
      |> Ecto.Changeset.change(
        error_reason: "too_large",
        updated_at: DateTime.add(DateTime.utc_now(), -25, :hour)
      )
      |> Repo.update!(skip_tenant_check: true)

    assert :ok = perform_job(ExportExpirySweep, %{})
    assert reload!(export).s3_keys == []
    assert Engram.Accounts.Export.overview(user).blocked == nil
  end

  test "an upload completed by a job killed before it said so is deleted", %{user: user} do
    k = put_blob!("exports/#{user.id}/unsaid.zip")

    insert_export!(user, %{
      status: :failed,
      s3_upload_ids: [%{"key" => k, "upload_id" => "completed-already"}]
    })

    # What S3 answers for an upload that was completed.
    Engram.Test.HookedStorage.install()

    Engram.Test.HookedStorage.hook({:abort_multipart_upload, 2}, fn _ ->
      {:error, :no_such_upload}
    end)

    assert :ok = perform_job(ExportExpirySweep, %{})
    refute InMemory.exists?(k)
  end

  test "an export whose job is gone is failed, one still queued is not", %{user: user} do
    long_ago = DateTime.add(DateTime.utc_now(), -2, :hour)
    stuck = insert_export!(user, %{status: :running, expires_at: nil})
    queued = insert_export!(insert(:user), %{status: :running, expires_at: nil})
    fresh = insert_export!(insert(:user), %{status: :pending, expires_at: nil})

    for e <- [stuck, queued] do
      e |> Ecto.Changeset.change(updated_at: long_ago) |> Repo.update!(skip_tenant_check: true)
    end

    {:ok, _} =
      %{"export_id" => queued.id, "user_id" => queued.user_id}
      |> Engram.Workers.AccountExport.new()
      |> Oban.insert()

    assert :ok = perform_job(ExportExpirySweep, %{})
    assert reload!(stuck).status == :failed
    assert reload!(queued).status == :running
    assert reload!(fresh).status == :pending
  end

  test "an export waiting for its next attempt is not abandoned", %{user: user} do
    waiting = insert_export!(user, %{status: :running, expires_at: nil})

    waiting
    |> Ecto.Changeset.change(updated_at: DateTime.add(DateTime.utc_now(), -2, :hour))
    |> Repo.update!(skip_tenant_check: true)

    %{"export_id" => waiting.id, "user_id" => waiting.user_id}
    |> Engram.Workers.AccountExport.new()
    |> Ecto.Changeset.change(state: "retryable", attempt: 4)
    |> Repo.insert!(skip_tenant_check: true)

    assert :ok = perform_job(ExportExpirySweep, %{})
    assert reload!(waiting).status == :running
  end

  test "what an abandoned export wrote goes in the same run", %{user: user} do
    k = put_blob!("exports/#{user.id}/abandoned.zip")
    export = insert_export!(user, %{status: :running, expires_at: nil, s3_keys: [%{"key" => k}]})

    export
    |> Ecto.Changeset.change(updated_at: DateTime.add(DateTime.utc_now(), -2, :hour))
    |> Repo.update!(skip_tenant_check: true)

    assert :ok = perform_job(ExportExpirySweep, %{})
    refute InMemory.exists?(k)
    assert %{status: :failed, s3_keys: []} = reload!(export)
  end

  test "the look for abandoned exports failing does not keep expired ones", %{user: user} do
    k = put_blob!("exports/#{user.id}/due.zip")

    insert_export!(user, %{
      s3_keys: [%{"key" => k}],
      expires_at: DateTime.add(DateTime.utc_now(), -1, :hour)
    })

    # Rolled back with the test's transaction.
    Repo.query!("ALTER TABLE oban_jobs RENAME COLUMN args TO args_gone")

    assert_raise Postgrex.Error, fn -> ExportExpirySweep.perform(%Oban.Job{args: %{}}) end
    refute InMemory.exists?(k)
  end

  test "one export raising does not block the rest", %{user: user} do
    k_boom = put_blob!("exports/#{user.id}/boom.zip")
    k_fine = put_blob!("exports/#{user.id}/fine.zip")
    Application.put_env(:engram, :storage, FlakyAdapter)
    Application.put_env(:engram, :test_raise_keys, [k_boom])

    _boom =
      insert_export!(user, %{
        s3_keys: [%{"key" => k_boom}],
        expires_at: DateTime.add(DateTime.utc_now(), -2, :hour)
      })

    fine =
      insert_export!(user, %{
        s3_keys: [%{"key" => k_fine}],
        expires_at: DateTime.add(DateTime.utc_now(), -1, :hour)
      })

    assert :ok = perform_job(ExportExpirySweep, %{})

    refute InMemory.exists?(k_fine)
    assert reload!(fine).status == :expired
  end
end
