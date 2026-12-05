defmodule Engram.Folders.RenameRefusalTest do
  # Release Q2: a folder rename or move takes the write stop (one folder row,
  # no note row written) unless it merges into a live folder at the target,
  # the one case the cascade still serves. Each other branch that used to
  # fall back (`folder_op cascade reason=<r>`) is now served by the write
  # stop, or refused with `{:error, :folder_unavailable}` (REST 503 with
  # Retry-After, MCP `folder_unavailable`, the wire's `"failed"`, which the
  # plugin retries with backoff, then answers with its per-file fallback)
  # plus ONE `folder_op refused reason=<r>` line shipped to Loki.
  use EngramWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Engram.{Crypto, Folders, Notes, Repo, ServiceConfig}
  alias Engram.Crypto.HMAC
  alias Engram.Folders.{Folder, WriteStop}

  setup :authed_api_conn

  setup %{user: user, vault: vault} do
    {:ok, user} = Crypto.ensure_user_dek(user)

    for i <- 1..3, do: put!(user, vault, "A/n#{i}.md")
    other = put!(user, vault, "Other/o.md")

    # config/test.exs sets :warning.
    previous = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous) end)

    %{user: user, vault: vault, other: other}
  end

  defp put!(user, vault, path) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => "n"}, actor: "api")

    note
  end

  defp sql!(sql, params), do: Repo.query!(sql, params)
  defp dump(id), do: Ecto.UUID.dump!(id)

  # Every note row of the vault as the columns a cascade writes.
  defp note_rows(vault) do
    %{rows: rows} =
      Repo.query!(
        "SELECT id, seq, path_hmac, path_ciphertext, folder_ref_id, deleted_at, updated_at " <>
          "FROM notes WHERE vault_id = $1 ORDER BY id",
        [dump(vault.id)]
      )

    rows
  end

  defp folder_row(user, vault, path) do
    Repo.with_tenant!(user.id, fn ->
      id = Folders.Rows.ids_by_path(user, vault.id, [path])
      if id[path], do: Repo.get!(Folder, id[path])
    end)
  end

  # The write-stop leg called directly, as `Folders.rename/5`'s notes leg does.
  defp leg(user, vault, old, new) do
    Repo.with_tenant(user.id, fn -> Notes.rename_folder_uncascaded(user, vault, old, new) end)
  end

  defp rename_log(user, vault, old, new) do
    capture_log([level: :info], fn ->
      send(self(), {:r, Folders.rename(user, vault, old, new)})
    end)
    |> then(fn log ->
      receive do
        {:r, result} -> {result, log}
      end
    end)
  end

  defp lines(log), do: log |> String.split("\n") |> Enum.filter(&(&1 =~ "folder_op "))

  # A refused op: `{:error, :folder_unavailable}`, no note row changed, one
  # line.
  defp assert_refused(user, vault, reason) do
    before = note_rows(vault)
    {result, log} = rename_log(user, vault, "A", "B")
    assert result == {:error, :folder_unavailable}
    assert note_rows(vault) == before
    assert [line] = lines(log)
    assert line =~ "folder_op refused reason=#{reason}"
    line
  end

  describe "no switch decides it" do
    test "with no folder_ops override a rename writes no note row", %{user: u, vault: v} do
      before = note_rows(v)
      assert {:ok, %{notes: 3, seq: seq}} = Folders.rename(u, v, "A", "B")
      assert is_integer(seq)
      assert note_rows(v) == before
      refute folder_row(u, v, "B").notes_cascaded
    end

    test "folder_ops false is ignored", %{user: u, vault: v} do
      ServiceConfig.put_override(:folder_ops, false)
      before = note_rows(v)
      assert {:ok, %{notes: 3}} = Folders.rename(u, v, "A", "B")
      assert note_rows(v) == before
      refute folder_row(u, v, "B").notes_cascaded
    end

    test "the join features always advertise the folder-op wire" do
      ServiceConfig.put_override(:folder_ops, false)
      assert EngramWeb.UserChannel.features().folder_ops == true
    end
  end

  describe "each former cascade reason" do
    test "no_op: served, nothing written, the count returned", %{user: u, vault: v} do
      before = note_rows(v)
      assert {:ok, {:bare, 3}} = leg(u, v, "A", "A")
      assert {:ok, %{notes: 3}} = Folders.rename(u, v, "A", "A")
      assert note_rows(v) == before
    end

    test "no_old_row: served as nothing to move (REST and MCP answer 404)",
         %{user: u, vault: v} do
      assert {:ok, {:bare, 0}} = leg(u, v, "Nope", "Elsewhere")

      assert {:ok, %{notes: 0, attachments: 0, folders: 0}} =
               Folders.rename(u, v, "Nope", "Elsewhere")
    end

    test "empty: an explicit empty folder's row moves alone", %{user: u, vault: v} do
      {:ok, _} = Folders.create_markers(u, v, ["E"])
      assert {:ok, %{notes: n, folders: f}} = Folders.rename(u, v, "E", "F")
      assert n + f > 0
      assert folder_row(u, v, "F")
      refute folder_row(u, v, "E")
    end

    # The one fallback left: a merge re-points the notes into the target's
    # rows, which one folder row cannot do.
    test "new_folder_exists: a rename onto a live folder merges through the cascade",
         %{user: u, vault: v} do
      # `M` has a row and nothing directly in it: a merge, not a conflict.
      put!(u, v, "M/sub/s.md")
      assert {:ok, {:merge, :new_folder_exists}} = leg(u, v, "A", "M")

      {result, log} = rename_log(u, v, "A", "M")
      assert {:ok, %{notes: 3}} = result
      refute folder_row(u, v, "A")
      assert {:ok, %{path: "M/n1.md"}} = Notes.get_note(u, v, "M/n1.md")
      assert {:ok, %{path: "M/sub/s.md"}} = Notes.get_note(u, v, "M/sub/s.md")
      assert [line] = lines(log)
      assert line =~ "folder_op cascade reason=new_folder_exists result=ok"
    end

    test "a target with a note directly in it stays a conflict, no line",
         %{user: u, vault: v} do
      before = note_rows(v)
      {result, log} = rename_log(u, v, "A", "Other")
      assert result == {:error, :conflict}
      assert note_rows(v) == before
      assert lines(log) == []
    end

    test "merge_raced: a folder appears at the target during the locked move",
         %{user: u, vault: v} do
      Engram.CheckpointInterleave.put_hook(fn
        :folder_move_locked -> {:ok, _} = Folders.create_markers(u, v, ["B"])
        _ -> :ok
      end)

      assert {:ok, {:merge, :merge_raced}} = leg(u, v, "A", "B")
    end

    test "not_derivable: refused", %{user: u, vault: v} do
      sql!("UPDATE notes SET name_stamp = NULL WHERE vault_id = $1", [dump(v.id)])
      assert {:ok, {:refuse, :not_derivable}} = leg(u, v, "A", "B")
      assert_refused(u, v, "not_derivable")
    end

    test "drift: refused", %{user: u, vault: v, other: other} do
      Engram.LegacyNullRefs.allow!()
      sql!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [dump(other.id)])
      assert {:ok, {:refuse, :drift}} = leg(u, v, "A", "B")
      assert_refused(u, v, "drift")
    end

    test "drift under a path with no folder row: refused", %{user: u, vault: v, other: other} do
      Engram.LegacyNullRefs.allow!()
      sql!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [dump(other.id)])

      sql!("UPDATE folders SET deleted_at = now() WHERE vault_id = $1 AND id = $2", [
        dump(v.id),
        dump(folder_row(u, v, "Other").id)
      ])

      assert {:ok, {:refuse, :drift}} = leg(u, v, "Other", "Moved")
    end

    test "unkeyed: refused", %{user: u, vault: v} do
      sql!("UPDATE notes SET name_ci_hmac = NULL, name_key = NULL WHERE vault_id = $1", [
        dump(v.id)
      ])

      assert {:ok, {:refuse, :unkeyed}} = leg(u, v, "A", "B")
      assert_refused(u, v, "unkeyed")
    end

    test "raced once: the op re-plans and moves one folder row", %{user: u, vault: v} do
      counter = :counters.new(1, [])

      Engram.CheckpointInterleave.put_hook(fn
        :folder_move_locked ->
          :counters.add(counter, 1, 1)
          if :counters.get(counter, 1) == 1, do: put!(u, v, "A/late.md")
          :ok

        _ ->
          :ok
      end)

      {result, log} = rename_log(u, v, "A", "B")
      assert {:ok, _} = result
      assert :counters.get(counter, 1) == 2, "the op must have re-planned"
      refute folder_row(u, v, "B").notes_cascaded
      assert {:ok, %{path: "B/n1.md"}} = Notes.get_note(u, v, "B/n1.md")
      assert lines(log) == []
    end

    test "raced on every attempt: conflict, one line", %{user: u, vault: v} do
      counter = :counters.new(1, [])

      Engram.CheckpointInterleave.put_hook(fn
        :folder_move_locked ->
          :counters.add(counter, 1, 1)
          put!(u, v, "A/late#{:counters.get(counter, 1)}.md")
          :ok

        _ ->
          :ok
      end)

      assert_refused(u, v, "raced")
      assert :counters.get(counter, 1) == 2
    end

    test "not_ready (the old stop_off): names not read yet, a move is refused",
         %{user: u, vault: v} do
      Engram.Fixtures.names_off!()
      refute WriteStop.on?()
      assert_refused(u, v, "not_ready")
    end

    test "not_ready: a no-op, a merge and an empty folder do not need it",
         %{user: u, vault: v} do
      Engram.Fixtures.names_off!()
      refute WriteStop.on?()

      assert {:ok, %{notes: 3}} = Folders.rename(u, v, "A", "A")

      {:ok, _} = Folders.create_markers(u, v, ["E"])
      assert {:ok, _} = Folders.rename(u, v, "E", "F")
      assert folder_row(u, v, "F")

      put!(u, v, "M/sub/s.md")
      {result, log} = rename_log(u, v, "A", "M")
      assert {:ok, %{notes: 3}} = result
      assert [line] = lines(log)
      assert line =~ "folder_op cascade reason=new_folder_exists result=ok"
    end

    # M1 (review of Q2): only a change to where a note is (a new or moved
    # note, a rename, a delete) is a race; an edit to its body is not.
    test "a concurrent content edit under the folder is not a race", %{user: u, vault: v} do
      counter = :counters.new(1, [])

      Engram.CheckpointInterleave.put_hook(fn
        :folder_move_locked ->
          :counters.add(counter, 1, 1)

          {:ok, _} =
            Notes.upsert_note(u, v, %{"path" => "A/n1.md", "content" => "edited"}, actor: "api")

          :ok

        _ ->
          :ok
      end)

      {result, log} = rename_log(u, v, "A", "B")
      assert {:ok, %{notes: 3}} = result
      assert :counters.get(counter, 1) == 1, "an edit must not re-plan the op"
      refute folder_row(u, v, "B").notes_cascaded
      assert lines(log) == []
    end

    test "a concurrent note rename under the folder re-plans", %{user: u, vault: v} do
      counter = :counters.new(1, [])

      Engram.CheckpointInterleave.put_hook(fn
        :folder_move_locked ->
          :counters.add(counter, 1, 1)

          if :counters.get(counter, 1) == 1,
            do: {:ok, _} = Notes.rename_note(u, v, "A/n1.md", "A/x.md")

          :ok

        _ ->
          :ok
      end)

      # The hook's rename runs in the op's transaction, so the first
      # attempt's rollback takes it too: the re-plan moves the original.
      {result, _log} = rename_log(u, v, "A", "B")
      assert {:ok, _} = result
      assert :counters.get(counter, 1) == 2, "a rename must re-plan the op"
      assert {:ok, %{path: "B/n1.md"}} = Notes.get_note(u, v, "B/n1.md")
    end
  end

  describe "readiness" do
    # The rollback floor covers what a peer's build reads in prod; the check
    # only stops a connected peer that answers a build too old to read moved
    # folders (a multi-node self-host upgraded in a rolling restart).
    defp fleet(answer),
      do: [peers: fn -> [:"engram@10.0.0.9"] end, multicall: fn _ -> [answer] end]

    test "a connected peer on a build before the S5 readers keeps it not ready" do
      refute WriteStop.on?(fleet({:error, {:exception, :undef, []}}))
      refute WriteStop.on?(fleet({:ok, 1}))
      assert WriteStop.on?(fleet({:ok, 2}))
    end

    test "a deploy window is not a refusal: a peer that does not answer, or none connected" do
      assert WriteStop.on?(fleet({:error, {:erpc, :timeout}}))
      assert WriteStop.on?(peers: fn -> [] end, role: "web", query: "engram.internal")
    end
  end

  describe "the error clients get" do
    setup %{user: u, vault: v} do
      sql!("UPDATE notes SET name_stamp = NULL WHERE vault_id = $1", [dump(v.id)])
      %{user: u, vault: v}
    end

    test "REST: 503 folder_unavailable with a Retry-After", %{conn: conn} do
      conn = post(conn, "/api/folders/rename", %{"old_path" => "A", "new_path" => "B"})
      assert json_response(conn, 503) == %{"error" => "folder_unavailable"}
      assert [_] = get_resp_header(conn, "retry-after")
    end

    test "MCP: folder_unavailable, never \"already exists\"", %{user: u, vault: v} do
      assert {:error, {:folder_unavailable, msg}} =
               Engram.MCP.Handlers.handle("rename_folder", u, v, %{
                 "old_folder" => "A",
                 "new_folder" => "B"
               })

      assert msg =~ "try again"
      refute msg =~ "already exists"
    end

    # The plugin retries `failed` with backoff, then falls back per file
    # (plugin/src/folder-ops.ts `RETRIED_REFUSALS`); `conflict` is final.
    test "wire: failed, which the plugin retries", %{user: u, vault: v} do
      move = %{"op" => "move", "folder_id" => folder_row(u, v, "A").id, "name" => "B"}

      assert Engram.Folders.Wire.apply_op(u, v, Map.put(move, "parent_id", nil), "dev") ==
               {:error, "failed"}
    end
  end

  describe "the refusal line" do
    test "hashed ids only, shipped to Loki", %{user: u, vault: v} do
      sql!("UPDATE notes SET name_stamp = NULL WHERE vault_id = $1", [dump(v.id)])

      line = assert_refused(u, v, "not_derivable")
      assert line =~ HMAC.hash_user_id(u.id)
      assert line =~ HMAC.hash_id(v.id)
      refute line =~ u.id
      refute line =~ v.id
      refute line =~ "A/"

      {{:error, :folder_unavailable}, events} =
        Engram.Test.LogCapture.with_events(fn -> Folders.rename(u, v, "A", "B") end)

      assert [e] =
               Enum.filter(events, fn
                 %{msg: {:string, s}} -> IO.chardata_to_string(s) =~ "folder_op refused"
                 _ -> false
               end)

      assert e.meta[:loki_ship] == true
      assert e.meta[:ship] == "loki"
    end

    test "a served move logs nothing", %{user: u, vault: v} do
      {result, log} = rename_log(u, v, "A", "B")
      assert {:ok, _} = result
      assert lines(log) == []
    end

    test "an unknown reason reads unknown and does not raise", %{user: u, vault: v} do
      log =
        capture_log([level: :info], fn ->
          assert :ok = WriteStop.log_op(u, v, :refused, :a_future_reason, :error)
        end)

      assert [line] = lines(log)
      assert line =~ "folder_op refused reason=unknown result=error"
    end

    test "a malformed caller cannot raise", %{vault: v} do
      capture_log([level: :info], fn ->
        assert :ok = WriteStop.log_op(nil, v, :refused, :drift, :error)
      end)
    end
  end
end
