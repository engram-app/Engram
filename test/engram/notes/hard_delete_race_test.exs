defmodule Engram.Notes.HardDeleteRaceTest do
  @moduledoc """
  `FinalizeRevision` can commit a version's `storage_key` while a purge is
  deleting that version. The purge must still queue that blob: the row was the
  only record of its key (#3325). The same for a version whose blob is stored
  but whose key never committed. Real connections, since the bug needs one
  transaction to wait on another's row lock.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Engram.Factory

  alias Engram.{CheckpointInterleave, Crypto, Repo, Storage}
  alias Engram.Notes.{HardDelete, Revision, Revisions}
  alias Engram.Workers.{DeleteBlobs, FinalizeRevision}

  setup do
    CheckpointInterleave.checkout_real!()
    user_id = Ecto.UUID.generate()
    on_exit(fn -> CheckpointInterleave.cleanup(user_id) end)
    n = System.unique_integer([:positive])
    user = insert(:user, id: user_id, email: "hard-delete-race-#{n}@test.com")
    vault = insert(:vault, user: user)
    note = insert(:note, user: user, vault: vault, deleted_at: DateTime.utc_now())

    rev =
      Repo.insert!(
        %Revision{
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          actor: "api",
          origin: "edit",
          session_started_at: DateTime.utc_now()
        },
        skip_tenant_check: true
      )

    %{user: user, vault: vault, note: note, rev: rev}
  end

  for {name, call} <- [strip: :strip_rows!, row_delete: :delete_rows!] do
    @tag call: call
    test "#{name}: a key committed while the delete waits is still queued",
         %{user: user, note: note, rev: rev, call: call} do
      key = "revisions/late/#{rev.id}"
      finalize = hold_uncommitted_key(user, rev, key)

      purge =
        in_other_connection(user, fn ->
          case call do
            :strip_rows! -> HardDelete.strip_rows!(user.id, [note.id])
            :delete_rows! -> HardDelete.delete_rows!([note.id])
          end
          # The job carries no user id, so `cleanup/1` could not find it: the
          # answer is what matters here, not the row.
          |> then(fn {_rows, jobs} -> Repo.rollback(Enum.flat_map(jobs, & &1.args.keys)) end)
        end)

      await_blocked(purge.backend)
      send(finalize.task.pid, :commit)
      assert {:ok, _} = Task.await(finalize.task, 10_000)

      assert {:error, [^key]} = Task.await(purge.task, 10_000)
    end
  end

  # `FinalizeRevision` stores the blob, then writes the key. Its write waits on
  # the purge's uncommitted delete and gives up; its retry finds no row.
  test "a blob stored while the purge runs, whose key write timed out, is queued", ctx do
    %{user: user, vault: vault, rev: rev} = pending_version(ctx)
    key = Storage.revision_key(user.id, vault.id, rev.note_id, rev.id)
    me = self()

    purge =
      in_other_connection(user, fn ->
        {_rows, _jobs} = HardDelete.delete_rows!([rev.note_id])
        send(me, :rows_deleted)

        receive do
          :commit -> :ok
        after
          10_000 -> raise "never told to commit"
        end
      end)

    assert_receive :rows_deleted, 5_000

    finalize =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()
        Repo.query!("SET lock_timeout = '300ms'")

        try do
          FinalizeRevision.finalize_one(rev.id, user)
        rescue
          e in Postgrex.Error -> e.postgres.code
        after
          Repo.query!("RESET lock_timeout")
        end
      end)

    assert Task.await(finalize, 10_000) == :lock_not_available
    assert {:ok, _} = Storage.adapter().get(key)

    send(purge.task.pid, :commit)
    assert {:ok, :ok} = Task.await(purge.task, 10_000)
    assert :ok = FinalizeRevision.finalize_one(rev.id, user)

    assert [job] = blob_jobs(user)
    assert job.args["keys"] == [key]
    # Not deleted right away: an upload still in flight would land after it.
    assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) in 500..600
  end

  for call <- [:strip_rows!, :delete_rows!] do
    @tag call: call
    test "#{call}: a stored blob whose key write was lost is queued", %{call: call} = ctx do
      %{user: user, vault: vault, rev: rev} = pending_version(ctx)
      key = Storage.revision_key(user.id, vault.id, rev.note_id, rev.id)

      {:ok, {_rows, jobs}} =
        Repo.with_tenant(user.id, fn ->
          case call do
            :strip_rows! -> HardDelete.strip_rows!(user.id, [rev.note_id])
            :delete_rows! -> HardDelete.delete_rows!([rev.note_id])
          end
        end)

      assert jobs == [], "the caller deletes these at once, which an upload in flight outlives"
      assert [%{args: %{"keys" => [^key]}}] = blob_jobs(user)
    end
  end

  # The version of the setup, with an outbox copy `FinalizeRevision` can move.
  defp pending_version(%{user: user, vault: vault}) do
    :ok = Storage.InMemory.ensure_table()
    on_exit(fn -> delete_blob_jobs(user) end)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)

    {:ok, note} =
      Engram.Notes.upsert_note(user, vault, %{"path" => "p.md", "content" => "v1"}, actor: "api")

    {:ok, :ok} =
      Repo.with_tenant(user.id, fn ->
        Revisions.record_write(Engram.Fixtures.raw_note!(note.id), "sync", true)
      end)

    rev =
      Repo.one!(
        from(r in Revision, where: r.note_id == ^note.id and not is_nil(r.pending_ciphertext)),
        skip_tenant_check: true
      )

    %{user: user, vault: vault, rev: rev}
  end

  # A `DeleteBlobs` job names its owner only inside its keys, so
  # `CheckpointInterleave.cleanup/1` does not find it.
  defp blob_jobs_query(user) do
    from(j in Oban.Job,
      where:
        j.worker == ^inspect(DeleteBlobs) and
          fragment("strpos(?::text, ?) > 0", j.args, ^user.id)
    )
  end

  defp blob_jobs(user), do: Repo.all(blob_jobs_query(user))

  defp delete_blob_jobs(user) do
    CheckpointInterleave.checkout_real!()
    Repo.delete_all(blob_jobs_query(user))
  end

  # `FinalizeRevision`'s write, held open until told to commit.
  defp hold_uncommitted_key(user, rev, key) do
    me = self()

    held =
      in_other_connection(user, fn ->
        {1, _} =
          Repo.update_all(from(r in Revision, where: r.id == ^rev.id), set: [storage_key: key])

        send(me, :key_written)

        receive do
          :commit -> :ok
        after
          10_000 -> raise "never told to commit"
        end
      end)

    assert_receive :key_written, 5_000
    held
  end

  defp in_other_connection(user, fun) do
    me = self()

    task =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()

        Repo.with_tenant(user.id, fn ->
          %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
          send(me, {:backend, self(), backend})
          fun.()
        end)
      end)

    pid = task.pid
    assert_receive {:backend, ^pid, backend}, 5_000
    %{task: task, backend: backend}
  end

  defp await_blocked(backend, tries \\ 200)
  defp await_blocked(_backend, 0), do: flunk("the delete never waited on the open transaction")

  defp await_blocked(backend, tries) do
    case Repo.query!("SELECT cardinality(pg_blocking_pids($1))", [backend]) do
      %{rows: [[n]]} when n > 0 ->
        :ok

      _ ->
        Process.sleep(25)
        await_blocked(backend, tries - 1)
    end
  end
end
