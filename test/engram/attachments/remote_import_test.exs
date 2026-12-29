defmodule Engram.Attachments.RemoteImportTest do
  @moduledoc """
  The ChatGPT file import end to end (spec
  `docs/superpowers/specs/2026-12-18-mcp-any-client-upload.md` sections 7,
  8.2 to 8.4 and 11): an `import` link, the job pulling each file from a
  local server, the server route for small files, a staged session sealed by
  `SealAttachment` for large ones, and every refusal on the way.

  The local server is plain HTTP on loopback, which the SSRF guard
  (correctly) refuses, so the job is handed a `resolve` that pins the
  allowlisted name to it, the exact target shape the guard returns. The
  guard and allowlist decisions are `Engram.Attachments.RemoteFetchTest`'s.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import ExUnit.CaptureLog
  import Ecto.Query
  import Engram.Test.RandomText

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.RemoteFetch
  alias Engram.Attachments.RemoteImport
  alias Engram.Attachments.UploadLink
  alias Engram.Attachments.UploadLinks
  alias Engram.Attachments.Uploads
  alias Engram.Billing.OverrideCache
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Workers.ImportRemoteAttachments
  alias Engram.Workers.SealAttachment

  @host "files.oaiusercontent.com"
  @bucket "engram-test-upload-staging"
  @mib 1024 * 1024

  setup do
    for flag <-
          ~w(direct_attachments attachments_v3 mcp_staged_uploads mcp_upload_links mcp_file_params)a,
        do: ServiceConfig.put_override(flag, true)

    prev_bucket = Application.get_env(:engram, :storage_staging_bucket)
    prev_hosts = Application.get_env(:engram, :openai_file_hosts)
    Application.put_env(:engram, :storage_staging_bucket, @bucket)
    Application.put_env(:engram, :openai_file_hosts, [@host])

    on_exit(fn ->
      Application.put_env(:engram, :storage_staging_bucket, prev_bucket)
      Application.put_env(:engram, :openai_file_hosts, prev_hosts)
    end)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    vault = Engram.Fixtures.insert_vault!(user, "Imports")
    %{user: user, vault: vault}
  end

  # ── The file host ─────────────────────────────────────────────────

  # Serves `routes` (path => raw response bytes, or a fun given the socket)
  # on loopback, one request per connection; each request path is sent to
  # the test as `{:served, path}`.
  defp host(routes) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    test = self()
    pid = spawn(fn -> accept(listen, routes, test) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      :gen_tcp.close(listen)
    end)

    port
  end

  defp accept(listen, routes, test) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        {:ok, request} = :gen_tcp.recv(socket, 0)
        [_method, target | _] = String.split(request, " ", parts: 3)
        path = target |> URI.parse() |> Map.get(:path)
        send(test, {:served, path})

        spawn(fn ->
          case Map.get(routes, path, "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n") do
            serve when is_function(serve, 1) -> serve.(socket)
            raw -> :gen_tcp.send(socket, raw)
          end

          Process.sleep(5_000)
        end)

        accept(listen, routes, test)

      {:error, _} ->
        :ok
    end
  end

  defp ok(body, extra \\ ""),
    do: "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(body)}\r\n#{extra}\r\n" <> body

  # Pins the allowlisted host to the local server, as the guard pins a name
  # to the address it validated.
  defp fetch_opts(port) do
    [
      resolve: fn url ->
        uri = URI.parse(url)
        true = uri.host == @host
        path = uri.path <> if(uri.query, do: "?" <> uri.query, else: "")

        {:ok,
         %{
           url: "http://127.0.0.1:#{port}#{path}",
           host: @host,
           ip: {127, 0, 0, 1},
           ips: [{127, 0, 0, 1}]
         }}
      end
    ]
  end

  defp file(id, name, extra \\ ""),
    do: %{
      "download_url" => "https://#{@host}/#{id}?sig=SECRET-#{id}#{extra}",
      "file_id" => id,
      "name" => name,
      "mime_type" => nil
    }

  defp start!(user, vault, files, folder \\ "Inbox") do
    assert {:ok, link} = RemoteImport.start(user, vault, folder, files)
    link
  end

  defp run(link, port, opts \\ []),
    do:
      RemoteImport.run(
        %{"link_id" => link.id, "user_id" => link.user_id},
        Keyword.put(opts, :fetch, fetch_opts(port))
      )

  defp results(user, link), do: UploadLinks.get_import(user, link.id).results

  defp status(user, link, id), do: get_in(results(user, link), [id, "status"])

  defp read!(user, vault, path) do
    {:ok, %Attachment{content: content}} = Attachments.get_attachment(user, vault, path)

    case content do
      {:segments, stream} -> stream |> Enum.map(fn {:ok, b} -> b end) |> IO.iodata_to_binary()
      bin when is_binary(bin) -> bin
    end
  end

  # `get_attachment/3` answers `{:ok, nil}` for a path with no live row.
  defp live?(user, vault, path),
    do: match?({:ok, %Attachment{}}, Attachments.get_attachment_meta(user, vault, path))

  defp text_only!(user) do
    insert(:user_limit_override,
      user: user,
      key: "attachments_all_types",
      value: %{"v" => false},
      reason: "text-only for test",
      set_by: "test"
    )

    :ok
  end

  # ── Small files: the server route ─────────────────────────────────

  describe "small files" do
    test "a file up to the single-request size lands through the server route",
         %{user: user, vault: vault} do
      body = random_text(5 * @mib)
      port = host(%{"/f1" => ok(body)})
      link = start!(user, vault, [file("f1", "notes.txt")])

      assert :ok = run(link, port)

      assert %{"status" => "committed", "route" => "server", "attachment_id" => _} =
               results(user, link)["f1"]

      assert read!(user, vault, "Inbox/notes.txt") == body
      # Every file ended: the sealed source list is gone.
      assert UploadLinks.get_import(user, link.id).sources_ct == nil
    end

    test "an array of 20 files imports in one job", %{user: user, vault: vault} do
      files = for i <- 1..20, do: file("f#{i}", "doc-#{i}.txt")
      port = host(Map.new(1..20, &{"/f#{&1}", ok("# doc #{&1}\n")}))
      link = start!(user, vault, files)

      assert [_one] = all_enqueued(worker: ImportRemoteAttachments)
      assert :ok = run(link, port)

      for i <- 1..20 do
        assert status(user, link, "f#{i}") == "committed"
        assert read!(user, vault, "Inbox/doc-#{i}.txt") == "# doc #{i}\n"
      end
    end

    test "a note is refused, small or staged, and its reservation given back",
         %{user: user, vault: vault} do
      port = host(%{"/s" => ok("# todo"), "/c" => ok("{}"), "/b" => ok(random_text(12 * @mib))})

      link =
        start!(user, vault, [file("s", "todo.md"), file("c", "x.canvas"), file("b", "big.MD")])

      assert :ok = run(link, port)

      assert Map.new(~w(s c b), &{&1, status(user, link, &1)}) ==
               %{"s" => "note_path", "c" => "note_path", "b" => "note_path"}

      refute live?(user, vault, "Inbox/todo.md")

      assert %{used_files: 0, used_bytes: 0} =
               Repo.get!(UploadLink, link.id, skip_tenant_check: true)
    end

    test "21 files are refused before anything is created" do
      files = for i <- 1..21, do: file("f#{i}", "d#{i}.md")
      assert {:error, {:invalid, :files}} = RemoteImport.cast_files(files)
    end

    test "the name comes from the argument, else Content-Disposition, else the file id",
         %{user: user, vault: vault} do
      port =
        host(%{
          "/a" =>
            ok("from disposition", "content-disposition: attachment; filename=\"cd.txt\"\r\n"),
          "/b" => ok("bare")
        })

      link =
        start!(user, vault, [
          %{file("a", nil) | "name" => nil},
          %{file("b", nil) | "name" => "../../escape.txt"}
        ])

      assert :ok = run(link, port)
      assert read!(user, vault, "Inbox/cd.txt") == "from disposition"
      # A path in the name is reduced to its basename, inside the folder.
      assert read!(user, vault, "Inbox/escape.txt") == "bare"
    end

    test "an existing file is never replaced", %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{content: "mine", path: "Inbox/a.txt"})

      port = host(%{"/a" => ok("theirs")})
      link = start!(user, vault, [file("a", "a.txt")])

      assert :ok = run(link, port)
      assert status(user, link, "a") == "exists"
      assert read!(user, vault, "Inbox/a.txt") == "mine"
    end
  end

  # ── Sniffing and plan gates ───────────────────────────────────────

  describe "content checks" do
    test "an executable renamed .txt is refused by its bytes, nothing stored",
         %{user: user, vault: vault} do
      port = host(%{"/x" => ok(<<0x7F, "ELF", 2, 1, 1, 0>> <> :binary.copy(<<0>>, 100))})
      link = start!(user, vault, [file("x", "readme.txt")])

      assert :ok = run(link, port)
      assert status(user, link, "x") == "executable_refused"
      refute live?(user, vault, "Inbox/readme.txt")
    end

    test "a free text-only user cannot import an MP4, even named .txt (server route)",
         %{user: user, vault: vault} do
      :ok = text_only!(user)
      mp4 = <<0, 0, 0, 0x18, "ftypisom">> <> :binary.copy(<<1>>, 2_000)
      port = host(%{"/v" => ok(mp4), "/w" => ok(mp4), "/t" => ok("plain words\n")})

      link =
        start!(user, vault, [file("v", "clip.mp4"), file("w", "clip.txt"), file("t", "ok.txt")])

      assert :ok = run(link, port)
      assert status(user, link, "v") == "attachment_must_be_text"
      assert status(user, link, "w") == "attachment_must_be_text"
      assert status(user, link, "t") == "committed"
      refute live?(user, vault, "Inbox/clip.txt")
    end

    test "a PDF for a text-only user over the single request is refused before a session opens",
         %{user: user, vault: vault} do
      :ok = text_only!(user)
      pdf = "%PDF-1.7\n" <> random_text(12 * @mib)
      port = host(%{"/p" => ok(pdf)})
      link = start!(user, vault, [file("p", "big.pdf")])

      assert :ok = run(link, port)
      assert status(user, link, "p") == "attachment_must_be_text"

      assert Repo.all(from(u in Engram.Attachments.Upload, where: u.user_id == ^user.id),
               skip_tenant_check: true
             ) == []
    end

    test "PNG bytes under .txt are stored as an image", %{user: user, vault: vault} do
      png = <<0x89, "PNG\r\n", 0x1A, "\n">> <> :binary.copy(<<7>>, 64)
      port = host(%{"/i" => ok(png)})
      link = start!(user, vault, [file("i", "picture.txt")])

      assert :ok = run(link, port)
      assert status(user, link, "i") == "committed"
      {:ok, att} = Attachments.get_attachment(user, vault, "Inbox/picture.txt")
      assert att.mime_type == "image/png"
    end

    test "a body over the plan's file cap with a lying Content-Length is refused",
         %{user: user, vault: vault} do
      insert(:user_limit_override, user: user, key: "max_file_bytes", value: %{"v" => 1_000})
      big = String.duplicate("a", 5_000)

      port =
        host(%{
          "/lie" => "HTTP/1.1 200 OK\r\ncontent-length: 4000\r\n\r\n" <> big,
          "/chunked" =>
            "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n" <>
              "#{Integer.to_string(5_000, 16)}\r\n#{big}\r\n0\r\n\r\n"
        })

      link = start!(user, vault, [file("lie", "a.txt"), file("chunked", "b.txt")])
      assert :ok = run(link, port)
      assert status(user, link, "lie") == "too_large"
      assert status(user, link, "chunked") == "too_large"
    end

    test "a gzip answer is refused", %{user: user, vault: vault} do
      port = host(%{"/g" => ok(<<0x1F, 0x8B, 8, 0>>, "content-encoding: gzip\r\n")})
      link = start!(user, vault, [file("g", "a.txt")])
      assert :ok = run(link, port)
      assert status(user, link, "g") == "encoding_refused"
    end
  end

  # ── Large files: staged + SealAttachment ──────────────────────────

  describe "large files" do
    test "a file over the single request lands via a staged session and SealAttachment",
         %{user: user, vault: vault} do
      body = random_text(2 * 8 * @mib + 12_345)
      port = host(%{"/big" => ok(body)})
      link = start!(user, vault, [file("big", "video.csv")])

      assert :ok = run(link, port)

      assert %{"status" => "sealing", "upload_id" => id, "route" => "staged"} =
               results(user, link)["big"]

      assert [job] = all_enqueued(worker: SealAttachment)

      assert job.args == %{
               "upload_id" => id,
               "user_id" => user.id,
               "vault_id" => vault.id,
               "size_bytes" => byte_size(body)
             }

      assert :ok = perform_job(SealAttachment, job.args)

      # The sealed row reads once its verify pass ran, as every staged row.
      {:ok, %Attachment{} = att} = Attachments.get_attachment_meta(user, vault, "Inbox/video.csv")
      %Ecto.Changeset{changes: %{args: args}} = Engram.Attachments.Verify.job(att)

      assert :ok =
               perform_job(
                 Engram.Workers.VerifyAttachment,
                 Map.new(args, fn {k, v} -> {to_string(k), v} end)
               )

      assert read!(user, vault, "Inbox/video.csv") == body
      assert [%{"status" => "committed"}] = RemoteImport.status(user, vault, link)
    end

    test "a note path refused at the seal is reported as note_path", %{user: user, vault: vault} do
      port = host(%{"/big" => ok(random_text(12 * @mib))})
      link = start!(user, vault, [file("big", "big.csv")])
      assert :ok = run(link, port)

      assert [job] = all_enqueued(worker: SealAttachment)
      :ok = Engram.Fixtures.repoint_upload!(user, job.args["upload_id"], "Inbox/big.md")
      assert :ok = perform_job(SealAttachment, job.args)

      assert [%{"status" => "note_path"}] = RemoteImport.status(user, vault, link)
    end

    test "a folder limit met at the seal is reported as one", %{user: user, vault: vault} do
      port = host(%{"/big" => ok(random_text(12 * @mib))})
      link = start!(user, vault, [file("big", "big.csv")])
      assert :ok = run(link, port)

      assert [job] = all_enqueued(worker: SealAttachment)
      insert(:user_limit_override, user: user, key: "folders_cap", value: %{"v" => 0})
      OverrideCache.evict(user.id)
      assert :ok = perform_job(SealAttachment, job.args)

      assert [%{"status" => "folders_cap_reached"}] = RemoteImport.status(user, vault, link)
    end

    test "full storage met at the seal is reported as one", %{user: user, vault: vault} do
      port = host(%{"/big" => ok(random_text(12 * @mib))})
      link = start!(user, vault, [file("big", "big.csv")])
      assert :ok = run(link, port)

      assert [job] = all_enqueued(worker: SealAttachment)
      insert(:user_limit_override, user: user, key: "attachment_bytes_cap", value: %{"v" => 1})
      OverrideCache.evict(user.id)
      assert :ok = perform_job(SealAttachment, job.args)

      assert [%{"status" => "storage_cap_reached"}] = RemoteImport.status(user, vault, link)
    end

    test "a large file sent without a Content-Length is counted, then staged",
         %{user: user, vault: vault} do
      body = random_text(12 * @mib)

      port =
        host(%{
          "/big" =>
            "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n" <>
              "#{Integer.to_string(byte_size(body), 16)}\r\n" <> body <> "\r\n0\r\n\r\n"
        })

      link = start!(user, vault, [file("big", "video.csv")])
      assert :ok = run(link, port)
      assert %{"status" => "sealing", "upload_id" => id} = results(user, link)["big"]
      assert {:ok, up} = Uploads.fetch(user, vault, id, true)
      assert up.size_bytes == byte_size(body)
      assert [_] = all_enqueued(worker: SealAttachment)
    end

    test "large files need mcp_staged_uploads", %{user: user, vault: vault} do
      ServiceConfig.put_override(:mcp_staged_uploads, false)
      port = host(%{"/big" => ok(random_text(12 * @mib))})
      link = start!(user, vault, [file("big", "big.csv")])

      assert :ok = run(link, port)
      assert status(user, link, "big") == "too_large_for_import"
    end

    test "with the open-session cap full the file waits and snoozes, then imports",
         %{user: user, vault: vault} do
      # Fill the server route's cap of open staged sessions.
      held =
        for i <- 1..Uploads.max_open_sessions() do
          item = %{"path" => "held/#{i}.bin", "size_bytes" => 12 * @mib}

          assert {:ok, [{:ok, %{upload_id: id}}]} =
                   Engram.Attachments.Direct.start(user, vault, [item], seal: :server)

          id
        end

      body = random_text(12 * @mib)
      port = host(%{"/big" => ok(body)})
      link = start!(user, vault, [file("big", "big.csv")])

      assert {:snooze, 30} = run(link, port)
      assert status(user, link, "big") == "waiting"

      for id <- held, do: :ok = Uploads.abort(user, vault, id)

      assert :ok = run(link, port)
      assert status(user, link, "big") == "sealing"
    end
  end

  # ── Deadlines, expiry, purge ──────────────────────────────────────

  describe "time bounds" do
    test "an expired URL ends source_expired without a request", %{user: user, vault: vault} do
      port = host(%{"/e" => ok("never")})
      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
      link = start!(user, vault, [file("e", "e.txt", "&se=#{URI.encode_www_form(past)}")])

      assert :ok = run(link, port)
      assert status(user, link, "e") == "source_expired"
      refute_received {:served, _}
    end

    test "a host answering 403 (an expired link) ends source_expired; a re-run with fresh URLs imports it",
         %{user: user, vault: vault} do
      port = host(%{"/old" => "HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n"})
      link = start!(user, vault, [%{file("old", "a.txt") | "file_id" => "fid"}])
      assert :ok = run(link, port)
      assert status(user, link, "fid") == "source_expired"
      purge_before = UploadLinks.get_import(user, link.id).purge_after

      # The same file id with a fresh URL: the same row, reset and re-run.
      port2 = host(%{"/fresh" => ok("now it works")})
      again = %{file("fresh", "a.txt") | "file_id" => "fid"}
      assert {:ok, same} = RemoteImport.start(user, vault, "Inbox", [again])
      assert same.id == link.id
      assert status(user, link, "fid") == "pending"

      assert DateTime.compare(UploadLinks.get_import(user, link.id).purge_after, purge_before) !=
               :lt

      assert :ok = run(link, port2)
      assert status(user, link, "fid") == "committed"
      assert read!(user, vault, "Inbox/a.txt") == "now it works"

      assert Repo.aggregate(from(l in UploadLink, where: l.user_id == ^user.id), :count,
               skip_tenant_check: true
             ) == 1
    end

    test "a body that starts before the URL's expiry and flows past it completes",
         %{user: user, vault: vault} do
      soon = DateTime.utc_now() |> DateTime.add(2) |> DateTime.to_iso8601()

      port =
        host(%{
          "/slow" => fn s ->
            :gen_tcp.send(s, "HTTP/1.1 200 OK\r\ncontent-length: 30\r\n\r\n")

            for _ <- 1..30 do
              :gen_tcp.send(s, "s")
              Process.sleep(120)
            end
          end
        })

      link = start!(user, vault, [file("slow", "slow.txt", "&se=#{URI.encode_www_form(soon)}")])
      assert :ok = run(link, port)
      assert status(user, link, "slow") == "committed"
    end

    test "a file whose deadline would cross purge_after - 60 s is not started",
         %{user: user, vault: vault} do
      port = host(%{"/p" => ok("x")})
      link = start!(user, vault, [file("p", "p.txt")])
      near = DateTime.add(DateTime.utc_now(:second), 30)

      {1, _} =
        Repo.update_all(
          from(l in UploadLink, where: l.id == ^link.id),
          [set: [purge_after: near]],
          skip_tenant_check: true
        )

      assert :ok = run(link, port)
      assert status(user, link, "p") == "source_expired"
      refute_received {:served, _}
    end

    test "a file still waiting at purge_after - 1 h ends source_expired, readable",
         %{user: user, vault: vault} do
      for i <- 1..Uploads.max_open_sessions() do
        item = %{"path" => "held/#{i}.bin", "size_bytes" => 12 * @mib}
        {:ok, [{:ok, _}]} = Engram.Attachments.Direct.start(user, vault, [item], seal: :server)
      end

      port = host(%{"/big" => ok(random_text(12 * @mib))})
      link = start!(user, vault, [file("big", "big.csv")])
      # The deadline (about 9 min) still ends before `purge_after - 60 s`,
      # but a 30 s snooze would pass `purge_after - 1 h`.
      bound = DateTime.add(DateTime.utc_now(:second), 3600 + 20)

      {1, _} =
        Repo.update_all(
          from(l in UploadLink, where: l.id == ^link.id),
          [set: [purge_after: bound]],
          skip_tenant_check: true
        )

      assert :ok = run(link, port)
      assert status(user, link, "big") == "source_expired"
    end
  end

  # ── Repeat calls ──────────────────────────────────────────────────

  describe "calling again with the same files" do
    test "full storage imports once room was made", %{user: user, vault: vault} do
      insert(:user_limit_override, user: user, key: "attachment_bytes_cap", value: %{"v" => 100})
      OverrideCache.evict(user.id)

      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          content: String.duplicate("m", 95),
          path: "Inbox/old.txt"
        })

      port = host(%{"/a" => ok("theirs, twenty bytes")})
      files = [file("a", "a.txt")]
      link = start!(user, vault, files)
      assert :ok = run(link, port)
      assert status(user, link, "a") == "storage_cap_reached"
      report!(user, vault, link)
      :ok = Attachments.delete_attachment(user, vault, "Inbox/old.txt")
      assert reply(user, vault, start!(user, vault, files)) == %{"a" => "pending"}
      assert :ok = run(link, port)
      assert status(user, link, "a") == "committed"
    end

    test "storage with no byte left is told as full, not as the import's limit", %{
      user: user,
      vault: vault
    } do
      insert(:user_limit_override, user: user, key: "attachment_bytes_cap", value: %{"v" => 5})
      OverrideCache.evict(user.id)
      old = %{content: "12345", path: "Inbox/old.txt"}
      {:ok, _} = Attachments.upsert_attachment(user, vault, old)
      port = host(%{"/a" => ok("new")})
      files = [file("a", "a.txt")]
      link = start!(user, vault, files)
      assert :ok = run(link, port)
      assert status(user, link, "a") == "storage_cap_reached"
      report!(user, vault, link)
      :ok = Attachments.delete_attachment(user, vault, "Inbox/old.txt")
      assert reply(user, vault, start!(user, vault, files)) == %{"a" => "pending"}
      assert :ok = run(link, port)
      assert status(user, link, "a") == "committed"
    end

    for {name, key, cap, code} <- [
          {"full storage", "attachment_bytes_cap", 1, "storage_cap_reached"},
          {"a folder limit", "folders_cap", 0, "folders_cap_reached"}
        ] do
      test "#{name} met at the seal imports once room was made", %{user: user, vault: vault} do
        port = host(%{"/big" => ok(random_text(12 * @mib))})
        files = [file("big", "big.csv")]
        link = start!(user, vault, files)
        assert :ok = run(link, port)
        assert [job] = all_enqueued(worker: SealAttachment)

        o =
          insert(:user_limit_override,
            user: user,
            key: unquote(key),
            value: %{"v" => unquote(cap)}
          )

        OverrideCache.evict(user.id)
        assert :ok = perform_job(SealAttachment, job.args)
        assert reply(user, vault, link) == %{"big" => unquote(code)}
        report!(user, vault, link)
        Repo.delete!(o, skip_tenant_check: true)
        OverrideCache.evict(user.id)
        assert reply(user, vault, start!(user, vault, files)) == %{"big" => "pending"}
        assert :ok = run(link, port)
        assert reply(user, vault, link) == %{"big" => "sealing"}
      end
    end

    test "a second large file is told storage is full while the first still seals", %{
      user: user,
      vault: vault
    } do
      cap = %{"v" => 20 * @mib}
      insert(:user_limit_override, user: user, key: "attachment_bytes_cap", value: cap)
      OverrideCache.evict(user.id)
      port = host(%{"/a" => ok(random_text(12 * @mib)), "/b" => ok(random_text(12 * @mib))})
      link = start!(user, vault, [file("a", "a.csv"), file("b", "b.csv")])
      assert :ok = run(link, port)
      assert reply(user, vault, link) == %{"a" => "sealing", "b" => "storage_cap_reached"}
    end

    test "a poll leaves the import's byte allowance alone", %{user: user, vault: vault} do
      files = [file("a", "a.txt"), file("b", "b.txt")]
      link = start!(user, vault, files)

      Repo.update_all(from(l in UploadLink, where: l.id == ^link.id), [set: [used_bytes: 900]],
        skip_tenant_check: true
      )

      before = UploadLinks.get_import(user, link.id).max_bytes
      for _ <- 1..3, do: start!(user, vault, files)
      assert UploadLinks.get_import(user, link.id).max_bytes == before
    end

    # What the tool does with a finished answer: tells the client.
    defp report!(user, vault, link),
      do:
        assert(
          :ok = RemoteImport.mark_reported(user, link, RemoteImport.status(user, vault, link))
        )

    defp reply(user, vault, link),
      do: Map.new(RemoteImport.status(user, vault, link), &{&1["file_id"], &1["status"]})

    test "a saved file still in the vault is not pulled again, even after a move",
         %{user: user, vault: vault} do
      port = host(%{"/a" => ok("one")})
      link = start!(user, vault, [file("a", "a.txt")])
      assert :ok = run(link, port)
      assert_received {:served, "/a"}
      report!(user, vault, link)

      {:ok, _} = Attachments.move_attachment(user, vault, "Inbox/a.txt", "Kept/b.txt")
      before = UploadLinks.get_import(user, link.id)
      again = start!(user, vault, [file("a", "a.txt")])

      assert reply(user, vault, again) == %{"a" => "committed"}
      assert UploadLinks.get_import(user, link.id) == before
      assert :ok = run(link, port)
      refute_received {:served, _}
    end

    test "a saved file deleted since is imported again, the others are not",
         %{user: user, vault: vault} do
      port = host(%{"/a" => ok("one"), "/b" => ok("two")})
      files = [file("a", "a.txt"), file("b", "b.txt")]
      link = start!(user, vault, files)
      assert :ok = run(link, port)
      assert_received {:served, "/a"}
      assert_received {:served, "/b"}

      :ok = Attachments.delete_attachment(user, vault, "Inbox/a.txt")
      # Never "saved" for a file that is gone, whoever asks.
      assert reply(user, vault, link) == %{"a" => "gone", "b" => "committed"}

      again = start!(user, vault, files)
      assert again.id == link.id
      assert reply(user, vault, again) == %{"a" => "pending", "b" => "committed"}

      assert :ok = run(again, port)
      assert_received {:served, "/a"}
      refute_received {:served, "/b"}
      assert reply(user, vault, again) == %{"a" => "committed", "b" => "committed"}
      assert read!(user, vault, "Inbox/a.txt") == "one"

      # The gone file's slot came back: two files, not three.
      assert %{used_files: 2} = UploadLinks.get_import(user, link.id)
    end

    test "a large file sealed, then deleted, is imported again", %{user: user, vault: vault} do
      port = host(%{"/big" => ok(random_text(12 * @mib))})
      files = [file("big", "big.csv")]
      link = start!(user, vault, files)
      assert :ok = run(link, port)
      # Still sealing: a repeat call leaves it alone.
      assert reply(user, vault, start!(user, vault, files)) == %{"big" => "sealing"}

      assert [job] = all_enqueued(worker: SealAttachment)
      assert :ok = perform_job(SealAttachment, job.args)
      assert reply(user, vault, start!(user, vault, files)) == %{"big" => "committed"}

      :ok = Attachments.delete_attachment(user, vault, "Inbox/big.csv")
      assert reply(user, vault, start!(user, vault, files)) == %{"big" => "pending"}
      assert :ok = run(link, port)
      assert reply(user, vault, link) == %{"big" => "sealing"}
    end

    test "a taken name imports once the name is free and the client was told",
         %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{content: "mine", path: "Inbox/a.txt"})

      port = host(%{"/a" => ok("theirs")})
      files = [file("a", "a.txt")]
      link = start!(user, vault, files)
      assert :ok = run(link, port)
      assert_received {:served, "/a"}

      # The refusal was not told yet: this call is a poll, it only reports.
      assert reply(user, vault, start!(user, vault, files)) == %{"a" => "exists"}
      report!(user, vault, link)

      :ok = Attachments.delete_attachment(user, vault, "Inbox/a.txt")
      assert reply(user, vault, start!(user, vault, files)) == %{"a" => "pending"}
      assert :ok = run(link, port)
      assert status(user, link, "a") == "committed"
      assert read!(user, vault, "Inbox/a.txt") == "theirs"
    end

    test "every refusal whose cause can change is retried, a final one is not",
         %{user: user, vault: vault} do
      for code <- ~w(exists encoding_refused redirect_refused ssrf_refused owner_refused) do
        link = start!(user, vault, [file(code, "a.txt"), file(code <> "x", "b.txt")])
        :ok = UploadLinks.put_result(user, link, code, %{"status" => code})

        :ok =
          UploadLinks.put_result(user, link, code <> "x", %{"status" => "executable_refused"})

        :ok = UploadLinks.drop_sources(user, link)
        report!(user, vault, link)
        again = start!(user, vault, [file(code, "a.txt"), file(code <> "x", "b.txt")])

        assert reply(user, vault, again) == %{
                 code => "pending",
                 (code <> "x") => "executable_refused"
               }

        # Still open, so its fresh URL stays.
        assert :open = UploadLinks.drop_sources(user, link)
        link = UploadLinks.get_import(user, link.id)
        assert {:ok, [%{"file_id" => ^code}]} = UploadLinks.sources(user, link)
      end
    end

    test "polling while another file imports never restarts a refused one",
         %{user: user, vault: vault} do
      files = [file("a", "a.txt"), file("b", "b.txt")]
      link = start!(user, vault, files)
      :ok = UploadLinks.put_result(user, link, "a", %{"status" => "exists"})

      for _ <- 1..3 do
        report!(user, vault, link)

        assert reply(user, vault, start!(user, vault, files)) == %{
                 "a" => "exists",
                 "b" => "pending"
               }
      end

      assert [_] = all_enqueued(worker: ImportRemoteAttachments)
    end

    test "a call that lands as the job ends is taken by that job, not lost",
         %{user: user, vault: vault} do
      port =
        host(%{
          "/old" => "HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n",
          "/a" => ok("one")
        })

      files = [file("a", "a.txt")]
      stale = %{file("a", "a.txt") | "download_url" => "https://#{@host}/old?sig=SECRET-old"}
      link = start!(user, vault, [stale])
      test = self()
      handler = "reopen-#{System.unique_integer([:positive])}"

      # The job's last read of the results, right before it drops the URLs.
      :telemetry.attach(
        handler,
        [:engram, :repo, :query],
        fn _event, _measurements, meta, _config ->
          with true <- self() == test and Process.get(:reopened) == nil,
               {:ok, %{rows: [_], command: :select}} <- meta.result,
               true <- meta.source == "upload_links" and meta.query =~ "results" do
            Process.put(:reopened, true)

            if status(user, link, "a") == "source_expired",
              do: start!(user, vault, files),
              else: Process.delete(:reopened)
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert :ok = run(link, port)
      assert Process.get(:reopened)
      assert_received {:served, "/old"}
      assert_received {:served, "/a"}
      assert status(user, link, "a") == "committed"
      assert UploadLinks.get_import(user, link.id).sources_ct == nil
      assert [_] = all_enqueued(worker: ImportRemoteAttachments)
    end

    test "a client that never stops calling pulls a refused file a bounded number of times",
         %{user: user, vault: vault} do
      port = host(%{"/g" => ok("zip", "content-encoding: gzip\r\n")})
      files = [file("g", "a.txt")]

      for _ <- 1..20 do
        link = start!(user, vault, files)
        assert :ok = run(link, port)
        report!(user, vault, link)
      end

      pulls =
        Stream.repeatedly(fn -> receive(do: ({:served, _} -> true), after: (0 -> false)) end)

      assert pulls |> Enum.take_while(& &1) |> length() == 6
    end
  end

  # ── Refused links ─────────────────────────────────────────────────

  describe "a file whose link is refused" do
    defp off_list(id),
      do: %{
        "download_url" => "https://cdn.example.com/#{id}?sig=SECRET-off",
        "file_id" => id,
        "file_name" => "#{id}.txt"
      }

    defp cast!(files) do
      assert {:ok, cast} = RemoteImport.cast_files(files)
      cast
    end

    test "keeps no URL, and the others import", %{user: user, vault: vault} do
      port = host(%{"/a" => ok("one")})
      files = cast!([file("a", "a.txt"), off_list("b")])
      refute inspect(files) =~ "SECRET-off"

      link = start!(user, vault, files)
      assert {:ok, [%{"file_id" => "a"}]} = UploadLinks.sources(user, link)
      assert :ok = run(link, port)
      assert status(user, link, "a") == "committed"
      assert status(user, link, "b") == "link_refused"
      assert UploadLinks.get_import(user, link.id).sources_ct == nil
    end

    test "is pulled by a later call once its host is allowed, the saved file kept",
         %{user: user, vault: vault} do
      files = [Map.put(file("a", nil), "file_name", "a.txt"), off_list("b")]
      port = host(%{"/a" => ok("one")})
      link = start!(user, vault, cast!(files))
      assert :ok = run(link, port)

      Application.put_env(:engram, :openai_file_hosts, [
        @host,
        "cdn.example.com"
      ])

      again = start!(user, vault, cast!(files))
      assert again.id == link.id
      assert status(user, link, "a") == "committed"
      assert status(user, link, "b") == "pending"
      assert {:ok, [%{"file_id" => "b"}]} = UploadLinks.sources(user, again)
    end

    test "on a later call does not undo what the import already has",
         %{user: user, vault: vault} do
      link = start!(user, vault, [file("a", "a.txt"), file("b", "b.txt")])
      # Both links now come from a new region: the held URLs still stand.
      again = start!(user, vault, cast!([off_list("a"), off_list("b")]))
      assert again.id == link.id
      assert status(user, link, "a") == "pending"

      assert {:ok, [%{"download_url" => "https://#{@host}/a" <> _}, _]} =
               UploadLinks.sources(user, again)

      port = host(%{"/a" => ok("one"), "/b" => ok("two")})
      assert :ok = run(link, port)
      start!(user, vault, cast!([off_list("a"), off_list("b")]))
      assert status(user, link, "a") == "committed"
    end

    test "for its storage account's owner is told apart from a check that failed",
         %{user: user, vault: vault} do
      blob = fn id, account ->
        %{
          "download_url" => "https://#{account}.blob.core.windows.net/#{id}?sig=SECRET-blob",
          "file_id" => id,
          "file_name" => "#{id}.txt"
        }
      end

      taken = "taken#{System.unique_integer([:positive])}"
      down = "down#{System.unique_integer([:positive])}"
      :ok = Engram.Cache.put(:blob_owner_refused, taken, {:error, :owner_refused})

      # The request only checks the shape: Azure is asked by the job.
      link = start!(user, vault, cast!([file("a", "a.txt"), blob.("b", taken), blob.("c", down)]))
      assert status(user, link, "b") == "pending"

      port = host(%{"/a" => ok("one")})
      base = fetch_opts(port)[:resolve]

      resolve = fn url ->
        if url =~ @host,
          do: base.(url),
          else: RemoteFetch.resolve(url, owner: [resolve: fn _ -> {:error, :dns_failure} end])
      end

      assert :ok =
               RemoteImport.run(%{"link_id" => link.id, "user_id" => user.id},
                 fetch: [resolve: resolve]
               )

      assert Map.new(~w(a b c), &{&1, status(user, link, &1)}) ==
               %{"a" => "committed", "b" => "owner_refused", "c" => "owner_unchecked"}
    end

    test "alone makes no import and no job", %{user: user, vault: vault} do
      assert {:error, :links_refused} =
               RemoteImport.start(user, vault, "Inbox", cast!([off_list("a"), off_list("b")]))

      assert Repo.aggregate(from(l in UploadLink, where: l.user_id == ^user.id), :count,
               skip_tenant_check: true
             ) == 0

      assert all_enqueued(worker: ImportRemoteAttachments) == []
    end
  end

  # ── Flags, staging bucket, idempotency, secrets ───────────────────

  describe "switches and secrets" do
    test "a flag turned off mid-job ends the remaining files disabled", %{
      user: user,
      vault: vault
    } do
      port = host(%{"/a" => ok("first"), "/b" => ok("second")})
      link = start!(user, vault, [file("a", "a.txt"), file("b", "b.txt")])
      base = fetch_opts(port)[:resolve]

      flip = fn url ->
        ServiceConfig.put_override(:mcp_file_params, false)
        base.(url)
      end

      assert :ok =
               RemoteImport.run(%{"link_id" => link.id, "user_id" => user.id},
                 fetch: [resolve: flip]
               )

      assert status(user, link, "a") == "committed"
      assert status(user, link, "b") == "disabled"
      assert UploadLinks.get_import(user, link.id).sources_ct == nil
    end

    test "with the staging bucket unset the import is off: refused, and a queued job ends disabled",
         %{user: user, vault: vault} do
      link = start!(user, vault, [file("a", "a.txt")])
      Application.put_env(:engram, :storage_staging_bucket, nil)

      refute RemoteImport.enabled?()
      assert {:error, :disabled} = RemoteImport.start(user, vault, "Inbox", [file("b", "b.txt")])

      assert :ok =
               perform_job(ImportRemoteAttachments, %{"link_id" => link.id, "user_id" => user.id})

      assert status(user, link, "a") == "disabled"
    end

    test "the same file ids twice make one import", %{user: user, vault: vault} do
      files = [file("a", "a.txt"), file("b", "b.txt")]
      a = start!(user, vault, files)
      b = start!(user, vault, Enum.reverse(files))
      assert a.id == b.id
      assert [_] = all_enqueued(worker: ImportRemoteAttachments)
    end

    # A looping agent (or an injected prompt) calling with fresh file ids
    # must not fill the table or the 2-slot import queue: the same per-user
    # cap as unredeemed page links holds the imports still open.
    test "at most max_unredeemed imports are open per user; a re-run still answers",
         %{user: user, vault: vault} do
      cap = UploadLinks.max_unredeemed()
      links = for i <- 1..cap, do: start!(user, vault, [file("f#{i}", "f#{i}.txt")])

      assert {:error, :too_many_links} =
               RemoteImport.start(user, vault, "Inbox", [file("over", "over.txt")])

      # A repeat call with the same files (how ChatGPT polls) is not new work.
      assert {:ok, again} = RemoteImport.start(user, vault, "Inbox", [file("f1", "f1.txt")])
      assert again.id == hd(links).id

      # One import finishing (its sources nulled) frees a slot.
      :ok = UploadLinks.put_result(user, List.last(links), "f#{cap}", %{"status" => "exists"})
      :ok = UploadLinks.drop_sources(user, List.last(links))
      assert {:ok, _} = RemoteImport.start(user, vault, "Inbox", [file("next", "next.txt")])
    end

    test "a re-run cannot reopen a finished import past the open cap",
         %{user: user, vault: vault} do
      cap = UploadLinks.max_unredeemed()
      finished = start!(user, vault, [file("old", "old.txt")])

      :ok =
        UploadLinks.put_result(user, finished, "old", %{"status" => "transport_error"})

      :ok = UploadLinks.drop_sources(user, finished)
      for i <- 1..cap, do: start!(user, vault, [file("f#{i}", "f#{i}.txt")])

      assert {:error, :too_many_links} =
               RemoteImport.start(user, vault, "Inbox", [file("old", "old.txt")])
    end

    test "the same files into another vault are another import", %{user: user, vault: vault} do
      other = Engram.Fixtures.insert_vault!(user, "Other")
      files = [file("a", "a.txt")]
      a = start!(user, vault, files)
      b = start!(user, other, files)
      refute a.id == b.id
      assert b.vault_id == other.id
    end

    test "download_url is never in job args, the row in clear, or the logs", %{
      user: user,
      vault: vault
    } do
      port = host(%{"/a" => ok("x")})

      log =
        capture_log(fn ->
          link = start!(user, vault, [file("a", "a.txt")])
          assert :ok = run(link, port)
        end)

      refute log =~ "SECRET-a"

      for job <- all_enqueued(worker: ImportRemoteAttachments) do
        assert Map.keys(job.args) |> Enum.sort() == ["link_id", "user_id"]
        refute inspect(job.args) =~ "SECRET"
      end

      [row] =
        Repo.all(from(l in UploadLink, where: l.user_id == ^user.id), skip_tenant_check: true)

      refute inspect(row, limit: :infinity, printable_limit: :infinity) =~ "SECRET"
      refute inspect(row.results) =~ "a.txt"
    end

    test "the import never touches part_sums_ct (only Seal opens it)" do
      for file <-
            ~w(lib/engram/attachments/remote_import.ex lib/engram/attachments/remote_fetch.ex) do
        refute File.read!(file) =~ "part_sums", "#{file} references part_sums"
      end
    end
  end
end
