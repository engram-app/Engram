defmodule Engram.Notes.SyncPathCopiesTest do
  @moduledoc """
  Copies of note content on the sync write path (perf/sync-path-copies).

  Each test pins one avoidable copy or one copy held past its use: it fails
  while the copy is made (or kept) and passes once it is gone, and checks the
  stored content stays byte-identical.

  "Held" is measured as the bytes of off-heap binaries a process still
  references (`:erlang.process_info(pid, :binary)`). A long-lived process
  that touched a whole note keeps every such binary until its next garbage
  collection, and an idle process may never collect: before these fixes a
  4 MB note left ~4 MB pinned in its room and ~13 MB in its checkpoint timer
  until the room exited (up to `idle_exit_ms`, 5 min).
  """
  use EngramWeb.ChannelCase, async: false

  alias Engram.{Crypto, Notes, QueryRecorder, Repo, Vaults}
  alias Engram.Notes.{CrdtBridge, CrdtCheckpoint, CrdtRegistry, CrdtRoom}

  @size 1_000_000

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "SyncPathCopies", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp body(n) do
    line = "Lorem ipsum dolor sit amet, \"quoted\" [[Link]] #tag\n"
    binary_part(String.duplicate(line, div(n, byte_size(line)) + 1), 0, n)
  end

  # Off-heap binary bytes `pid` still references (each binary once).
  defp held(pid) do
    {:binary, bins} = :erlang.process_info(pid, :binary)
    bins |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  end

  # Polls until `pid` holds less than `bound` bytes; returns the last reading.
  defp held_settles_below(pid, bound, deadline_ms \\ 3_000) do
    stop = System.monotonic_time(:millisecond) + deadline_ms

    Stream.repeatedly(fn -> held(pid) end)
    |> Enum.reduce_while(nil, fn bytes, _ ->
      cond do
        bytes < bound -> {:halt, bytes}
        System.monotonic_time(:millisecond) > stop -> {:halt, bytes}
        true -> Process.sleep(25) && {:cont, bytes}
      end
    end)
  end

  defp room_pid(note_id) do
    {:global, name} = CrdtRegistry.global_name(note_id)
    :global.whereis_name(name)
  end

  defp timer_pid(room) do
    {:links, links} = Process.info(room, :links)

    Enum.find(links, fn p ->
      is_pid(p) and
        match?(
          {:dictionary, d} when is_list(d),
          Process.info(p, :dictionary)
        ) and
        Keyword.get(elem(Process.info(p, :dictionary), 1), :"$initial_call") ==
          {Engram.Notes.CrdtCheckpointTimer, :init, 1}
    end)
  end

  defp join_crdt(user, vault) do
    {:ok, _, sock} =
      subscribe_and_join(
        user_socket(user),
        EngramWeb.CrdtChannel,
        "crdt:#{user.id}:#{vault.id}",
        %{
          "crdt_proto" => 2
        }
      )

    Ecto.Adapters.SQL.Sandbox.allow(Engram.Repo, self(), sock.channel_pid)
    sock
  end

  # A full STEP1/STEP2 handshake: opens the note's room and syncs `client`.
  defp handshake(sock, note_id, client) do
    {:ok, {:sync_step1, sv}} = Yex.Sync.get_sync_step1(client)
    {:ok, f} = Yex.Sync.message_encode({:sync, {:sync_step1, sv}})
    push(sock, "crdt_msg", %{"doc_id" => note_id, "b64" => Base.encode64(f)})
    assert_push "crdt_msg", %{"doc_id" => ^note_id, "b64" => s2}, 10_000
    {:ok, {:sync, {:sync_step2, u}}} = Yex.Sync.message_decode(Base.decode64!(s2))
    :ok = Yex.apply_update(client, u)
  end

  defp edit(sock, note_id, client, text) do
    {:ok, sv0} = Yex.encode_state_vector(client)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(client, CrdtBridge.text_name()), text)
    {:ok, d} = Yex.encode_state_as_update(client, sv0)
    {:ok, uf} = Yex.Sync.message_encode({:sync, {:sync_update, d}})
    ref = push(sock, "crdt_msg", %{"doc_id" => note_id, "b64" => Base.encode64(uf)})
    assert_reply ref, :ok, _, 10_000
  end

  defp stored_content(user, vault, path) do
    {:ok, note} = Notes.get_note(user, vault, path)
    note.content
  end

  # A read through `Notes.get_note/3` already shows the tail, so it cannot
  # tell when the checkpoint ran. The row's version moves only when one did.
  defp await_checkpoint(note, deadline_ms \\ 10_000) do
    stop = System.monotonic_time(:millisecond) + deadline_ms

    Stream.repeatedly(fn -> Engram.Fixtures.raw_note!(note.id).version end)
    |> Enum.find(fn v ->
      v > note.version or System.monotonic_time(:millisecond) > stop or
        (Process.sleep(25) && false)
    end)
  end

  describe "checkpoint row read" do
    # The checkpoint read the whole row, old body included, on every edit
    # burst. Only history recording (off by default, `:history_recording`)
    # reads the old body (`had_text?/3`, `Revisions.record_write/3`), so a
    # non-recording checkpoint pulled a full ciphertext copy of the note out
    # of Postgres for nothing.
    test "a non-recording checkpoint never reads the old body", %{user: user, vault: vault} do
      # Test config records history; prod (the default) does not.
      prev = Application.get_env(:engram, :history_recording)
      Application.put_env(:engram, :history_recording, false)
      on_exit(fn -> Application.put_env(:engram, :history_recording, prev) end)

      old = body(200_000)
      new = old <> "\nEDIT"

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "c.md", "content" => old}, actor: "api")

      {:ok, raw} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
      {:ok, state} = Crypto.decrypt_crdt_state(raw, user)
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), new)

      {result, queries} =
        QueryRecorder.record(fn -> CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc) end)

      assert result == :ok

      body_reads =
        for %{sql: sql, pid: pid} <- queries,
            pid == self(),
            String.starts_with?(sql, "SELECT"),
            # `NoteBody` reads the body as `substring(content_ct FROM 14)`;
            # the nonce's 13-byte prefix read is not a body copy.
            sql =~ ~r/"content_ct" FROM 14/,
            do: sql

      assert body_reads == [], "checkpoint read the old body:\n#{Enum.join(body_reads, "\n")}"
      assert stored_content(user, vault, "c.md") == new
    end
  end

  describe "long-lived processes let go of a note's bytes" do
    setup do
      prev = Application.get_env(:engram, CrdtRoom)
      Application.put_env(:engram, CrdtRoom, hibernate_after_ms: 100)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:engram, CrdtRoom, prev),
          else: Application.delete_env(:engram, CrdtRoom)
      end)
    end

    # The room is a y_ex GenServer we do not own the loop of, so it cannot
    # return `:hibernate` itself. The snapshot bind decrypted and the full
    # state its STEP2 reply encoded stayed referenced until the room's next
    # collection, which an idle room never runs.
    test "an idle room releases what bind and the handshake allocated", ctx do
      content = body(@size)

      {:ok, note} =
        Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "r.md", "content" => content},
          actor: "api"
        )

      sock = join_crdt(ctx.user, ctx.vault)
      client = CrdtBridge.new_doc()
      handshake(sock, note.id, client)
      assert CrdtBridge.text_of(client) == content

      room = room_pid(note.id)
      bytes = held_settles_below(room, div(@size, 4))
      assert bytes < div(@size, 4), "idle room still holds #{bytes} bytes of a #{@size}-byte note"
    end

    # The checkpoint runs in the timer: the room's encoded state, the row's
    # decrypted state, the union's encoding, its ciphertext, the projected
    # text and its ciphertext, and the base64 fan-out frame (~3.3x the note)
    # were all still referenced by the idle timer after it wrote.
    test "the checkpoint timer releases the checkpoint's bytes", ctx do
      content = body(@size)
      edited = content <> "\nEDIT"

      {:ok, note} =
        Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "t.md", "content" => content},
          actor: "api"
        )

      sock = join_crdt(ctx.user, ctx.vault)
      client = CrdtBridge.new_doc()
      handshake(sock, note.id, client)
      timer = note.id |> room_pid() |> timer_pid()

      edit(sock, note.id, client, edited)
      assert await_checkpoint(note) > note.version

      # The row is visible before the timer finishes its post-commit work;
      # a call is answered only once the tick handler has returned.
      _ = :sys.get_state(timer)
      bytes = held_settles_below(timer, div(@size, 4))
      assert stored_content(ctx.user, ctx.vault, "t.md") == edited
      assert bytes < div(@size, 4), "timer still holds #{bytes} bytes after checkpointing"
    end
  end
end
