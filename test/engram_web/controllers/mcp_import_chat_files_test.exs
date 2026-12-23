defmodule EngramWeb.McpImportChatFilesTest do
  @moduledoc """
  The `import_chat_files` and `probe_chat_files` MCP tools (spec 2026-12-18
  section 7): dark behind `mcp_file_params` plus a staging bucket, a vault
  write (import) and a read that stores nothing (probe). The job itself is
  `Engram.Attachments.RemoteImportTest`'s.
  """
  use EngramWeb.ConnCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import ExUnit.CaptureLog

  alias Engram.Attachments.UploadLink
  alias Engram.MCP.Tools
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Workers.ImportRemoteAttachments

  @host "files.oaiusercontent.com"

  setup :authed_api_conn

  setup %{user: user} do
    for flag <-
          ~w(direct_attachments attachments_v3 mcp_staged_uploads mcp_upload_links mcp_file_params)a,
        do: ServiceConfig.put_override(flag, true)

    prev_bucket = Application.get_env(:engram, :storage_staging_bucket)
    prev_hosts = Application.get_env(:engram, :openai_file_hosts)
    Application.put_env(:engram, :storage_staging_bucket, "engram-test-upload-staging")
    Application.put_env(:engram, :openai_file_hosts, [@host])

    on_exit(fn ->
      Application.put_env(:engram, :storage_staging_bucket, prev_bucket)
      Application.put_env(:engram, :openai_file_hosts, prev_hosts)
    end)

    insert(:subscription, user: user, tier: "pro", status: "active")
    :ok
  end

  defp files(n),
    do:
      for(
        i <- 1..n,
        do: %{
          "download_url" => "https://#{@host}/file-#{i}?sig=SECRET-#{i}",
          "file_id" => "file-#{i}",
          "file_name" => "doc-#{i}.pdf"
        }
      )

  test "starts one import job for up to 20 files and reports each file",
       %{conn: conn, user: user} do
    body =
      conn
      |> call_tool("import_chat_files", %{"folder" => "Inbox", "files" => files(20)})
      |> json_response(200)

    result = body["result"]
    refute result["isError"]
    assert %{"folder" => "Inbox", "done" => false, "files" => rows} = result["structuredContent"]
    assert length(rows) == 20
    assert Enum.all?(rows, &(&1["status"] == "pending"))
    # The name comes from ChatGPT's `file_name`.
    assert Enum.sort(Enum.map(rows, & &1["name"])) ==
             Enum.sort(for i <- 1..20, do: "doc-#{i}.pdf")

    [link] = Repo.all(UploadLink, skip_tenant_check: true)
    assert link.kind == "import" and link.user_id == user.id
    # The issuing API key is recorded, so revoking it ends the import.
    assert link.api_key_id != nil

    assert [job] = all_enqueued(worker: ImportRemoteAttachments)
    assert job.args == %{"link_id" => link.id, "user_id" => user.id}
    refute inspect(body) =~ "SECRET"
  end

  test "the import runs outside a request transaction, so its job can start", %{conn: conn} do
    # The handler waits for the job it enqueues (the test env sets that wait
    # to 0): in a transaction the job is invisible until the wait is over.
    test_pid = self()
    id = "import-txn-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:engram, :mcp, :file_params],
      fn _event, _measures, _meta, _config ->
        send(test_pid, {:in_transaction, Repo.in_transaction?()})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    conn |> call_tool("import_chat_files", %{"folder" => "Inbox", "files" => files(1)})
    assert_received {:in_transaction, false}
    assert [_job] = all_enqueued(worker: ImportRemoteAttachments)
  end

  test "calling again with the same files polls the same import", %{conn: conn} do
    args = %{"folder" => "Inbox", "files" => files(2)}
    conn |> call_tool("import_chat_files", args) |> json_response(200)
    conn |> recycle() |> call_tool("import_chat_files", args) |> json_response(200)

    assert [_] = Repo.all(UploadLink, skip_tenant_check: true)
    assert [_] = all_enqueued(worker: ImportRemoteAttachments)
  end

  test "the same files with another folder report where they really went", %{conn: conn} do
    call = fn folder ->
      conn
      |> recycle()
      |> call_tool("import_chat_files", %{"folder" => folder, "files" => files(2)})
      |> json_response(200)
      |> get_in(["result", "structuredContent", "folder"])
    end

    assert call.("Inbox") == "Inbox"
    assert call.("Archive") == "Inbox"
  end

  test "a job that cannot be enqueued leaves no import row behind", %{conn: conn} do
    Repo.query!("""
    ALTER TABLE oban_jobs ADD CONSTRAINT no_import_jobs
    CHECK (worker <> 'Engram.Workers.ImportRemoteAttachments') NOT VALID
    """)

    log =
      capture_log(fn ->
        body =
          conn
          |> call_tool("import_chat_files", %{"folder" => "Inbox", "files" => files(1)})
          |> json_response(200)

        assert body["result"]["isError"]
      end)

    # The insert itself failed, not an earlier refusal.
    assert log =~ "mcp tool dispatch trapped"

    assert Repo.all(UploadLink, skip_tenant_check: true) == []
  end

  test "21 files, a missing file_id or an off-list host are refused, nothing created",
       %{conn: conn} do
    for files <- [
          files(21),
          [%{"download_url" => "https://#{@host}/x"}],
          [%{"download_url" => "https://evil.example.com/x", "file_id" => "a"}],
          [%{"download_url" => "http://#{@host}/x", "file_id" => "a"}],
          [%{"download_url" => "https://#{@host}/x", "file_id" => "a" <> <<0>>}]
        ] do
      body =
        conn
        |> recycle()
        |> call_tool("import_chat_files", %{"folder" => "Inbox", "files" => files})
        |> json_response(200)

      assert body["result"]["isError"], inspect(files)
    end

    assert Repo.all(UploadLink, skip_tenant_check: true) == []
    assert all_enqueued(worker: ImportRemoteAttachments) == []
  end

  test "off without the flag or the staging bucket, pointing to create_upload_link",
       %{conn: conn} do
    ServiceConfig.put_override(:mcp_file_params, false)

    text =
      conn
      |> call_tool("import_chat_files", %{"folder" => "Inbox", "files" => files(1)})
      |> tool_text()

    assert text =~ "create_upload_link"

    ServiceConfig.put_override(:mcp_file_params, true)
    Application.put_env(:engram, :storage_staging_bucket, nil)

    body =
      conn
      |> recycle()
      |> call_tool("import_chat_files", %{"folder" => "Inbox", "files" => files(1)})
      |> json_response(200)

    assert body["result"]["isError"]
    assert Repo.all(UploadLink, skip_tenant_check: true) == []
  end

  test "a rejected call records what `files` was, never its value", %{conn: conn} do
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :mcp, :file_params]])

    for {files, field} <- [{["file-SECRET"], "item:string"}, {nil, "files:null"}] do
      body =
        conn
        |> recycle()
        |> call_tool("probe_chat_files", %{"files" => files})
        |> json_response(200)

      assert body["result"]["isError"]
      assert_received {[:engram, :mcp, :file_params], ^ref, _, %{fields: [^field]}}
    end
  end

  test "the recorded shape never carries a caller's value or an unbounded name" do
    for item <- [
          %{"https://files.example/raw?sig=SECRET" => 1},
          %{"download_url" => "https://h/?sig-SECRET"},
          %{"download_url" => "SECRET:x"},
          %{String.duplicate("k", 100_000) => 1},
          Map.new(1..5_000, &{"k#{&1}", 1}),
          %{"download_url" => "https://h/?%FF=1"}
        ] do
      shape = Engram.Attachments.RemoteImport.shape([item])
      text = Enum.join(shape.fields ++ shape.hosts, ";")
      refute String.downcase(text) =~ "secret"
      assert byte_size(text) < 4_000
      assert String.valid?(text)
    end
  end

  test "the probe stores and fetches nothing, and records only shape and host",
       %{conn: conn} do
    Application.put_env(:engram, :openai_file_hosts, [])
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :mcp, :file_params]])

    log =
      capture_log(fn ->
        text = conn |> call_tool("probe_chat_files", %{"files" => files(2)}) |> tool_text()
        assert text =~ @host
        assert text =~ "params=[sig]"
        refute text =~ "SECRET"
      end)

    refute log =~ "SECRET"
    refute log =~ "doc-1.pdf"
    assert_received {[:engram, :mcp, :file_params], ^ref, %{items: 2}, %{hosts: [@host]}}
    assert Repo.all(UploadLink, skip_tenant_check: true) == []
    assert all_enqueued(worker: ImportRemoteAttachments) == []
  end

  test "the single-file probe reports the same shape, never the value", %{conn: conn} do
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :mcp, :file_params]])
    [file] = files(1)

    text = conn |> call_tool("probe_chat_file", %{"file" => file}) |> tool_text()
    assert text =~ @host
    refute text =~ "SECRET"
    assert_received {[:engram, :mcp, :file_params], ^ref, %{items: 1}, %{hosts: [@host]}}

    # A bare file id (seen from ChatGPT on 2026-12-23) is reported, not refused.
    text =
      conn |> recycle() |> call_tool("probe_chat_file", %{"file" => "file-SECRET"}) |> tool_text()

    assert text =~ "item:string"
    refute text =~ "SECRET"

    body = conn |> recycle() |> call_tool("probe_chat_file", %{}) |> json_response(200)
    assert body["result"]["isError"]
    assert_received {[:engram, :mcp, :file_params], ^ref, _, %{fields: ["files:null"]}}

    assert Repo.all(UploadLink, skip_tenant_check: true) == []
    assert all_enqueued(worker: ImportRemoteAttachments) == []
  end

  # A refused call is the only evidence of what ChatGPT sent, so it must keep
  # the file's fields and host, as an accepted one does.
  test "a refused single-file probe still records the file's host", %{conn: conn} do
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :mcp, :file_params]])
    [file] = files(1)

    body =
      conn
      |> call_tool("probe_chat_file", %{"file" => file, "extra" => 1})
      |> json_response(200)

    assert body["result"]["isError"]
    assert_received {[:engram, :mcp, :file_params], ^ref, %{items: 1}, %{hosts: [@host]}}
  end

  test "import is a vault write; the probe is read-only" do
    refute Tools.read_only?("import_chat_files")
    assert Tools.writes_vault?("import_chat_files")
    assert Tools.read_only?("probe_chat_files")
    assert Tools.read_only?("probe_chat_file")
  end
end
