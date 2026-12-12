defmodule EngramWeb.ResendWebhookTest do
  use EngramWeb.ConnCase, async: true

  alias Engram.Email.Suppression

  describe "POST /webhooks/resend — signature verification" do
    test "returns 400 when the signature is invalid", %{conn: conn} do
      payload = ~s({"type":"email.bounced","data":{"to":["x@example.com"]}})

      conn =
        conn
        |> with_resend_headers("evt_1", System.system_time(:second), "v1,not-a-real-sig")
        |> post("/webhooks/resend", payload)

      assert json_response(conn, 400)["error"] =~ "signature"
      refute Suppression.suppressed?("x@example.com")
    end

    test "returns 400 for a stale timestamp", %{conn: conn} do
      payload = ~s({"type":"email.bounced","data":{"to":["stale@example.com"]}})
      stale_ts = System.system_time(:second) - 360
      sig = sign_resend("evt_stale", stale_ts, payload)

      conn =
        conn
        |> with_resend_headers("evt_stale", stale_ts, sig)
        |> post("/webhooks/resend", payload)

      assert json_response(conn, 400)["error"] =~ "old"
      refute Suppression.suppressed?("stale@example.com")
    end
  end

  # A validly signed delivery captured inside the 300 s window passes every
  # signature and age check. Its `svix-id` is recorded once handled, so a
  # verbatim replay is acknowledged and does nothing (the store Clerk uses).
  describe "POST /webhooks/resend — svix-id replay store" do
    test "a replayed delivery is acknowledged and not handled again", %{conn: conn} do
      assert conn
             |> post_resend("evt_replay", "email.bounced", ["replay@example.com"])
             |> json_response(200)

      assert Suppression.suppressed?("replay@example.com")
      Engram.Repo.delete_all(Suppression)

      assert build_conn()
             |> post_resend("evt_replay", "email.bounced", ["replay@example.com"])
             |> json_response(200)

      refute Suppression.suppressed?("replay@example.com")
    end

    test "a different svix-id is handled", %{conn: conn} do
      post_resend(conn, "evt_first", "email.bounced", ["first@example.com"])
      Engram.Repo.delete_all(Suppression)

      post_resend(build_conn(), "evt_second", "email.bounced", ["first@example.com"])

      assert Suppression.suppressed?("first@example.com")
    end

    test "a rejected signature records nothing, so the real delivery still runs",
         %{conn: conn} do
      payload = ~s({"type":"email.bounced","data":{"to":["forged@example.com"]}})

      conn
      |> with_resend_headers("evt_forged", System.system_time(:second), "v1,bogus")
      |> post("/webhooks/resend", payload)

      post_resend(build_conn(), "evt_forged", "email.bounced", ["forged@example.com"])

      assert Suppression.suppressed?("forged@example.com")
    end
  end

  describe "POST /webhooks/resend — event handling" do
    test "suppresses recipients on a bounce", %{conn: conn} do
      conn = post_resend(conn, "evt_b", "email.bounced", ["bounce@example.com"])

      assert json_response(conn, 200)["status"] == "ok"
      assert Suppression.suppressed?("bounce@example.com")
    end

    test "suppresses recipients on a complaint", %{conn: conn} do
      conn = post_resend(conn, "evt_c", "email.complained", ["spam@example.com"])

      assert json_response(conn, 200)["status"] == "ok"
      assert Suppression.suppressed?("spam@example.com")
    end

    test "ignores non-suppression events (e.g. delivered)", %{conn: conn} do
      conn = post_resend(conn, "evt_d", "email.delivered", ["fine@example.com"])

      assert json_response(conn, 200)["status"] == "ok"
      refute Suppression.suppressed?("fine@example.com")
    end

    test "suppresses a permanent bounce", %{conn: conn} do
      conn =
        post_resend(conn, "evt_perm", "email.bounced", ["perm@example.com"], %{
          "bounce" => %{"type" => "Permanent"}
        })

      assert json_response(conn, 200)["status"] == "ok"
      assert Suppression.suppressed?("perm@example.com")
    end

    test "ignores a transient bounce (does not suppress)", %{conn: conn} do
      conn =
        post_resend(conn, "evt_trans", "email.bounced", ["transient@example.com"], %{
          "bounce" => %{"type" => "Transient"}
        })

      assert json_response(conn, 200)["status"] == "ok"
      refute Suppression.suppressed?("transient@example.com")
    end

    test "suppresses every recipient in a multi-address event", %{conn: conn} do
      conn =
        post_resend(conn, "evt_multi", "email.complained", ["a@example.com", "b@example.com"])

      assert json_response(conn, 200)["status"] == "ok"
      assert Suppression.suppressed?("a@example.com")
      assert Suppression.suppressed?("b@example.com")
    end

    # An over-long address used to raise on INSERT: a 500, so Resend retried the
    # payload forever and the event's other recipients were never suppressed.
    test "acks and logs an over-long address, still suppressing the rest", %{conn: conn} do
      long = String.duplicate("a", 300) <> "@example.com"

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn = post_resend(conn, "evt_long", "email.bounced", [long, "ok@example.com"])
          assert json_response(conn, 200)["status"] == "ok"
        end)

      assert log =~ "Resend suppression insert failed"
      refute log =~ long
      assert Suppression.suppressed?("ok@example.com")
    end

    test "acknowledges an event with no recipients without crashing", %{conn: conn} do
      payload = Jason.encode!(%{type: "email.bounced", data: %{}})
      ts = System.system_time(:second)
      sig = sign_resend("evt_empty", ts, payload)

      conn =
        conn
        |> with_resend_headers("evt_empty", ts, sig)
        |> post("/webhooks/resend", payload)

      assert json_response(conn, 200)["status"] == "ok"
    end
  end

  defp post_resend(conn, id, type, recipients, extra_data \\ %{}) do
    payload = Jason.encode!(%{type: type, data: Map.merge(%{to: recipients}, extra_data)})
    ts = System.system_time(:second)
    sig = sign_resend(id, ts, payload)

    conn
    |> with_resend_headers(id, ts, sig)
    |> post("/webhooks/resend", payload)
  end

  defp with_resend_headers(conn, id, ts, sig) do
    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("svix-id", id)
    |> put_req_header("svix-timestamp", "#{ts}")
    |> put_req_header("svix-signature", sig)
  end

  defp sign_resend(id, ts, payload) do
    secret =
      Application.fetch_env!(:engram, :resend_webhook_secret)
      |> String.replace_prefix("whsec_", "")
      |> Base.decode64!()

    mac = :crypto.mac(:hmac, :sha256, secret, "#{id}.#{ts}.#{payload}") |> Base.encode64()
    "v1,#{mac}"
  end
end
