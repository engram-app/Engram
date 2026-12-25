defmodule Engram.Notes.HardDeleteRaceTest do
  @moduledoc """
  `FinalizeRevision` can commit a version's `storage_key` while a purge is
  deleting that version. The purge must still queue that blob: the row was the
  only record of its key (#3325). Real connections, since the bug needs the
  delete to wait on another transaction's row lock.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Engram.Factory

  alias Engram.{CheckpointInterleave, Repo}
  alias Engram.Notes.{HardDelete, Revision}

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

    %{user: user, note: note, rev: rev}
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
