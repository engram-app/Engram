defmodule Engram.Attachments.DirectLinkTest do
  @moduledoc """
  Upload-link scope enforced inside `Engram.Attachments.Direct` (spec
  2026-12-18 section 4.5): folder, no overwrite (at start and at commit),
  session ownership, the link's counters, and the plan gates still first.
  """
  use Engram.DataCase, async: false

  import Ecto.Query
  import Mox

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Direct
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Upload
  alias Engram.Attachments.UploadLink
  alias Engram.Attachments.UploadLinks
  alias Engram.Attachments.Uploads
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage.InMemory

  setup do
    ServiceConfig.put_override(:direct_attachments, true)
    ServiceConfig.put_override(:mcp_upload_links, true)
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    user = Engram.Billing.with_subscription(user)
    vault = Engram.Fixtures.insert_vault!(user, "Direct")
    %{user: user, vault: vault}
  end

  defp link!(user, vault, folder, opts \\ []) do
    {:ok, %{token: token}} = UploadLinks.mint(user, vault, folder, opts)
    {:ok, %{session_token: session}} = UploadLinks.redeem(token)
    {:ok, _user, link} = UploadLinks.resolve_session(session)
    link
  end

  defp sealed(bytes) do
    key = SegmentedCipher.new_file_key()
    id = Ecto.UUID.generate()
    {:ok, ps, count} = SegmentedCipher.layout(byte_size(bytes))

    parts =
      for i <- 0..(count - 1) do
        plain =
          if byte_size(bytes) == 0,
            do: "",
            else: binary_part(bytes, i * ps, min(ps, byte_size(bytes) - i * ps))

        SegmentedCipher.seal_segment(plain, key, id, i, count)
      end

    %{
      id: id,
      key: key,
      parts: parts,
      size: byte_size(bytes),
      digest: SegmentedCipher.plaintext_digest([bytes])
    }
  end

  defp item(file, path) do
    %{
      "client_upload_id" => file.id,
      "path" => path,
      "size_bytes" => file.size,
      "file_key" => Base.encode64(file.key),
      "part_sha256" => Enum.map(file.parts, &Base.encode64(:crypto.hash(:sha256, &1)))
    }
  end

  defp start(user, vault, file, path, link) do
    {:ok, [result]} = Direct.start(user, vault, [item(file, path)], link: link)
    result
  end

  defp put_all!(session, file) do
    for %{n: n, url: url} <- session.urls,
        do: {:ok, _} = InMemory.put_presigned(url, Enum.at(file.parts, n - 1))

    :ok
  end

  defp complete(user, vault, file, link, extra \\ %{}) do
    item = %{"upload_id" => file.id, "plaintext_digest" => Base.encode64(file.digest)}
    {:ok, [result]} = Direct.complete(user, vault, [Map.merge(item, extra)], link: link)
    result
  end

  # S3 has joined the parts, the commit has not run.
  defp assemble!(user, vault, file) do
    up = Repo.get!(Upload, file.id, skip_tenant_check: true)
    {:ok, parts, nil} = InMemory.list_parts(up.storage_key, up.s3_upload_id, [])
    {:ok, version} = InMemory.complete_multipart_upload(up.storage_key, up.s3_upload_id, parts)
    {:ok, _} = Uploads.mark_assembled(user, vault, up, version)
  end

  defp live(user, vault, path) do
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
    Attachments.fetch_existing(user, vault.id, Engram.Crypto.hmac_field(filter_key, path))
  end

  describe "folder" do
    test "a file under the folder uploads end to end, as a no-replace link session",
         %{user: user, vault: vault} do
      link = link!(user, vault, "a/b")
      file = sealed("hello")
      assert {:ok, session} = start(user, vault, file, "a/b/hi.txt", link)
      :ok = put_all!(session, file)
      assert {:ok, %Attachment{}} = complete(user, vault, file, link)

      up = Repo.get!(Upload, file.id, skip_tenant_check: true)
      assert up.upload_link_id == link.id
      assert up.no_replace

      assert %{used_files: 1, used_bytes: 5} =
               Repo.get!(UploadLink, link.id, skip_tenant_check: true)
    end

    # #3244: listed before the upload too, so a list cached at the old seq shows.
    test "the uploaded file's folder is in the next folder listing", %{user: user, vault: vault} do
      assert {:ok, []} = Attachments.list_folders(user, vault)

      link = link!(user, vault, "New/Scans")
      file = sealed("hello")
      assert {:ok, session} = start(user, vault, file, "New/Scans/hi.txt", link)
      :ok = put_all!(session, file)
      assert {:ok, []} = Attachments.list_folders(user, vault)

      assert {:ok, %Attachment{}} = complete(user, vault, file, link)
      assert {:ok, ["New/Scans"]} = Attachments.list_folders(user, vault)

      assert {:ok, _, %{"folders" => [%{"folder" => "New", "count" => 0}]}} =
               Engram.MCP.Handlers.handle("list_folder", user, vault, %{"folder" => ""})
    end

    test "segment-wise: `a/b` refuses `a/bc/x` and `a/b` itself", %{user: user, vault: vault} do
      link = link!(user, vault, "a/b")

      assert {:error, :outside_link_folder} = start(user, vault, sealed("x"), "a/bc/x.txt", link)
      assert {:error, :outside_link_folder} = start(user, vault, sealed("x"), "a/b", link)
      assert {:error, :outside_link_folder} = start(user, vault, sealed("x"), "other.txt", link)
    end

    test "escapes: `..`, absolute paths and unicode lookalikes stay refused or inside",
         %{user: user, vault: vault} do
      link = link!(user, vault, "a/b")

      # `..` is dropped by the sanitizer: `a/b/../x` is stored as `a/b/x`,
      # inside; `a/../x` is stored as `a/x`, outside.
      assert {:error, :outside_link_folder} = start(user, vault, sealed("x"), "a/../x.txt", link)
      assert {:error, :outside_link_folder} = start(user, vault, sealed("x"), "../x.txt", link)
      assert {:error, :outside_link_folder} = start(user, vault, sealed("x"), "/etc/x.txt", link)
      # Fullwidth `ｂ` and a fullwidth solidus are not `b` and `/`.
      assert {:error, :outside_link_folder} = start(user, vault, sealed("x"), "a/ｂ/x.txt", link)
      assert {:error, :outside_link_folder} = start(user, vault, sealed("x"), "a／b/x.txt", link)
      assert {:ok, _} = start(user, vault, sealed("x"), "a/b/../b/y.txt", link)
    end
  end

  describe "no overwrite" do
    test "an existing path is refused `:exists` before any session; the row is unchanged",
         %{user: user, vault: vault} do
      {:ok, before} =
        Attachments.upsert_attachment(user, vault, %{path: "in/a.txt", content: "mine"})

      link = link!(user, vault, "in")

      assert {:error, :exists} = start(user, vault, sealed("theirs"), "in/a.txt", link)

      assert Repo.aggregate(from(u in Upload, where: u.upload_link_id == ^link.id), :count,
               skip_tenant_check: true
             ) == 0

      assert live(user, vault, "in/a.txt").content_hash == before.content_hash
    end

    test "empty at start, written by the owner before complete: the session ends `exists`",
         %{user: user, vault: vault} do
      link = link!(user, vault, "in")
      file = sealed("theirs")
      assert {:ok, session} = start(user, vault, file, "in/a.txt", link)
      :ok = put_all!(session, file)

      {:ok, owners} =
        Attachments.upsert_attachment(user, vault, %{path: "in/a.txt", content: "mine"})

      assert {:error, :exists} = complete(user, vault, file, link)
      assert live(user, vault, "in/a.txt").content_hash == owners.content_hash
    end

    for state <- [:uploaded, :assembled] do
      test "a base_hash does not change the `exists` answer (#{state} session)",
           %{user: user, vault: vault} do
        link = link!(user, vault, "in")
        file = sealed("theirs")
        assert {:ok, session} = start(user, vault, file, "in/a.txt", link)
        :ok = put_all!(session, file)
        if unquote(state) == :assembled, do: assemble!(user, vault, file)

        {:ok, owners} =
          Attachments.upsert_attachment(user, vault, %{path: "in/a.txt", content: "mine"})

        assert {:error, :exists} =
                 complete(user, vault, file, link, %{"base_hash" => String.duplicate("0", 64)})

        refute Repo.get(Upload, file.id, skip_tenant_check: true)
        assert live(user, vault, "in/a.txt").content_hash == owners.content_hash
      end
    end

    test "a non-link overwrite still replaces the live row", %{user: user, vault: vault} do
      {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "a.txt", content: "one"})

      assert {:ok, two} =
               Attachments.upsert_attachment(user, vault, %{path: "a.txt", content: "two"})

      assert live(user, vault, "a.txt").content_hash == two.content_hash
    end

    test "upsert_attachment with no_replace refuses a different live file, keeps the same one",
         %{user: user, vault: vault} do
      {:ok, one} = Attachments.upsert_attachment(user, vault, %{path: "a.txt", content: "one"})

      assert {:error, :exists} =
               Attachments.upsert_attachment(user, vault, %{
                 path: "a.txt",
                 content: "two",
                 no_replace: true
               })

      assert {:ok, same} =
               Attachments.upsert_attachment(user, vault, %{
                 path: "a.txt",
                 content: "one",
                 no_replace: true
               })

      assert same.content_hash == one.content_hash
      assert live(user, vault, "a.txt").content_hash == one.content_hash
    end
  end

  describe "ownership" do
    test "a link session replaying another session's client_upload_id gets a conflict",
         %{user: user, vault: vault} do
      file = sealed("web")
      assert {:ok, [{:ok, _}]} = Direct.start(user, vault, [item(file, "in/w.txt")])
      link = link!(user, vault, "in")

      assert {:error, :upload_id_conflict} = start(user, vault, file, "in/w.txt", link)
    end

    test "a link cannot complete a web session, nor the web app a link session",
         %{user: user, vault: vault} do
      link = link!(user, vault, "in")

      web = sealed("web")
      {:ok, [{:ok, web_session}]} = Direct.start(user, vault, [item(web, "in/w.txt")])
      :ok = put_all!(web_session, web)
      assert {:error, :not_found} = complete(user, vault, web, link)

      assert {:error, :not_found} =
               Direct.part_urls(
                 user,
                 vault,
                 web.id,
                 [%{"n" => 1, "sha256" => Base.encode64(:crypto.hash(:sha256, hd(web.parts)))}],
                 link: link
               )

      mine = sealed("link")
      {:ok, link_session} = start(user, vault, mine, "in/l.txt", link)
      :ok = put_all!(link_session, mine)
      assert {:error, :not_found} = complete(user, vault, mine, nil)
    end
  end

  describe "counters" do
    test "the 21st file on a 20-file link is `link_files`", %{user: user, vault: vault} do
      link = link!(user, vault, "in", max_files: 20)
      files = for i <- 1..21, do: {sealed("f#{i}"), "in/f#{i}.txt"}

      {:ok, results} =
        Direct.start(user, vault, Enum.map(files, fn {f, p} -> item(f, p) end), link: link)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 20
      assert List.last(results) == {:error, {:link_limit, :files}}
    end

    # One row lock and one counter update per start, not one statement per
    # file: a 20-file batch was 20 conditional UPDATEs under the start lock.
    test "a 20-file start touches upload_links in at most two statements",
         %{user: user, vault: vault} do
      link = link!(user, vault, "in")
      items = for i <- 1..20, do: item(sealed("f#{i}"), "in/f#{i}.txt")

      queries =
        Engram.TenantQueryCounter.count_matching_queries(
          fn -> assert {:ok, _results} = Direct.start(user, vault, items, link: link) end,
          &(&1 =~ ~s("upload_links"))
        )

      assert length(queries) <= 2, Enum.join(queries, "\n")
      assert %{used_files: 20} = Repo.get!(UploadLink, link.id, skip_tenant_check: true)
    end

    # What the upload page relies on after a lost connection: it asks again
    # with the same id and key instead of opening a second session.
    test "a retried start on a full link is the same session, charged once",
         %{user: user, vault: vault} do
      link = link!(user, vault, "in", max_files: 1)
      file = sealed("hello")
      assert {:ok, %{upload_id: id}} = start(user, vault, file, "in/a.txt", link)

      for _ <- 1..3 do
        assert {:ok, %{upload_id: ^id}} = start(user, vault, file, "in/a.txt", link)
      end

      {:ok, session} = start(user, vault, file, "in/a.txt", link)
      :ok = put_all!(session, file)
      assert {:ok, %Attachment{}} = complete(user, vault, file, link)
      # The lost answer of a complete is asked for again too.
      assert {:ok, %Attachment{}} = complete(user, vault, file, link)

      assert %{used_files: 1, used_bytes: 5} =
               Repo.get!(UploadLink, link.id, skip_tenant_check: true)

      assert {:error, {:link_limit, :files}} = start(user, vault, sealed("x"), "in/b.txt", link)
    end

    test "a retry that overtakes its own first start is that session, charged once",
         %{user: user, vault: vault} do
      prev = Application.get_env(:engram, :storage)
      Application.put_env(:engram, :storage, Engram.MockStorage)
      on_exit(fn -> Application.put_env(:engram, :storage, prev) end)
      stub_with(Engram.MockStorage, InMemory)

      link = link!(user, vault, "in", max_files: 1)
      file = sealed("hello")
      calls = :atomics.new(1, [])

      # Both starts found no session; the other one inserts first.
      stub(Engram.MockStorage, :start_multipart, fn key, opts ->
        if :atomics.add_get(calls, 1, 1) == 1,
          do: {:ok, _} = start(user, vault, file, "in/a.txt", link)

        InMemory.start_multipart(key, opts)
      end)

      assert {:ok, session} = start(user, vault, file, "in/a.txt", link)
      assert :atomics.get(calls, 1) == 2

      assert %{used_files: 1, used_bytes: 5} =
               Repo.get!(UploadLink, link.id, skip_tenant_check: true)

      :ok = put_all!(session, file)
      assert {:ok, %Attachment{}} = complete(user, vault, file, link)
    end

    # The replayed file keeps its place in the answer and costs nothing; the
    # new ones are charged in request order until the link is full.
    test "a batch of an overtaken retry and new files charges only the new ones",
         %{user: user, vault: vault} do
      prev = Application.get_env(:engram, :storage)
      Application.put_env(:engram, :storage, Engram.MockStorage)
      on_exit(fn -> Application.put_env(:engram, :storage, prev) end)
      stub_with(Engram.MockStorage, InMemory)
      test = self()

      link = link!(user, vault, "in", max_files: 2)
      [again, fits, over] = files = for bytes <- ["hello", "abc", "x"], do: sealed(bytes)
      calls = :atomics.new(1, [])

      # The first start of `again` inserts while this batch opens its uploads.
      stub(Engram.MockStorage, :start_multipart, fn key, opts ->
        if :atomics.add_get(calls, 1, 1) == 1,
          do: {:ok, _} = start(user, vault, again, "in/0.txt", link)

        InMemory.start_multipart(key, opts)
      end)

      stub(Engram.MockStorage, :abort_multipart_upload, fn key, id ->
        send(test, :aborted)
        InMemory.abort_multipart_upload(key, id)
      end)

      items = for {file, i} <- Enum.with_index(files), do: item(file, "in/#{i}.txt")

      assert {:ok, [{:ok, replayed}, {:ok, opened}, {:error, {:link_limit, :files}}]} =
               Direct.start(user, vault, items, link: link)

      assert replayed.upload_id == again.id
      assert opened.upload_id == fits.id
      refute Repo.get(Upload, over.id, skip_tenant_check: true)

      # The spare uploads of the replayed and the refused file, no other.
      assert_received :aborted
      assert_received :aborted
      refute_received :aborted

      assert %{used_files: 2, used_bytes: 8} =
               Repo.get!(UploadLink, link.id, skip_tenant_check: true)

      for {session, file} <- [{replayed, again}, {opened, fits}] do
        :ok = put_all!(session, file)
        assert {:ok, %Attachment{}} = complete(user, vault, file, link)
      end
    end

    test "bytes over the link's total are `link_bytes`", %{user: user, vault: vault} do
      link = link!(user, vault, "in", max_total_bytes: 10)
      assert {:ok, _} = start(user, vault, sealed("123456"), "in/a.txt", link)

      assert {:error, {:link_limit, :bytes}} =
               start(user, vault, sealed("12345"), "in/b.txt", link)
    end
  end

  describe "plan gates still run first" do
    test "text-only plan: a PDF via a link is refused by the plan gate; .exe too",
         %{user: user, vault: vault} do
      insert(:user_limit_override,
        user: user,
        key: "attachments_all_types",
        value: %{"v" => false},
        reason: "text-only",
        set_by: "test"
      )

      user = Engram.Billing.with_subscription(Repo.reload!(user))
      link = link!(user, vault, "in")

      assert {:error, :attachment_must_be_text} =
               start(user, vault, sealed("%PDF"), "in/a.pdf", link)

      assert {:error, :attachment_must_be_text} =
               start(user, vault, sealed("MZ"), "in/a.exe", link)
    end

    test "a paid plan's blocklist refuses .exe via a link", %{user: user, vault: vault} do
      link = link!(user, vault, "in")

      assert {:error, {:extension_not_allowed, _}} =
               start(user, vault, sealed("MZ"), "in/a.exe", link)
    end
  end
end
