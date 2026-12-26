defmodule Engram.Workers.ProjectVaultIndexRaceTest do
  @moduledoc """
  The projection job against a rename in progress, on REAL connections: job,
  rename and index room each commit on their own (`Sandbox` mode `:auto`, as in
  `EngramWeb.CrdtSeedInterleaveTest`). In the sandbox they share one connection,
  so none of these orders can happen.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Engram.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{CheckpointInterleave, Crypto, Folders, Notes, Repo, Vaults}

  alias Engram.Notes.{
    CrdtIndexDoc,
    CrdtIndexPersistence,
    CrdtIndexRegistry,
    VaultIndexUpdateLog
  }

  alias Engram.Workers.ProjectVaultIndex
  alias Yex.Sync.SharedDoc

  @wait 10_000

  setup do
    :ok = Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)

    user_id = Ecto.UUID.generate()
    on_exit(fn -> CheckpointInterleave.cleanup(user_id) end)

    user =
      insert(:user,
        id: user_id,
        email: "projection-race-#{System.unique_integer([:positive])}@test.com"
      )

    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "ProjectionRace", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  # A rename claims its path, then moves the row. A job that did the move in
  # between made the rename answer `:conflict` for a note that did move.
  test "a rename in progress is left to finish by itself", ctx do
    n = seeded_note(ctx, "Old/a.md")
    room = open_room(ctx)
    test_pid = self()

    attach([:engram, :crdt, :index_claim], fn _meta ->
      if Process.get(:renamer), do: park_once(test_pid, :claimed)
    end)

    rename =
      parked_task(:claimed, fn ->
        Process.put(:renamer, true)
        Notes.rename_note(ctx.user, ctx.vault, "Old/a.md", "New/a.md")
      end)

    wait_until(fn -> tail_rows(ctx) > 0 end)
    assert :ok = run(ctx)
    assert path_of(ctx, n) == "Old/a.md"

    send(rename.pid, :go)
    assert {:ok, _} = Task.await(rename, @wait)
    assert path_of(ctx, n) == "New/a.md"
    close(room)
  end

  test "a folder rename in progress is left to finish by itself", ctx do
    notes = for i <- 1..3, do: note(ctx, "Old/#{i}.md")
    seed_index(ctx, notes)
    room = open_room(ctx)
    test_pid = self()

    CheckpointInterleave.put_hook(fn
      :folder_claimed -> park_once(test_pid, :claimed)
      _ -> :ok
    end)

    rename = parked_task(:claimed, fn -> Folders.rename(ctx.user, ctx.vault, "Old", "New") end)
    wait_until(fn -> tail_rows(ctx) > 0 end)
    assert :ok = run(ctx)
    assert Enum.map(notes, &path_of(ctx, &1)) == Enum.map(notes, & &1.path)

    send(rename.pid, :go)
    assert {:ok, _} = Task.await(rename, @wait)
    assert Enum.map(notes, &path_of(ctx, &1)) == ["New/1.md", "New/2.md", "New/3.md"]
    close(room)
  end

  # The room answers a claim before it writes the claim's tail row.
  test "a rename whose tail row is not written yet is not undone", ctx do
    n = seeded_note(ctx, "Old/b.md")
    room = open_room(ctx)
    test_pid = self()

    attach([:engram, :repo, :query], fn _meta ->
      if self() == room, do: park_once(test_pid, :room_held)
    end)

    rename =
      Task.async(fn -> Notes.genesis_crdt_note(ctx.user, ctx.vault, n.id, "New/b.md") end)

    assert_receive {:room_held, ^room}, @wait
    wait_until(fn -> path_of(ctx, n) == "New/b.md" end)
    job = Task.async(fn -> run(ctx) end)
    # The job waits for the room, or (broken) finishes without asking it.
    early = Task.yield(job, 500)
    send(room, :go)
    assert :ok = if(early, do: elem(early, 1), else: Task.await(job, @wait))

    assert {:ok, _} = Task.await(rename, @wait)
    assert path_of(ctx, n) == "New/b.md"
    close(room)
  end

  # A fold moves tail rows into the snapshot. One that commits between the
  # reader's two reads would hide the rename from both.
  test "a fold during the check does not hide a rename", ctx do
    n = seeded_note(ctx, "Old/c.md")
    test_pid = self()

    attach([:engram, :repo, :query], fn %{query: q} ->
      if self() == test_pid do
        snapshot_read? = q =~ "vault_index_states" and q =~ "state_ciphertext"

        case Process.get(:step, 0) do
          0 when snapshot_read? ->
            Process.put(:step, 1)

          1 ->
            if not Repo.in_transaction?() do
              Process.put(:step, 2)
              rename_and_kill_room(ctx, "Old/c.md", "New/c.md")
              Process.put(:step, 3)
            end

          3 when snapshot_read? ->
            Process.put(:step, 4)

            fold =
              Task.async(fn ->
                CrdtIndexPersistence.fold_roomless(ctx.user, ctx.vault.id, fn _ -> :ok end)
              end)

            Process.put(:fold, {fold, Task.yield(fold, 1_000)})

          _ ->
            :ok
        end
      end
    end)

    assert :ok = run(ctx)
    assert {fold, early} = Process.get(:fold), "the fold never ran"
    assert :ok = if(early, do: elem(early, 1), else: Task.await(fold, @wait))
    assert path_of(ctx, n) == "New/c.md"
  end

  # The rename's row and tail row are committed; the room dies without folding.
  defp rename_and_kill_room(ctx, old, new) do
    room = open_room(ctx)

    fn -> Notes.rename_note(ctx.user, ctx.vault, old, new) end
    |> Task.async()
    |> Task.await(@wait)

    fn -> wait_until(fn -> tail_rows(ctx) > 0 end) end |> Task.async() |> Task.await(@wait)
    ref = Process.monitor(room)
    Process.exit(room, :kill)
    assert_receive {:DOWN, ^ref, :process, ^room, _}, 5_000
  end

  defp run(ctx) do
    ProjectVaultIndex.perform(%Oban.Job{
      args: %{"user_id" => ctx.user.id, "vault_id" => ctx.vault.id},
      inserted_at: DateTime.utc_now()
    })
  end

  defp note(ctx, path) do
    {:ok, note} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => path, "content" => "x"}, actor: "api")

    note
  end

  defp seeded_note(ctx, path) do
    note = note(ctx, path)
    seed_index(ctx, [note])
    note
  end

  defp path_of(ctx, note) do
    {:ok, %{path: path}} = Notes.get_note_by_id(ctx.user, ctx.vault, note.id)
    path
  end

  defp seed_index(ctx, notes) do
    room = open_room(ctx)

    :ok =
      SharedDoc.update_doc(room, fn doc ->
        map = Yex.Doc.get_map(doc, CrdtIndexDoc.map_name())

        Yex.Doc.transaction(doc, fn ->
          Enum.each(notes, &Yex.Map.set(map, &1.path, %{"note_id" => &1.id}))
        end)
      end)

    close(room)
  end

  defp open_room(ctx) do
    {:ok, room} = CrdtIndexRegistry.ensure_observed(ctx.user.id, ctx.vault.id)
    room
  end

  # Waits for the exit fold, so no room writes after `cleanup/1`.
  defp close(room) do
    ref = Process.monitor(room)
    :ok = SharedDoc.unobserve(room)
    assert_receive {:DOWN, ^ref, :process, ^room, _}, 5_000
  end

  defp tail_rows(ctx) do
    Repo.with_tenant!(ctx.user.id, fn ->
      Repo.aggregate(from(l in VaultIndexUpdateLog, where: l.vault_id == ^ctx.vault.id), :count)
    end)
  end

  defp attach(event, fun) do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, event, fn _, _, meta, _ -> fun.(meta) end, nil)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp parked_task(tag, fun) do
    task = Task.async(fun)
    pid = task.pid
    assert_receive {^tag, ^pid}, @wait
    task
  end

  # Holds the calling process at its first visit until the test sends `:go`.
  defp park_once(test_pid, tag) do
    if Process.get({:parked, tag}) == nil do
      Process.put({:parked, tag}, true)
      send(test_pid, {tag, self()})

      receive do
        :go -> :ok
      after
        4_000 -> :ok
      end
    end
  end

  defp wait_until(fun, tries \\ 300)
  defp wait_until(_fun, 0), do: flunk("the state waited for never came")

  defp wait_until(fun, tries) do
    if fun.(), do: :ok, else: Process.sleep(10) && wait_until(fun, tries - 1)
  end
end
