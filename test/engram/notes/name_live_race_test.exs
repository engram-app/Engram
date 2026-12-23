defmodule Engram.Notes.NameLiveRaceTest do
  # Live notes store no path, so `notes_name_live` alone refuses a second one at
  # a folder and name. Two real connections: a third holds the vault row, both
  # writers pass their lookup and queue on it, then insert one after the other.
  # Rows are COMMITTED and removed on exit.
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Crypto, Notes, Repo, Vaults}
  alias Engram.Notes.CrdtBridge

  setup do
    jobs_before = db(fn -> Repo.one(from(j in Oban.Job, select: max(j.id))) || 0 end)

    {user, vault} =
      db(fn ->
        {:ok, user} = Crypto.ensure_user_dek(insert(:user))
        insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
        {:ok, vault, _} = Vaults.register_vault(user, "Race", Ecto.UUID.generate())
        {user, vault}
      end)

    on_exit(fn ->
      db(fn ->
        Repo.delete_all(from(v in Vaults.Vault, where: v.user_id == ^user.id),
          skip_tenant_check: true
        )

        Repo.delete!(user, skip_tenant_check: true)
        Repo.delete_all(from(j in Oban.Job, where: j.id > ^jobs_before))
      end)
    end)

    %{user: user, vault: vault}
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp rest(u, v, path),
    do: fn -> Notes.upsert_note(u, v, %{"path" => path, "content" => "rest"}, actor: "api") end

  defp socket(u, v, path) do
    fn ->
      {:ok, doc} = CrdtBridge.doc_from_state(nil)

      :ok =
        CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "socket")

      Notes.genesis_crdt_note(u, v, Ecto.UUID.generate(), path, body: doc)
    end
  end

  # Runs `first` and `second` queued on the vault row, in that order.
  defp race(vault, first, second) do
    test = self()

    holder =
      Task.async(fn ->
        db(fn ->
          Repo.transaction(fn ->
            Repo.query!("SELECT 1 FROM vaults WHERE id = $1 FOR UPDATE", [
              Ecto.UUID.dump!(vault.id)
            ])

            send(test, :held)

            receive do
              :release -> :ok
            end
          end)
        end)
      end)

    assert_receive :held, 5_000

    tasks =
      for {writer, waiting} <- [{first, 1}, {second, 2}] do
        task = Task.async(fn -> db(writer) end)
        await_waiting(waiting)
        task
      end

    send(holder.pid, :release)
    Task.await(holder)
    Enum.map(tasks, &Task.await(&1, 15_000))
  end

  defp await_waiting(n, tries \\ 500) do
    %{rows: [[waiting]]} =
      db(fn ->
        Repo.query!(
          "SELECT count(*) FROM pg_stat_activity " <>
            "WHERE wait_event_type = 'Lock' AND datname = current_database()"
        )
      end)

    cond do
      waiting >= n ->
        :ok

      tries == 0 ->
        flunk("writer #{n} never queued on the vault row")

      true ->
        Process.sleep(10)
        await_waiting(n, tries - 1)
    end
  end

  defp live_notes(vault) do
    db(fn ->
      %{rows: [[n]]} =
        Repo.query!(
          "SELECT count(*) FROM notes WHERE vault_id = $1 AND deleted_at IS NULL " <>
            "AND kind = 'note'",
          [Ecto.UUID.dump!(vault.id)]
        )

      n
    end)
  end

  for {label, first, second, path} <- [
        {"two REST creates in the root", :rest, :rest, "n.md"},
        {"two socket creates in a new folder", :socket, :socket, "F/n.md"},
        {"a REST and a socket create", :rest, :socket, "n.md"}
      ] do
    test "#{label}: one note, the second is refused", %{user: u, vault: v} do
      writers = %{rest: &rest/3, socket: &socket/3}
      path = unquote(path)

      assert [{:ok, %{id: id}}, {:error, :version_conflict, %{id: id}}] =
               race(
                 v,
                 writers[unquote(first)].(u, v, path),
                 writers[unquote(second)].(u, v, path)
               )

      assert live_notes(v) == 1
    end
  end

  test "a create against a rename onto its path: one of them is refused", %{user: u, vault: v} do
    {:ok, _} = db(rest(u, v, "old.md"))
    rename = fn -> Notes.rename_note(u, v, "old.md", "n.md") end

    assert [{:ok, _}, {:error, :conflict}] = race(v, rest(u, v, "n.md"), rename)
    assert live_notes(v) == 2
  end
end
