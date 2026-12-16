defmodule EngramWeb.AttachmentDirectV3ControllerTest do
  @moduledoc """
  Attachment format v3 over the direct routes (spec 2026-12-16 sections 5,
  7, 8 and 12): the plan in the start answer, per-file `bad_segment_plan`
  and `format_unsupported`, `formats` on download-targets, the socket's
  `attachment_formats`, no `sealed_lens` or segment index in a log line,
  and the v2 JSON shapes unchanged with the flags at their defaults.
  """
  # async: false: other files swap the global :storage adapter.
  use EngramWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Engram.Accounts
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Native
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage.InMemory

  @part 8 * 1024 * 1024

  setup %{conn: conn} do
    ServiceConfig.put_override(:direct_attachments, true)
    user = insert(:user)
    insert(:subscription, user: user, tier: "pro", status: "active")
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user, vault: vault}
  end

  defp text(n), do: n |> :crypto.strong_rand_bytes() |> Base.encode64() |> binary_part(0, n)

  defp sealed_v3(bytes) do
    key = SegmentedCipher.new_file_key()
    id = Ecto.UUID.generate()
    size = byte_size(bytes)
    {:ok, _ps, count} = SegmentedCipher.layout(size)

    segments =
      for i <- 0..(count - 1) do
        plain = binary_part(bytes, min(i * @part, size), max(min(@part, size - i * @part), 0))
        Native.segment_seal_v3(plain, key, Ecto.UUID.dump!(id), i, count)
      end

    %{
      id: id,
      key: key,
      segments: segments,
      lens: Enum.map(segments, &byte_size/1),
      size: size,
      digest: SegmentedCipher.plaintext_digest([bytes])
    }
  end

  defp item_v3(file, path, extra \\ %{}) do
    Map.merge(
      %{
        "client_upload_id" => file.id,
        "path" => path,
        "size_bytes" => file.size,
        "mtime" => 1.0,
        "file_key" => Base.encode64(file.key),
        "format" => 3,
        "sealed_lens" => file.lens
      },
      extra
    )
  end

  defp sealed_v2(bytes) do
    key = SegmentedCipher.new_file_key()
    id = Ecto.UUID.generate()
    {:ok, ps, count} = SegmentedCipher.layout(byte_size(bytes))

    parts =
      for i <- 0..(count - 1) do
        plain = binary_part(bytes, i * ps, min(ps, byte_size(bytes) - i * ps))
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

  defp item_v2(file, path) do
    %{
      "client_upload_id" => file.id,
      "path" => path,
      "size_bytes" => file.size,
      "mtime" => 1.0,
      "file_key" => Base.encode64(file.key),
      "part_sha256" => Enum.map(file.parts, &Base.encode64(:crypto.hash(:sha256, &1)))
    }
  end

  defp start(conn, items), do: post(conn, "/api/attachment-uploads/direct", %{uploads: items})

  defp complete(conn, file),
    do:
      post(conn, "/api/attachment-uploads/complete", %{
        uploads: [%{upload_id: file.id, plaintext_digest: Base.encode64(file.digest)}]
      })

  defp verified!(id) do
    {1, _} =
      Repo.update_all(from(a in Attachment, where: a.id == ^id), [set: [verified: true]],
        skip_tenant_check: true
      )

    :ok
  end

  test "v3 end to end: plan, part URLs, complete, a v3 target; no lens or index in the log",
       %{conn: conn} do
    ServiceConfig.put_override(:attachments_v3, true)
    # A six-digit sealed length no other number in the log is likely to equal.
    file = sealed_v3(text(200_000))
    [len] = file.lens

    log =
      capture_log(fn ->
        resp = start(conn, [item_v3(file, "data/a.json")])
        assert get_resp_header(resp, "cache-control") == ["no-store"]

        assert %{"uploads" => [answer]} = json_response(resp, 200)

        assert %{
                 "status" => 201,
                 "upload_id" => id,
                 "format" => 3,
                 "part_count" => 1,
                 "parts" => [%{"n" => 1, "first_seg" => 0, "last_seg" => 0, "len" => ^len}]
               } = answer

        refute Map.has_key?(answer, "urls")
        refute Map.has_key?(answer, "part_size")
        assert id == file.id

        body = IO.iodata_to_binary(file.segments)
        sum = Base.encode64(:crypto.hash(:sha256, body))

        assert %{"format" => 3, "urls" => [%{"n" => 1, "url" => url}]} =
                 conn
                 |> post("/api/attachment-uploads/#{id}/part-urls", %{
                   parts: [%{n: 1, sha256: sum}]
                 })
                 |> json_response(200)

        assert {:ok, _} = InMemory.put_presigned(url, body)

        assert %{"uploads" => [%{"status" => 200, "attachment" => att}]} =
                 conn |> complete(file) |> json_response(200)

        :ok = verified!(att["id"])
        row = Repo.get!(Attachment, att["id"], skip_tenant_check: true)

        # Without 3 listed: via server.
        assert %{"targets" => [%{"via" => "server"}]} =
                 conn
                 |> post("/api/attachments/download-targets", %{paths: ["data/a.json"]})
                 |> json_response(200)

        assert %{"targets" => [target]} =
                 conn
                 |> post("/api/attachments/download-targets", %{
                   paths: ["data/a.json"],
                   formats: [2, 3]
                 })
                 |> json_response(200)

        assert target["status"] == 200
        assert target["format"] == 3
        assert target["segment_index"] == Base.encode64(row.segment_index)
        refute Map.has_key?(target, "sealed_size")
        assert {:ok, blob} = InMemory.get_presigned(target["url"])
        assert byte_size(blob) == len
      end)

    refute log =~ Integer.to_string(len)
    refute log =~ Base.encode64(file.key)

    row =
      Repo.one!(from(a in Attachment, where: a.upload_id == ^file.id), skip_tenant_check: true)

    refute log =~ Base.encode64(row.segment_index)
  end

  test "per-file bad_segment_plan (400) and format_unsupported (409, formats [2])",
       %{conn: conn} do
    ServiceConfig.put_override(:attachments_v3, true)
    file = sealed_v3(text(100))
    bad = item_v3(file, "a.json", %{"sealed_lens" => [1]})

    assert %{"uploads" => [%{"status" => 400, "error" => "bad_segment_plan"} = refusal]} =
             conn |> start([bad]) |> json_response(200)

    refute Map.has_key?(refusal, "urls")

    ServiceConfig.put_override(:attachments_v3, false)

    assert %{
             "uploads" => [
               %{"status" => 409, "error" => "format_unsupported", "formats" => [2]} = answer
             ]
           } = conn |> start([item_v3(file, "a.json")]) |> json_response(200)

    assert answer["upload_id"] == file.id
  end

  test "v2 JSON shapes are unchanged with the flags at their defaults", %{conn: conn} do
    bytes = :crypto.strong_rand_bytes(3_000)
    file = sealed_v2(bytes)

    assert %{"uploads" => [answer]} =
             conn |> start([item_v2(file, "a.png")]) |> json_response(200)

    assert answer |> Map.keys() |> Enum.sort() ==
             ~w(expires_at part_count part_size status upload_id urls)

    [%{"url" => url}] = answer["urls"]
    assert {:ok, _} = InMemory.put_presigned(url, hd(file.parts))
    assert %{"uploads" => [%{"attachment" => att}]} = conn |> complete(file) |> json_response(200)
    :ok = verified!(att["id"])

    for formats <- [nil, [2], [2, 3]] do
      params = if formats, do: %{paths: ["a.png"], formats: formats}, else: %{paths: ["a.png"]}

      assert %{"targets" => [target]} =
               conn |> post("/api/attachments/download-targets", params) |> json_response(200)

      assert target["status"] == 200
      assert target["segment_count"] == 1
      assert target["upload_id"] == file.id

      for key <- ~w(format segment_index sealed_size retry),
          do: refute(Map.has_key?(target, key), "#{key} in a v2 target")
    end
  end

  test "the socket advertises attachment_formats [2, 3] only with the write flag on" do
    assert EngramWeb.UserChannel.features(%{oauth_claims: nil}).attachment_formats == [2]
    ServiceConfig.put_override(:attachments_v3, true)
    assert EngramWeb.UserChannel.features(%{oauth_claims: nil}).attachment_formats == [2, 3]

    assert EngramWeb.UserChannel.features(%{oauth_claims: %{"gid" => "g"}}).attachment_formats ==
             [2]

    ServiceConfig.put_override(:direct_attachments, false)
    assert EngramWeb.UserChannel.features(%{}).attachment_formats == [2]
  end
end
