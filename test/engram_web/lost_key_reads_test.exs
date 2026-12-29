defmodule EngramWeb.LostKeyReadsTest do
  @moduledoc """
  A read whose key load fails says so, retryably. It never answers "not
  found", an empty list, an empty body or an old path instead (#3466). Every
  key load of each read is lost in its turn (`Engram.LostKey`).
  """
  # async: false because the tests swap the global :key_provider.
  use EngramWeb.ChannelCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Engram.LostKey, only: [lose_key_load: 3, wrong_answers: 3]
  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import EngramWeb.ConnCase, only: [authed_api_conn: 1, call_tool: 3, tool_text: 1]

  alias Engram.Accounts.User
  alias Engram.Attachments
  alias Engram.Crypto
  alias Engram.Crypto.DekUnavailableError
  alias Engram.Folders
  alias Engram.Links
  alias Engram.Links.Parser
  alias Engram.LostKey
  alias Engram.Notes
  alias Engram.Notes.{CrdtBridge, CrdtRegistry, CrdtUpdateLog}
  alias Engram.Repo
  alias Engram.Search
  alias Engram.Workers.{CheckpointNote, RewriteNoteLinks}

  @endpoint EngramWeb.Endpoint

  @key_error {503, %{"error" => "dek_unavailable"}}

  setup do
    LostKey.use_kms()
    LostKey.kms_works()

    ctx = authed_api_conn(%{conn: build_conn()})
    insert(:subscription, user: ctx.user, tier: "pro", status: "active")
    body = %{path: "F/a.md", content: "---\ntype: idea\ntags: [x]\n---\nhello", mtime: 1.0e9}
    assert %{"note" => %{"id" => id}} = json_response(post(ctx.conn, "/api/notes", body), 200)
    file = %{path: "F/a.png", content_base64: Base.encode64("png"), mtime: 1.0e9}
    assert json_response(post(ctx.conn, "/api/attachments", file), 200)
    assert json_response(post(ctx.conn, "/api/folders", %{folder: "F"}), 201)
    assert %{"folders" => folders} = json_response(get(ctx.conn, "/api/folders"), 200)
    folder_id = Enum.find(folders, &(&1["name"] == "F"))["id"]
    LostKey.no_key_cache()
    user = Repo.get!(User, ctx.user.id, skip_tenant_check: true)
    Map.merge(ctx, %{user: user, id: id, folder_id: folder_id})
  end

  # `{status, body}` as a client gets it; a raise is the status it renders as.
  defp ask(conn, url) do
    conn = get(conn, url)

    case Jason.decode(conn.resp_body) do
      {:ok, body} -> {conn.status, body}
      {:error, _} -> {conn.status, conn.resp_body}
    end
  rescue
    e in DekUnavailableError -> {Plug.Exception.status(e), %{"error" => "dek_unavailable"}}
  end

  # A note whose body is in the update log only, as a device that just made it
  # leaves it.
  defp in_log!(user, vault, path, text) do
    id = Ecto.UUID.generate()
    {:ok, _} = Notes.genesis_crdt_note(user, vault, id, path)
    {:ok, doc} = CrdtBridge.doc_from_state(nil)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), text)
    {:ok, update} = Yex.encode_state_as_update(doc)
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update, user, id)

    Repo.with_tenant!(user.id, fn ->
      Repo.insert!(%CrdtUpdateLog{
        note_id: id,
        user_id: user.id,
        vault_id: vault.id,
        update_ciphertext: ct,
        update_nonce: nonce,
        inserted_at: DateTime.utc_now()
      })
    end)

    id
  end

  defp move_folder!(user, vault, old, new) do
    {:ok, {:ok, _}} =
      Repo.with_tenant(user.id, fn -> Notes.rename_folder_uncascaded(user, vault, old, new) end)
  end

  defp join!(user, vault) do
    {:ok, _, socket} =
      subscribe_and_join(
        user_socket(user),
        EngramWeb.CrdtChannel,
        "crdt:#{user.id}:#{vault.id}",
        %{"crdt_proto" => 2}
      )

    socket
  end

  for {name, url} <- [
        note: "/api/notes/F/a.md",
        folders: "/api/folders",
        explicit_folders: "/api/folders/explicit",
        folder_notes: "/api/folders/list?folder=F",
        folder_notes_by_id: "/api/folders/by-id/:folder/notes",
        tags: "/api/tags",
        types: "/api/types",
        fields: "/api/fields",
        attachment: "/api/attachments/F/a.png?raw=1",
        manifest: "/api/sync/manifest",
        tree: "/api/vault/tree"
      ] do
    test "GET #{name} answers in full or 503", %{conn: conn, user: user, folder_id: folder_id} do
      url = String.replace(unquote(url), ":folder", folder_id)
      assert {200, _body} = ask(conn, url)
      lose_key_load(user, :from, 0)
      assert {@key_error, _log} = with_log(fn -> ask(conn, url) end)

      assert wrong_answers(user, fn -> ask(conn, url) end, &(&1 == @key_error)) == []
    end
  end

  test "a body still in the log is never read as empty", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    id = in_log!(user, vault, "F/g.md", "the whole body")

    reads = [
      by_path: fn -> ask(conn, "/api/notes/F/g.md") end,
      by_id: fn -> ask(conn, "/api/notes/by-id/#{id}") end,
      batch: fn ->
        for {_, fetch} <- Notes.get_notes_within(user, vault, ["F/g.md"], 1_000_000),
            do: fetch.().content
      end,
      feed: fn ->
        {:ok, page} = Notes.list_changes_by_seq(user, vault, 0)
        for c <- page.changes, c.id == id, do: c.content
      end
    ]

    for {name, read} <- reads do
      assert inspect(read.()) =~ "the whole body"
      assert {name, wrong_answers(user, read, &(&1 == @key_error))} == {name, []}
    end
  end

  test "a listing never shows a moved note or file at its old path", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    move_folder!(user, vault, "F", "G")

    for url <- ["/api/sync/manifest", "/api/vault/tree"] do
      read = fn ->
        with {200, body} <- ask(conn, url),
             do: for(kind <- ["notes", "attachments"], item <- body[kind], do: item["path"])
      end

      assert read.() == ["G/a.md", "G/a.png"]
      assert {url, wrong_answers(user, read, &(&1 == @key_error))} == {url, []}
    end
  end

  test "a rename of a canvas never falls back to its stored text", ctx do
    %{user: user, vault: vault} = ctx
    board = ~s({"nodes":[{"id":"n1","type":"text","text":"old","x":0,"y":0}],"edges":[]})
    move = fn from, to -> Notes.rename_note(user, vault, from, to) end

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "0.canvas", "content" => board}, actor: "api")

    # The stored body is behind the document, which has every card.
    Repo.with_tenant!(user.id, fn ->
      {:ok, stale} =
        Crypto.encrypt_note_fields(%{content: ~s({"nodes":[],"edges":[]})}, user, note.id)

      Engram.Fixtures.write_note_body!(
        note.id,
        Map.take(stale, [:content_ciphertext, :content_nonce])
      )
    end)

    state = fn ->
      Repo.with_tenant!(user.id, fn ->
        {:ok, state} = Crypto.decrypt_crdt_state(Engram.Fixtures.raw_note!(note.id), user)
        {:ok, doc} = CrdtBridge.doc_from_state(state)
        CrdtBridge.project(doc, "a.canvas")
      end)
    end

    LostKey.each_lost_key_load(
      user,
      :once,
      fn n ->
        {:ok, now} = Notes.get_note_by_id(user, vault, note.id)
        {now.path, "#{n + 1}.canvas"}
      end,
      fn {from, to} -> move.(from, to) end,
      fn n, _paths, _reply -> assert {n, state.() =~ "n1"} == {n, true} end
    )
  end

  # The key is a permanent failure, not a retryable one, and the log keeps its
  # rows: nobody can read them without a key.
  test "a user with no key", %{user: user, vault: vault} do
    id = in_log!(user, vault, "F/g.md", "the whole body")
    keyless = %{user | encrypted_dek: nil}

    # No row, nothing to open: no key is asked for.
    doc = CrdtBridge.new_doc()
    assert Notes.CrdtPersistence.apply_tail_rows(doc, keyless, id, []) == []

    Repo.update_all(from(u in User, where: u.id == ^user.id), [set: [encrypted_dek: nil]],
      skip_tenant_check: true
    )

    Crypto.DekCache.invalidate(user.id)
    rows = Repo.with_tenant!(user.id, fn -> Notes.CrdtPersistence.tail_rows(id, vault.id) end)
    assert [_] = rows

    error =
      assert_raise DekUnavailableError, fn ->
        Notes.CrdtPersistence.apply_tail_rows(doc, keyless, id, rows)
      end

    assert error.reason == :no_dek
    assert Plug.Exception.status(error) == 500
    assert [_] = Repo.with_tenant!(user.id, fn -> Repo.all(CrdtUpdateLog) end)
  end

  describe "on the sync socket" do
    # The channel and the rooms are their own processes.
    setup do
      Mox.set_mox_global()
      LostKey.kms_works()
    end

    test "a note opened with the key lost is refused, retryably", ctx do
      %{user: user, vault: vault} = ctx
      id = in_log!(user, vault, "F/g.md", "the whole body")
      socket = join!(user, vault)
      {:ok, step1} = Yex.Sync.get_sync_step1(CrdtBridge.new_doc())
      {:ok, frame} = Yex.Sync.message_encode({:sync, step1})
      payload = %{"doc_id" => id, "b64" => Base.encode64(frame)}

      lose_key_load(user, :from, 0)

      capture_log(fn ->
        ref = push(socket, "crdt_msg", payload)
        assert_reply ref, :error, %{reason: "room_unavailable", doc_id: ^id}, 5_000
      end)

      assert CrdtRegistry.lookup(id) == nil
      assert Process.alive?(socket.channel_pid)

      LostKey.key_loads()
      push(socket, "crdt_msg", payload)
      assert_push "crdt_msg", %{"doc_id" => ^id, "b64" => b64}, 5_000
      {:ok, {:sync, {:sync_step2, update}}} = Yex.Sync.message_decode(Base.decode64!(b64))
      {:ok, doc} = CrdtBridge.doc_from_state(update)
      assert CrdtBridge.project(doc, "F/g.md") == "the whole body"
      GenServer.stop(CrdtRegistry.lookup(id))
    end

    test "a catch-up with the key lost keeps the socket", %{user: user, vault: vault} do
      id = in_log!(user, vault, "F/g.md", "the whole body")
      socket = join!(user, vault)

      replies =
        LostKey.each_lost_key_load(
          user,
          :once,
          & &1,
          fn _ ->
            ref = push(socket, "crdt_catchup_since", %{})
            assert_receive %Phoenix.Socket.Reply{ref: ^ref} = reply, 5_000
            reply
          end,
          fn
            n, _, %{status: :ok, payload: %{changes: changes}} ->
              content = for c <- changes, c.id == id, do: c.content
              assert {n, content} == {n, ["the whole body"]}

            n, _, %{status: :error, payload: payload} ->
              assert {n, payload} == {n, %{reason: "catchup_failed"}}
          end
        )

      assert Enum.any?(replies, &(&1.status == :error))
      assert Process.alive?(socket.channel_pid)
    end
  end

  test "a checkpoint whose key is lost at the snapshot is retried", ctx do
    %{user: user, vault: vault, id: id} = ctx
    lose_key_load(user, :from, 0)

    assert_raise DekUnavailableError, fn ->
      CheckpointNote.rebuild_detached(user.id, vault.id, id)
    end
  end

  for {how, rename} <- [folder: "its folder moved", note: "it was renamed in place"] do
    test "a link rewrite after #{rename} never loses the old path", ctx do
      %{user: user, vault: vault, id: id} = ctx

      {:ok, _} =
        case unquote(how) do
          :folder -> Folders.rename(user, vault, "F", "G")
          :note -> Notes.genesis_crdt_note(user, vault, id, "F/b.md", origin: "web")
        end

      jobs = all_enqueued(worker: RewriteNoteLinks)
      assert jobs != []

      lost = :telemetry_test.attach_event_handlers(self(), [[:engram, :links, :rewrite, :failed]])

      # The same note each time, its link written back.
      link = fn _n ->
        note = %{"path" => "S.md", "content" => "[[F/a]]"}
        {:ok, source} = Notes.upsert_note(user, vault, note, actor: "api")
        Links.replace_links(user, vault, source.id, Parser.extract("[[F/a]]"))
      end

      replies =
        LostKey.each_lost_key_load(
          user,
          :once,
          link,
          fn _ -> Enum.map(jobs, &perform_job(RewriteNoteLinks, &1.args)) end,
          fn n, _, reply ->
            assert match?({:raised, _}, reply) or Enum.all?(reply, &(&1 == :ok)),
                   "load #{n}: #{inspect(reply)}"

            for reason <- [:old_path_unrecoverable, :target_gone],
                do: refute_received({_, ^lost, _, %{reason: ^reason}}, "load #{n}: #{reason}")
          end
        )

      assert length(replies) > 1
      assert Enum.all?(List.last(replies), &(&1 == :ok))

      assert {:ok, %{content: content}} =
               Notes.get_note(user, vault, "S.md")

      refute content =~ "[[F/a]]"
    end
  end

  test "a search whose key is lost fails as that", %{user: user, vault: vault} do
    lose_key_load(user, :from, 0)

    {reply, _log} = with_log(fn -> Search.search(user, vault, "hello", mode: :keyword) end)
    assert {:error, reason} = reply
    assert Crypto.transient_dek_error?(reason)
  end

  test "an AI call that names its vault is never told there is none", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    call = fn -> tool_text(call_tool(conn, "list_tags", %{"vault_id" => vault.name})) end

    assert call.() =~ "x"
    assert wrong_answers(user, call, &(&1 =~ "This is temporary.")) == []
  end

  test "a restore whose key is lost keeps the reason", %{user: user, vault: vault, id: id} do
    :ok = Notes.delete_note(user, vault, "F/a.md")
    cutoff = DateTime.add(DateTime.utc_now(), -1, :day)
    lose_key_load(user, :from, 0)

    assert {:error, reason} = Notes.plan_restore(user, vault, {:ids, [id]}, cutoff)
    assert Crypto.transient_dek_error?(reason)
  end

  test "a file whose key is lost is not called damaged", %{user: user, vault: vault} do
    read = fn ->
      with {:ok, %{content: content}} <- Attachments.get_attachment(user, vault, "F/a.png"),
           do: content |> elem(1) |> Enum.map_join(fn {:ok, bytes} -> bytes end)
    end

    assert read.() == "png"
    key_error? = &match?({:error, {:kms_decrypt_failed, _}}, &1)
    assert wrong_answers(user, read, key_error?) == []
  end
end
