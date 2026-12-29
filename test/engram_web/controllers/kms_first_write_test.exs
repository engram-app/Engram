defmodule EngramWeb.KmsFirstWriteTest do
  @moduledoc """
  A new user's first write creates their DEK, which AWS KMS wraps. A KMS
  failure there is answered by the one rule of `Crypto.transient_dek_error?/1`
  on every write entry point, and leaves no key and no row behind.
  """
  # async: false because the test swaps the global :key_provider.
  use EngramWeb.ChannelCase, async: false

  import Ecto.Query
  import Phoenix.ConnTest

  import EngramWeb.ConnCase,
    only: [authed_api_conn: 1, call_tool: 3, ensure_external_id: 1, tool_text: 1]

  import ExUnit.CaptureLog
  import Plug.Conn, only: [get_resp_header: 2, put_req_header: 3]

  alias Engram.Accounts.User
  alias Engram.Attachments.Attachment
  alias Engram.Auth.DeviceFlow
  alias Engram.Crypto.DekCache
  alias Engram.MCP.Handlers
  alias Engram.Notes
  alias Engram.Notes.Note
  alias Engram.Repo
  alias Engram.Vaults.Vault

  require Record
  @fields Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl")
  Record.defrecordp(:span, @fields)

  @endpoint EngramWeb.Endpoint

  @temporary [:throttled, :network_error]
  # What a real AWS message can name. It must reach no reply and no log line.
  @secret "arn:aws:kms:us-east-1:000000000000:key/secret"
  @permanent [:access_denied, :key_not_found, {:aws, "DisabledException", @secret}]

  setup do
    original = Application.get_env(:engram, :key_provider)
    Application.put_env(:engram, :key_provider, Engram.Crypto.KeyProvider.AwsKms)
    on_exit(fn -> Application.put_env(:engram, :key_provider, original) end)

    ctx = authed_api_conn(%{conn: build_conn()})
    insert(:subscription, user: ctx.user, tier: "pro", status: "active")
    ctx
  end

  defp kms_fails(error),
    do: stub_wrap(fn _dek -> {:error, error} end)

  # A wrap can take seconds, so it must never hold a transaction (a pool
  # connection, and row locks) while it runs.
  defp stub_wrap(fun) do
    Mox.stub(Engram.AwsKmsMock, :encrypt, fn dek, _context ->
      if Repo.in_transaction?(), do: raise("a KMS wrap inside a transaction")
      fun.(dek)
    end)
  end

  defp kms_works do
    stub_wrap(fn dek -> {:ok, "wrapped" <> dek} end)
    Mox.stub(Engram.AwsKmsMock, :decrypt, fn "wrapped" <> dek, _context -> {:ok, dek} end)
  end

  defp assert_nothing_written(user) do
    assert is_nil(Repo.get!(User, user.id, skip_tenant_check: true).encrypted_dek)
    assert :miss = DekCache.get(user.id)

    for schema <- [Note, Attachment] do
      refute Repo.exists?(from(r in schema, where: r.user_id == ^user.id),
               skip_tenant_check: true
             )
    end
  end

  # The same request while KMS fails for a while, for good, then works.
  defp assert_one_rule(user, request, success) do
    for error <- @temporary do
      kms_fails(error)
      {reply, log} = with_log(request)
      assert json_response(reply, 503) == %{"error" => "dek_unavailable"}
      assert get_resp_header(reply, "retry-after") == ["30"]
      refute log =~ "unexpected error"
      assert_nothing_written(user)
    end

    for error <- @permanent do
      kms_fails(error)
      {reply, log} = with_log(request)
      assert json_response(reply, 500) == %{"error" => "internal"}
      refute reply.resp_body =~ @secret
      refute log =~ @secret
      assert_nothing_written(user)
    end

    kms_works()
    assert json_response(request.(), success)
    assert is_binary(Repo.get!(User, user.id, skip_tenant_check: true).encrypted_dek)
  end

  test "POST /vaults/register", %{conn: conn, user: user} do
    body = %{name: "First", client_id: Ecto.UUID.generate()}
    # The plugin fills the vault itself, so no welcome note is written.
    conn = put_req_header(conn, "x-engram-client", "obsidian")
    vaults = from(v in Vault, where: v.user_id == ^user.id)
    before = Repo.aggregate(vaults, :count, skip_tenant_check: true)

    assert_one_rule(user, fn -> post(conn, "/api/vaults/register", body) end, 201)

    # Only the request that worked made one.
    assert Repo.aggregate(vaults, :count, skip_tenant_check: true) == before + 1
  end

  test "PATCH /vaults/:id", %{conn: conn, user: user, vault: vault} do
    assert_one_rule(user, fn -> patch(conn, "/api/vaults/#{vault.id}", %{name: "New"}) end, 200)
  end

  test "POST /notes", %{conn: conn, user: user} do
    body = %{path: "a.md", content: "hello", mtime: 1_709_234_567.0}
    assert_one_rule(user, fn -> post(conn, "/api/notes", body) end, 200)
  end

  # Its own retryable refusal when the key cannot be created (NotesController.append_response/4).
  test "POST /notes/append", %{conn: conn, user: user} do
    body = %{path: "a.md", text: "hello"}
    kms_fails(:network_error)
    reply = post(conn, "/api/notes/append", body)
    assert %{"error" => "append_unavailable"} = json_response(reply, 503)
    assert get_resp_header(reply, "retry-after") == ["30"]
    assert_nothing_written(user)

    kms_works()
    assert json_response(post(conn, "/api/notes/append", body), 200)
  end

  test "POST /folders", %{conn: conn, user: user} do
    kms_fails(:access_denied)
    reply = post(conn, "/api/folders", %{folder: "A"})
    assert json_response(reply, 500) == %{"error" => "internal_error"}

    for error <- @temporary do
      kms_fails(error)

      for {path, body} <- [
            {"/api/folders", %{folder: "A"}},
            {"/api/folders/batch", %{folders: ["A"]}}
          ] do
        reply = post(conn, path, body)
        assert json_response(reply, 503) == %{"error" => "dek_unavailable"}
        assert get_resp_header(reply, "retry-after") == ["30"]
        assert_nothing_written(user)
      end
    end

    kms_works()
    assert json_response(post(conn, "/api/folders", %{folder: "A"}), 201)
  end

  test "POST /attachments", %{conn: conn, user: user} do
    body = %{path: "a.png", content_base64: Base.encode64("png"), mtime: 1_709_234_567.0}
    assert_one_rule(user, fn -> post(conn, "/api/attachments", body) end, 200)
  end

  test "POST /attachments with a raw body", %{conn: conn, user: user} do
    conn = put_req_header(conn, "content-type", "application/octet-stream")
    path = "/api/attachments?path=a.png&mtime=1709234567"
    assert_one_rule(user, fn -> post(conn, path, "png") end, 200)
  end

  test "renames while the key cannot be loaded", %{conn: conn, user: user} do
    kms_works()
    file = %{path: "a.png", content_base64: Base.encode64("png"), mtime: 1_709_234_567.0}
    note = %{path: "a.md", content: "hello", mtime: 1_709_234_567.0}
    assert json_response(post(conn, "/api/attachments", file), 200)
    assert json_response(post(conn, "/api/notes", note), 200)

    for {path, ext} <- [{"/api/attachments/rename", "png"}, {"/api/notes/rename", "md"}] do
      body = %{old_path: "a.#{ext}", new_path: "b.#{ext}"}

      for {error, status, code} <- [
            {:throttled, 503, "dek_unavailable"},
            {:network_error, 503, "dek_unavailable"},
            {:access_denied, 500, "internal"}
          ] do
        DekCache.invalidate(user.id)
        Mox.stub(Engram.AwsKmsMock, :decrypt, fn _, _ -> {:error, error} end)
        assert json_response(post(conn, path, body), status) == %{"error" => code}
      end

      kms_works()
      assert json_response(post(conn, path, body), 200)
    end
  end

  test "POST /auth/device/authorize for a new vault", %{user: user} do
    user = ensure_external_id(user)
    {:ok, token} = Engram.Auth.Providers.Local.issue_access_token(user.external_id, user.email)
    conn = put_req_header(build_conn(), "authorization", "Bearer #{token}")
    {:ok, auth} = DeviceFlow.start_device_flow("client_1")
    body = %{user_code: auth.user_code, vault_id: "new", vault_name: "Linked"}

    for error <- @temporary do
      kms_fails(error)
      reply = post(conn, "/api/auth/device/authorize", body)
      assert json_response(reply, 503) == %{"error" => "dek_unavailable"}
      assert get_resp_header(reply, "retry-after") == ["30"]
      assert_nothing_written(user)
    end

    # Unchanged: what a refusal answered before.
    kms_fails(:access_denied)
    reply = post(conn, "/api/auth/device/authorize", body)
    assert json_response(reply, 422) == %{"error" => "failed to create vault"}

    # The code is still good for the retry.
    kms_works()
    assert %{"ok" => true} = json_response(post(conn, "/api/auth/device/authorize", body), 200)
  end

  test "an MCP write says to try again", %{conn: conn, user: user} do
    args = %{"path" => "a.md", "content" => "hello"}

    for error <- @temporary do
      kms_fails(error)
      text = tool_text(call_tool(conn, "write_note", args))
      assert text =~ "This is temporary. Nothing was changed. Try again in a minute."
      assert_nothing_written(user)
    end

    kms_fails({:aws, "DisabledException", @secret})
    {text, log} = with_log(fn -> tool_text(call_tool(conn, "write_note", args)) end)
    assert text =~ "Encryption key unavailable"
    refute text =~ "temporary"
    refute text <> log =~ @secret

    kms_works()
    refute tool_text(call_tool(conn, "write_note", args)) =~ "Error"
  end

  test "POST /attachments/rename with no key yet", %{conn: conn, user: user} do
    body = %{old_path: "a.png", new_path: "b.png"}
    assert_one_rule(user, fn -> post(conn, "/api/attachments/rename", body) end, 404)
  end

  test "a raw upload asks KMS once, before its body is read", %{conn: conn, user: user} do
    test_pid = self()
    :application.set_env(:opentelemetry, :traces_exporter, {:otel_exporter_pid, test_pid})
    :otel_simple_processor.set_exporter(:otel_exporter_pid, test_pid)
    conn = put_req_header(conn, "content-type", "application/octet-stream")
    upload = fn -> post(conn, "/api/attachments?path=A/a.png&mtime=1709234567", "png") end

    stub_wrap(fn _dek ->
      send(test_pid, :kms_asked)
      {:error, :network_error}
    end)

    assert json_response(upload.(), 503) == %{"error" => "dek_unavailable"}
    assert_received :kms_asked
    refute_received :kms_asked
    assert_nothing_written(user)

    # One body read across both requests: the one that worked.
    kms_works()
    assert json_response(upload.(), 200)
    assert_receive {:span, span(name: "http.request.body_read")}, 2_000
    refute_receive {:span, span(name: "http.request.body_read")}, 200
  end

  describe "a key that exists but cannot be loaded" do
    setup %{conn: conn} do
      kms_works()
      note = %{path: "A/a.md", content: "hello", mtime: 1_709_234_567.0}
      assert json_response(post(conn, "/api/notes", note), 200)
      :ok
    end

    for {name, path, body, success} <- [
          {"POST /folders", "/api/folders", %{folder: "B"}, 201},
          {"POST /folders/batch", "/api/folders/batch", %{folders: ["B"]}, 201},
          {"POST /folders/rename", "/api/folders/rename", %{old_path: "A", new_path: "C"}, 200},
          {"POST /notes/append", "/api/notes/append", %{path: "A/a.md", text: "more"}, 200},
          {"POST /notes/append to a new note", "/api/notes/append", %{path: "n.md", text: "x"},
           200}
        ] do
      test name, %{conn: conn, user: user} do
        path = unquote(path)
        body = unquote(Macro.escape(body))

        for error <- @temporary do
          key_will_not_load(user, error)
          reply = post(conn, path, body)
          assert json_response(reply, 503) == %{"error" => "dek_unavailable"}
          assert get_resp_header(reply, "retry-after") == ["30"]
        end

        for error <- @permanent do
          key_will_not_load(user, error)
          {reply, log} = with_log(fn -> post(conn, path, body) end)
          assert %{"error" => _} = json_response(reply, 500)
          refute reply.resp_body <> log =~ @secret
        end

        DekCache.invalidate(user.id)
        kms_works()
        assert json_response(post(conn, path, body), unquote(success))
      end
    end
  end

  # #3459: a delete that could not even look for the item answered "deleted".
  describe "a delete while the key cannot be loaded" do
    setup %{conn: conn, user: user} do
      kms_works()
      note = %{path: "A/a.md", content: "hello", mtime: 1_709_234_567.0}
      file = %{path: "A/a.png", content_base64: Base.encode64("png"), mtime: 1_709_234_567.0}
      assert %{"note" => %{"id" => id}} = json_response(post(conn, "/api/notes", note), 200)
      assert json_response(post(conn, "/api/attachments", file), 200)
      # As a request or a socket opened after the key was made holds it.
      %{id: id, user: Repo.get!(User, user.id, skip_tenant_check: true)}
    end

    for {name, method, path} <- [
          {"DELETE /notes/*path", :delete, "/api/notes/A/a.md"},
          {"DELETE /notes/by-id/:id", :delete, "/api/notes/by-id/:id"},
          {"POST /notes/batch-delete", :post, "/api/notes/batch-delete"},
          {"DELETE /folders/*path", :delete, "/api/folders/A?recursive=true"},
          {"DELETE /attachments/*path", :delete, "/api/attachments/A/a.png"}
        ] do
      test name, %{conn: conn, user: user, id: id} do
        path = String.replace(unquote(path), ":id", id)

        request = fn ->
          case unquote(method) do
            :delete ->
              delete(conn, path)

            :post ->
              conn
              |> put_req_header("x-idempotency-key", Ecto.UUID.generate())
              |> post(path, %{ids: [id]})
          end
        end

        for error <- @temporary do
          key_will_not_load(user, error)
          reply = request.()
          assert json_response(reply, 503) == %{"error" => "dek_unavailable"}
          assert get_resp_header(reply, "retry-after") == ["30"]
          assert live(user) == [note: 1, file: 1]
        end

        for error <- @permanent do
          key_will_not_load(user, error)
          {reply, log} = with_log(request)
          assert %{"error" => _} = json_response(reply, 500)
          refute reply.resp_body <> log =~ @secret
          assert live(user) == [note: 1, file: 1]
        end

        DekCache.invalidate(user.id)
        kms_works()
        assert request.().status in [200, 204]
        assert live(user) != [note: 1, file: 1]
      end
    end

    # The controller loads the key first (`McpController.call_handler/4`); this
    # is the handler that finds it gone after that.
    for {tool, args} <- [
          {"delete_note", %{"path" => "A/a.md"}},
          {"delete_attachment", %{"path" => "A/a.png"}},
          {"delete_folder", %{"folder" => "A", "recursive" => true}}
        ] do
      test "MCP #{tool}", %{user: user, vault: vault} do
        call = fn -> Handlers.handle(unquote(tool), user, vault, unquote(Macro.escape(args))) end

        for error <- @temporary do
          key_will_not_load(user, error)
          assert {{:error, text}, _log} = with_log(call)
          assert text =~ "This is temporary."
          assert text =~ "Try again in a minute."
          assert live(user) == [note: 1, file: 1]
        end

        for error <- @permanent do
          key_will_not_load(user, error)
          assert {{:error, text}, log} = with_log(call)
          refute text =~ "temporary"
          refute text <> log =~ @secret
          assert live(user) == [note: 1, file: 1]
        end

        DekCache.invalidate(user.id)
        kms_works()
        assert {:ok, _text, _payload} = call.()
        assert live(user) != [note: 1, file: 1]
      end
    end

    test "crdt_delete stays retryable", %{user: user, vault: vault, id: id} do
      socket = join_crdt(user, vault)

      for error <- @temporary ++ @permanent do
        key_will_not_load(user, error)

        {_, log} =
          with_log(fn ->
            ref = push(socket, "crdt_delete", %{"doc_id" => id})
            assert_reply ref, :error, %{reason: "delete_failed"}, 2_000
          end)

        refute log =~ @secret
        assert live(user) == [note: 1, file: 1]
      end

      DekCache.invalidate(user.id)
      kms_works()
      assert_reply push(socket, "crdt_delete", %{"doc_id" => id}), :ok, %{doc_id: ^id}, 2_000
      assert live(user) == [note: 0, file: 1]
    end

    # A socket opened before the first write holds a user with no key.
    test "a user loaded before their key was made", %{user: user, vault: vault, id: id} do
      stale = %{user | encrypted_dek: nil}
      assert :deleted = Notes.delete_note_reporting(stale, vault, "A/a.md")

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "b.md", "content" => "x"}, actor: "api")

      assert note.id != id
      assert :ok = Notes.delete_note_by_id(stale, vault, note.id)
      assert live(user) == [note: 0, file: 1]
    end
  end

  test "a delete by a user with no key finds nothing", %{conn: conn, user: user, vault: vault} do
    kms_fails(:network_error)

    assert json_response(delete(conn, "/api/notes/a.md"), 200) == %{"deleted" => true}
    assert json_response(delete(conn, "/api/notes/by-id/#{Ecto.UUID.generate()}"), 404)
    assert :absent = Notes.delete_note_reporting(user, vault, "a.md")
    assert_nothing_written(user)
  end

  defp live(user) do
    for {name, query} <- [
          note: from(n in Note, where: n.kind == "note"),
          file: Attachment
        ] do
      live = from(r in query, where: r.user_id == ^user.id and is_nil(r.deleted_at))
      {name, Repo.aggregate(live, :count, skip_tenant_check: true)}
    end
  end

  test "a key that will not load is never asked for inside a transaction", ctx do
    %{conn: conn, user: user} = ctx
    kms_works()
    note = %{path: "A/a.md", content: "hello", mtime: 1_709_234_567.0}
    assert %{"note" => %{"id" => id}} = json_response(post(conn, "/api/notes", note), 200)
    idem = fn -> put_req_header(conn, "x-idempotency-key", Ecto.UUID.generate()) end

    calls = [
      read: fn -> get(conn, "/api/notes/A/a.md") end,
      append: fn -> post(conn, "/api/notes/append", %{path: "A/a.md", text: "x"}) end,
      upsert: fn -> post(conn, "/api/notes", %{note | content: "new"}) end,
      rename: fn -> post(conn, "/api/notes/rename", %{old_path: "A/a.md", new_path: "A/a.md"}) end,
      move: fn -> post(idem.(), "/api/notes/batch-move", %{ids: [id], target_folder: "A"}) end,
      note_delete: fn -> delete(conn, "/api/notes/A/a.md") end,
      note_delete_by_id: fn -> delete(conn, "/api/notes/by-id/#{id}") end,
      note_batch_delete: fn -> post(idem.(), "/api/notes/batch-delete", %{ids: [id]}) end,
      folder_delete: fn -> delete(conn, "/api/folders/A?recursive=true") end,
      file_delete: fn -> delete(conn, "/api/attachments/a.png") end,
      file_batch_delete: fn ->
        post(idem.(), "/api/attachments/batch-delete", %{paths: ["a.png"]})
      end,
      mcp: fn -> call_tool(conn, "write_note", %{"path" => "b.md", "content" => "x"}) end
    ]

    test_pid = self()

    bad =
      for {name, call} <- calls, reduce: [] do
        bad ->
          DekCache.invalidate(user.id)

          Mox.stub(Engram.AwsKmsMock, :decrypt, fn _blob, _context ->
            if Repo.in_transaction?(), do: send(test_pid, {:in_txn, name})
            {:error, :network_error}
          end)

          {status, _log} =
            with_log(fn ->
              try do
                call.().status
              rescue
                e -> e.__struct__
              end
            end)

          held = flush(name)
          want = if name == :mcp, do: 200, else: 503
          if held > 0 or status != want, do: [{name, held, status} | bad], else: bad
      end

    assert bad == []
  end

  defp flush(name, n \\ 0) do
    receive do
      {:in_txn, ^name} -> flush(name, n + 1)
    after
      0 -> n
    end
  end

  defp key_will_not_load(user, error) do
    DekCache.invalidate(user.id)
    Mox.stub(Engram.AwsKmsMock, :decrypt, fn _blob, _context -> {:error, error} end)
  end

  defp join_crdt(user, vault) do
    {:ok, _, socket} =
      EngramWeb.UserSocket
      |> socket("user_#{user.id}", %{current_user: user, current_api_key: nil})
      |> subscribe_and_join(EngramWeb.CrdtChannel, "crdt:#{user.id}:#{vault.id}", %{
        "crdt_proto" => 2
      })

    Mox.allow(Engram.AwsKmsMock, self(), socket.channel_pid)
    socket
  end

  # The socket's own retryable answers, which released clients already retry.
  test "crdt_create and folder_op stay retryable", %{user: user, vault: vault} do
    kms_fails(:network_error)

    socket = join_crdt(user, vault)
    create = %{"doc_id" => Ecto.UUID.generate(), "path" => "a.md"}

    assert_reply push(socket, "crdt_create", create), :error, %{reason: "create_failed"}, 2_000
    folder = %{"op" => "create", "folder_id" => Ecto.UUID.generate(), "name" => "A"}
    assert_reply push(socket, "folder_op", folder), :error, %{reason: "failed"}, 2_000
    assert_nothing_written(user)

    kms_works()
    assert_reply push(socket, "crdt_create", create), :ok, _, 2_000
  end
end
