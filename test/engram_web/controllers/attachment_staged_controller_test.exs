defmodule EngramWeb.AttachmentStagedControllerTest do
  @moduledoc """
  The staged (MCP) upload routes (spec 2026-12-18 section 4): start answers
  201 with presigned part URLs, complete answers 202 sealing, status polls
  through `GET /api/attachment-uploads/:id`, and the refusals an agent acts
  on (`staged_unavailable` naming the parts protocol, `use_single_request`).
  Every answer is `no-store`. The seal itself is `Engram.Attachments.StagedTest`.
  """
  # async: false: the staging bucket is application env.
  use EngramWeb.ConnCase, async: false

  import Engram.Test.RandomText

  alias Engram.ServiceConfig
  alias Engram.Storage.InMemory

  @mib 1024 * 1024
  @part 8 * @mib

  setup %{conn: conn} do
    ServiceConfig.put_override(:direct_attachments, true)
    ServiceConfig.put_override(:attachments_v3, true)
    ServiceConfig.put_override(:mcp_staged_uploads, true)
    prev = Application.get_env(:engram, :storage_staging_bucket)
    Application.put_env(:engram, :storage_staging_bucket, "engram-test-upload-staging")
    on_exit(fn -> Application.put_env(:engram, :storage_staging_bucket, prev) end)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    vault = Engram.Fixtures.insert_vault!(user, "Staged")

    vault
    |> Ecto.Changeset.change(is_default: true)
    |> Engram.Repo.update!(skip_tenant_check: true)

    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    insert(:user_limit_override, user: user, key: "max_file_bytes", value: %{"v" => 100 * @mib})
    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user}
  end

  defp bytes, do: random_text(@part + 4 * @mib)

  defp parts(b), do: for(<<p::binary-size(@part) <- b>>, do: p) ++ tail(b)

  defp tail(b) do
    case rem(byte_size(b), @part) do
      0 -> []
      r -> [binary_part(b, byte_size(b) - r, r)]
    end
  end

  defp sums(b), do: Enum.map(parts(b), &Base.encode64(:crypto.hash(:sha256, &1)))

  defp start(conn, b, path \\ "big.csv") do
    post(conn, "/api/attachment-uploads/staged", %{
      path: path,
      size_bytes: byte_size(b),
      mtime: 1.0,
      part_sha256: sums(b)
    })
  end

  test "start, PUT, complete, poll: 201, 202 sealing, then sealing status", %{conn: conn} do
    b = bytes()
    res = start(conn, b)
    assert get_resp_header(res, "cache-control") == ["no-store"]
    body = json_response(res, 201)
    assert body["part_size"] == @part
    assert body["part_count"] == 2
    assert [%{"n" => 1, "url" => u1}, %{"n" => 2, "url" => u2}] = body["urls"]
    [p1, p2] = parts(b)
    assert {:ok, _} = InMemory.put_presigned(u1, p1)
    assert {:ok, _} = InMemory.put_presigned(u2, p2)

    res = post(conn, "/api/attachment-uploads/staged/#{body["upload_id"]}/complete")
    assert %{"status" => "sealing", "retry_after" => 5} = json_response(res, 202)
    assert get_resp_header(res, "retry-after") == ["5"]

    status = conn |> get("/api/attachment-uploads/#{body["upload_id"]}") |> json_response(200)
    assert status["status"] == "sealing"
  end

  test "part-urls presigns more parts; complete lists the missing ones", %{conn: conn} do
    b = bytes()

    %{"upload_id" => id} =
      conn
      |> post("/api/attachment-uploads/staged", %{
        path: "a.csv",
        size_bytes: byte_size(b),
        mtime: 1.0
      })
      |> json_response(201)

    assert %{"error" => "missing_parts"} =
             conn |> post("/api/attachment-uploads/staged/#{id}/complete") |> json_response(409)

    [s1, _] = sums(b)

    assert %{"urls" => [%{"n" => 1}]} =
             conn
             |> post("/api/attachment-uploads/staged/#{id}/part-urls", %{
               parts: [%{n: 1, sha256: s1}]
             })
             |> json_response(200)
  end

  test "a small file is staged like a large one; an empty one is use_single_request",
       %{conn: conn} do
    assert %{"part_count" => 1, "urls" => [%{"n" => 1}]} =
             conn |> start("0123456789", "small.csv") |> json_response(201)

    res =
      post(conn, "/api/attachment-uploads/staged", %{path: "a.csv", size_bytes: 0, mtime: 1.0})

    assert %{"error" => "use_single_request"} = json_response(res, 400)
  end

  test "the flag off is 409 staged_unavailable naming the parts protocol", %{conn: conn} do
    ServiceConfig.put_override(:mcp_staged_uploads, false)

    assert %{
             "error" => "staged_unavailable",
             "reason" => "disabled",
             "use" => "/api/attachment-uploads"
           } =
             conn |> start(bytes()) |> json_response(409)
  end

  test "no staging bucket is 409 staged_unavailable", %{conn: conn} do
    Application.put_env(:engram, :storage_staging_bucket, nil)

    assert %{"error" => "staged_unavailable", "reason" => "disabled"} =
             conn |> start(bytes()) |> json_response(409)
  end

  test "the v3 lane behind is 409 staged_unavailable busy", %{conn: conn} do
    %{"attachment_id" => Ecto.UUID.generate(), "size_bytes" => 10}
    |> Oban.Job.new(
      worker: Engram.Workers.VerifyAttachment,
      queue: Engram.Attachments.VerifyLane.queue()
    )
    |> Ecto.Changeset.put_change(:state, "available")
    |> Ecto.Changeset.put_change(
      :scheduled_at,
      DateTime.add(DateTime.utc_now(), -(Engram.Attachments.VerifyLane.default_age_s() + 60))
    )
    |> Engram.Repo.insert!()

    assert %{"error" => "staged_unavailable", "reason" => "busy"} =
             conn |> start(bytes()) |> json_response(409)
  end

  test "small seals not drained is 503 sealing_busy with Retry-After and no other route",
       %{conn: conn} do
    lane = Engram.Attachments.VerifyLane

    %{"upload_id" => Ecto.UUID.generate(), "size_bytes" => 10}
    |> Oban.Job.new(worker: Engram.Workers.SealAttachment, queue: lane.small_queue())
    |> Ecto.Changeset.put_change(:state, "available")
    |> Ecto.Changeset.put_change(
      :scheduled_at,
      DateTime.add(DateTime.utc_now(), -(lane.small_wait_limit_s() + 60))
    )
    |> Engram.Repo.insert!()

    res = start(conn, "small", "small.csv")
    assert json_response(res, 503) == %{"error" => "sealing_busy"}
    assert get_resp_header(res, "retry-after") == ["30"]
  end
end
