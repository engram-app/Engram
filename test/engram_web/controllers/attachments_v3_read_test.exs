defmodule EngramWeb.AttachmentsV3ReadTest do
  @moduledoc """
  Server reads of format-3 attachments through the inflate gate (spec
  2026-12-16 section 6): `?raw=1` whole and by Range and the base64 JSON
  route all pass it, its one refusal is `503 verify_pending` (`reason:
  read_busy`, `Retry-After: 5`) before any header, and served bytes are
  counted by row format.
  """
  use EngramWeb.ConnCase, async: false

  alias Engram.Attachments.InflateGate
  alias Engram.Test.AttachmentsV3, as: V3

  setup %{conn: conn} do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    vault = Engram.Fixtures.insert_vault!(user, "V3Read")
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "v3")
    lift_api_rps_cap!(user)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{api_key}")
      |> put_req_header("x-vault-id", vault.id)

    plain = V3.text(20_000)
    {:ok, att} = Engram.Attachments.upsert_attachment(user, vault, %{path: "n.txt", content: "s"})

    V3.v3_row!(
      user,
      Engram.Repo.get!(Engram.Attachments.Attachment, att.id, skip_tenant_check: true),
      plain
    )

    %{conn: conn, user: user, plain: plain}
  end

  defp assert_read_busy(conn) do
    assert conn.status == 503
    assert get_resp_header(conn, "retry-after") == ["5"]
    assert get_resp_header(conn, "content-range") == []

    assert %{"code" => "verify_pending", "reason" => "read_busy"} =
             Jason.decode!(conn.resp_body)
  end

  test "raw whole, raw Range and the JSON route open v3", %{conn: conn, plain: plain} do
    assert conn |> get("/api/attachments/n.txt?raw=1") |> response(200) == plain

    ranged =
      conn |> put_req_header("range", "bytes=100-199") |> get("/api/attachments/n.txt?raw=1")

    assert response(ranged, 206) == binary_part(plain, 100, 100)
    assert get_resp_header(ranged, "content-range") == ["bytes 100-199/20000"]

    assert %{"content_base64" => b64} =
             conn |> get("/api/attachments/n.txt") |> json_response(200)

    assert Base.decode64!(b64) == plain
  end

  test "a user's ninth concurrent read is 503 read_busy before any header, on every route",
       %{conn: conn, user: user} do
    tickets = for _ <- 1..InflateGate.max_reads_per_user(), do: elem(InflateGate.open(user.id), 1)

    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :attachments, :read_busy]])

    assert_read_busy(get(conn, "/api/attachments/n.txt?raw=1"))

    assert_read_busy(
      conn
      |> put_req_header("range", "bytes=0-9")
      |> get("/api/attachments/n.txt?raw=1")
    )

    assert_read_busy(get(conn, "/api/attachments/n.txt"))

    for _ <- 1..3, do: assert_receive({[:engram, :attachments, :read_busy], ^ref, _, _})

    for t <- tickets, do: InflateGate.close(t)
    assert get(conn, "/api/attachments/n.txt?raw=1").status == 200
  end

  # A Range header the server does not honour (a suffix range, as media
  # players send, or a multi-range) is answered as a full 200. That read
  # must open its first segment before any header like any full read, so
  # a gate refusal is a 503, never a 200 cut off after its headers.
  test "an ignored Range header refuses before any header, never mid-body",
       %{conn: conn, user: user, plain: plain} do
    for range <- ["bytes=-10", "bytes=0-9,20-29", "bytes=9-0"] do
      assert conn
             |> put_req_header("range", range)
             |> get("/api/attachments/n.txt?raw=1")
             |> response(200) == plain
    end

    tickets = for _ <- 1..InflateGate.max_reads_per_user(), do: elem(InflateGate.open(user.id), 1)

    for range <- ["bytes=-10", "bytes=0-9,20-29", "bytes=9-0"] do
      assert_read_busy(
        conn
        |> put_req_header("range", range)
        |> get("/api/attachments/n.txt?raw=1")
      )
    end

    for t <- tickets, do: InflateGate.close(t)
  end

  test "a first segment that waits past the cap is 503 read_busy", %{conn: conn} do
    Application.put_env(:engram, InflateGate, first_wait_ms: 100)
    on_exit(fn -> Application.delete_env(:engram, InflateGate) end)
    test = self()

    holders =
      for n <- 1..InflateGate.slots() do
        spawn_link(fn ->
          {:ok, t} = InflateGate.open("holder-#{n}")

          InflateGate.run(t, :committed, fn ->
            send(test, :held)

            receive do
              :go -> :ok
            end
          end)
        end)
      end

    for _ <- holders, do: assert_receive(:held)

    assert_read_busy(
      conn
      |> put_req_header("range", "bytes=0-9")
      |> get("/api/attachments/n.txt?raw=1")
    )

    for h <- holders, do: send(h, :go)
  end

  test "served plaintext bytes are counted by row format", %{conn: conn} do
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :attachments, :served]])

    conn |> put_req_header("range", "bytes=0-9") |> get("/api/attachments/n.txt?raw=1")
    assert_receive {[:engram, :attachments, :served], ^ref, %{bytes: 10}, %{format: 3}}
  end
end
