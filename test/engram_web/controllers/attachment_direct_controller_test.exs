defmodule EngramWeb.AttachmentDirectControllerTest do
  @moduledoc """
  The direct-transfer routes over HTTP (#2896, spec 2026-12-09 sections 5,
  6 and 10): credential gating, the kill switch, per-file statuses,
  `no-store`, and no bearer secret in an error body or a log line.
  """
  # async: false: other files swap the global :storage adapter.
  use EngramWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Engram.Accounts
  alias Engram.Attachments
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Upload
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage.InMemory

  setup %{conn: conn} do
    ServiceConfig.put_override(:direct_attachments, true)
    user = insert(:user)
    insert(:subscription, user: user, tier: "pro", status: "active")
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user, vault: vault}
  end

  defp sealed(bytes) do
    key = SegmentedCipher.new_file_key()
    id = Ecto.UUID.generate()
    {:ok, ps, count} = SegmentedCipher.layout(byte_size(bytes))

    parts =
      for i <- 0..(count - 1) do
        plain =
          if bytes == "",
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
      "mtime" => 1.0,
      "file_key" => Base.encode64(file.key),
      "part_sha256" => Enum.map(file.parts, &Base.encode64(:crypto.hash(:sha256, &1)))
    }
  end

  defp bearer(conn, token),
    do:
      conn
      |> delete_req_header("authorization")
      |> put_req_header("authorization", "Bearer #{token}")

  defp start(conn, items), do: post(conn, "/api/attachment-uploads/direct", %{uploads: items})

  defp complete(conn, file),
    do:
      post(conn, "/api/attachment-uploads/complete", %{
        uploads: [%{upload_id: file.id, plaintext_digest: Base.encode64(file.digest)}]
      })

  test "start, PUT, complete, download: every response no-store, no secret logged",
       %{conn: conn} do
    bytes = :crypto.strong_rand_bytes(4000)
    file = sealed(bytes)

    log =
      capture_log(fn ->
        resp = start(conn, [item(file, "img/a.png")])
        assert get_resp_header(resp, "cache-control") == ["no-store"]

        assert %{
                 "uploads" => [
                   %{"status" => 201, "upload_id" => id, "urls" => [%{"n" => 1, "url" => url}]}
                 ]
               } =
                 json_response(resp, 200)

        assert id == file.id
        assert {:ok, _} = InMemory.put_presigned(url, hd(file.parts))

        resp = complete(conn, file)
        assert get_resp_header(resp, "cache-control") == ["no-store"]

        assert %{
                 "uploads" => [
                   %{"status" => 200, "pending" => true, "upload_id" => ^id, "attachment" => att}
                 ]
               } =
                 json_response(resp, 200)

        assert att["path"] == "img/a.png"

        # Pending: no URL yet.
        resp = post(conn, "/api/attachments/download-targets", %{paths: ["img/a.png"]})

        assert %{
                 "targets" => [
                   %{
                     "status" => 503,
                     "code" => "verify_pending",
                     "path" => "img/a.png",
                     "retry_after" => 5
                   }
                 ]
               } =
                 json_response(resp, 200)

        row = Repo.get!(Engram.Attachments.Attachment, att["id"], skip_tenant_check: true)
        %Ecto.Changeset{changes: %{args: args}} = Engram.Attachments.Verify.job(row)

        :ok =
          Oban.Testing.perform_job(
            Engram.Workers.VerifyAttachment,
            Map.new(args, fn {k, v} -> {to_string(k), v} end),
            repo: Repo
          )

        resp = post(conn, "/api/attachments/download-targets", %{paths: ["img/a.png"]})
        assert get_resp_header(resp, "cache-control") == ["no-store"]
        assert %{"targets" => [target]} = json_response(resp, 200)
        assert target["status"] == 200
        assert target["segment_count"] == 1
        assert target["upload_id"] == file.id
        {:ok, blob} = InMemory.get_presigned(target["url"])
        {:ok, key} = Base.decode64(target["file_key"])
        assert {:ok, ^bytes} = SegmentedCipher.open_segment(blob, key, file.id, 0, 1)
      end)

    refute log =~ ~r/x-amz-signature/i
    refute log =~ Base.encode64(file.key)
    refute log =~ Base.encode64(file.digest)
  end

  test "a 0-byte file goes direct end to end", %{conn: conn} do
    file = sealed("")

    assert %{"uploads" => [%{"status" => 201, "urls" => [%{"url" => url}]}]} =
             conn |> start([item(file, "e.txt")]) |> json_response(200)

    {:ok, _} = InMemory.put_presigned(url, hd(file.parts))
    assert %{"uploads" => [%{"status" => 200}]} = conn |> complete(file) |> json_response(200)
  end

  # Engram-obsidian#662: the per-file answer is the single-request route's 409.
  test "a stale base_hash is a per-file 409 version_conflict", %{conn: conn} do
    single = fn bytes, extra ->
      post(
        conn,
        "/api/attachments",
        Map.merge(%{path: "a.png", content_base64: Base.encode64(bytes), mtime: 1.0}, extra)
      )
    end

    %{"attachment" => %{"content_hash" => h1}} = "v1" |> single.(%{}) |> json_response(200)
    %{"attachment" => %{"content_hash" => h2}} = "v2" |> single.(%{}) |> json_response(200)
    whole = "v3" |> single.(%{base_hash: h1}) |> json_response(409)

    stale = sealed("v3")
    fresh = sealed("other")

    %{"uploads" => sessions} =
      conn |> start([item(stale, "a.png"), item(fresh, "b.png")]) |> json_response(200)

    for {%{"urls" => [%{"url" => url}]}, file} <- Enum.zip(sessions, [stale, fresh]),
        do: {:ok, _} = InMemory.put_presigned(url, hd(file.parts))

    uploads =
      for {file, extra} <- [{stale, %{base_hash: h1}}, {fresh, %{}}],
          do:
            Map.merge(
              %{upload_id: file.id, plaintext_digest: Base.encode64(file.digest)},
              extra
            )

    assert %{"uploads" => [conflict, ok]} =
             conn
             |> post("/api/attachment-uploads/complete", %{uploads: uploads})
             |> json_response(200)

    assert conflict["error"] == "version_conflict"
    assert conflict["server_attachment"]["content_hash"] == h2
    assert conflict["server_attachment"]["path"] == "a.png"
    assert conflict == Map.merge(whole, %{"status" => 409, "upload_id" => stale.id})
    # One stale file does not hold back the rest of the batch.
    assert ok["status"] == 200
    assert conn |> get("/api/attachments/a.png?raw=1") |> response(200) == "v2"
  end

  test "per-file refusals carry their status and no URL", %{conn: conn, user: user} do
    insert(:user_limit_override, user: user, key: "attachment_bytes_cap", value: %{"v" => 10})
    big = sealed(String.duplicate("a", 100))
    exe = sealed("MZ")

    assert %{"uploads" => [quota, blocked]} =
             conn |> start([item(big, "big.txt"), item(exe, "run.exe")]) |> json_response(200)

    assert %{
             "status" => 402,
             "error" => "limit_exceeded",
             "reason" => "attachments_quota_exceeded"
           } = quota

    assert quota["upload_id"] == big.id
    assert %{"status" => 415, "error" => "extension_not_allowed"} = blocked
    refute Map.has_key?(quota, "urls")
  end

  test "batch bounds answer 413 before any work", %{conn: conn} do
    files = for i <- 1..51, do: item(sealed("x"), "f#{i}.txt")
    assert %{"error" => "too_many_files"} = conn |> start(files) |> json_response(413)
  end

  test "kill switch: start and download-targets answer via server", %{
    conn: conn,
    user: user,
    vault: vault
  } do
    {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "a.png", content: "x"})
    ServiceConfig.put_override(:direct_attachments, false)

    assert %{"uploads" => [%{"via" => "server"}]} =
             conn |> start([item(sealed("x"), "b.txt")]) |> json_response(200)

    assert %{"targets" => [%{"via" => "server", "path" => "a.png"}]} =
             conn
             |> post("/api/attachments/download-targets", %{paths: ["a.png"]})
             |> json_response(200)
  end

  test "a rotation answers 503 with assembled false; the drain marks reason drain",
       %{conn: conn, user: user} do
    file = sealed("hello")

    %{"uploads" => [%{"urls" => [%{"url" => url}]}]} =
      conn |> start([item(file, "a.txt")]) |> json_response(200)

    {:ok, _} = InMemory.put_presigned(url, hd(file.parts))

    set_user!(user, dek_rotation_locked_at: DateTime.utc_now())

    assert %{
             "uploads" => [
               %{"status" => 503, "error" => "rotation_in_progress", "assembled" => false}
             ]
           } =
             conn |> complete(file) |> json_response(200)

    set_user!(user,
      dek_rotation_locked_at: nil,
      dek_rotation_requested_at: DateTime.add(DateTime.utc_now(), -11 * 60)
    )

    resp = start(conn, [item(sealed("y"), "b.txt")])

    assert %{"error" => "rotation_in_progress", "reason" => "drain", "assembled" => false} =
             json_response(resp, 503)

    assert get_resp_header(resp, "retry-after") == ["60"]
  end

  describe "credentials" do
    test "an OAuth grant is refused 403 on every direct route", %{conn: conn, user: user} do
      token = Accounts.generate_jwt(ensure_external_id(user), %{"scope" => "mcp"})
      conn = bearer(conn, token)

      for {path, body} <- [
            {"/api/attachment-uploads/direct", %{uploads: [item(sealed("x"), "a.txt")]}},
            {"/api/attachment-uploads/complete", %{uploads: []}},
            {"/api/attachment-uploads/#{Ecto.UUID.generate()}/part-urls", %{parts: []}},
            {"/api/attachments/download-targets", %{paths: ["a.png"]}}
          ] do
        assert conn |> post(path, body) |> json_response(403) |> Map.fetch!("error") =~ "oauth"
      end

      assert Repo.aggregate(from(u in Upload, where: u.user_id == ^user.id), :count,
               skip_tenant_check: true
             ) == 0
    end

    test "the plugin's device token is accepted", %{conn: conn, user: user} do
      conn = bearer(conn, Accounts.generate_jwt(ensure_external_id(user), %{"cred" => "device"}))

      assert %{"uploads" => [%{"status" => 201}]} =
               conn |> start([item(sealed("x"), "a.txt")]) |> json_response(200)
    end

    test "a read-level key gets download targets but cannot start", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      {:ok, att} = Attachments.upsert_attachment(user, vault, %{path: "a.png", content: "x"})
      {:ok, raw, _} = Accounts.create_api_key(user, "ro", {%{}, "read"})
      conn = bearer(conn, raw)

      assert %{"targets" => [%{"status" => 200, "id" => id}]} =
               conn
               |> post("/api/attachments/download-targets", %{ids: [att.id]})
               |> json_response(200)

      assert id == att.id
      assert conn |> start([item(sealed("x"), "b.txt")]) |> json_response(403)
    end

    test "another user's row is a plain 404 with no URL or key", %{conn: conn} do
      other = insert(:user)
      insert(:subscription, user: other, tier: "pro", status: "active")
      other_vault = insert(:vault, user: other, is_default: true)

      {:ok, att} =
        Attachments.upsert_attachment(other, other_vault, %{path: "a.png", content: "x"})

      assert %{"targets" => [target]} =
               conn
               |> post("/api/attachments/download-targets", %{ids: [att.id]})
               |> json_response(200)

      assert target == %{"status" => 404, "error" => "not_found", "id" => att.id}
    end
  end

  test "the socket advertises direct_attachments only to accepted credentials" do
    ServiceConfig.put_override(:direct_attachments, true)
    assert EngramWeb.UserChannel.features(%{oauth_claims: nil}).direct_attachments
    refute EngramWeb.UserChannel.features(%{oauth_claims: %{"gid" => "g"}}).direct_attachments
    ServiceConfig.put_override(:direct_attachments, false)
    refute EngramWeb.UserChannel.features(%{}).direct_attachments
  end

  defp set_user!(user, set) do
    {1, _} =
      Repo.update_all(from(u in Engram.Accounts.User, where: u.id == ^user.id), [set: set],
        skip_tenant_check: true
      )

    Engram.Cache.evict(:user, user.id)
    :ok
  end
end
