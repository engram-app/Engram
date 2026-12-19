defmodule Engram.Email.ResendTest do
  # Global app env (the API key and the Req stub options).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Engram.Email.Resend

  setup do
    prev =
      for k <- [:resend_api_key, :resend_req_options], do: {k, Application.get_env(:engram, k)}

    Application.put_env(:engram, :resend_api_key, "re_test_key")
    Application.put_env(:engram, :resend_req_options, plug: {Req.Test, Resend})

    on_exit(fn ->
      for {k, v} <- prev,
          do:
            if(is_nil(v),
              do: Application.delete_env(:engram, k),
              else: Application.put_env(:engram, k, v)
            )
    end)

    # Counts requests, so a test can prove Req did not retry inside one attempt.
    {:ok, calls} = Agent.start_link(fn -> 0 end)
    %{calls: calls}
  end

  defp stub(calls, status, body, headers \\ []) do
    Req.Test.stub(Resend, fn conn ->
      Agent.update(calls, &(&1 + 1))

      headers
      |> Enum.reduce(conn, fn {k, v}, c -> Plug.Conn.put_resp_header(c, k, v) end)
      |> Plug.Conn.put_status(status)
      |> Req.Test.json(body)
    end)
  end

  defp send!, do: Resend.send("someone@example.com", "Subject", "<p>hi</p>")

  test "a 2xx is a send", %{calls: calls} do
    stub(calls, 200, %{"id" => "abc"})
    assert :ok = send!()
  end

  # Req's `retry: :transient` used to retry a 429 twice inside the same Oban
  # attempt, sleeping on Retry-After past the worker's 30 s timeout.
  test "a rate-limit 429 returns at once with Retry-After, no in-request retry", %{calls: calls} do
    stub(calls, 429, %{"name" => "rate_limit_exceeded", "message" => "Too many requests."}, [
      {"retry-after", "7"}
    ])

    assert {:error, {:rate_limited, 7}} = send!()
    assert Agent.get(calls, & &1) == 1
  end

  test "a 429 with no or a malformed Retry-After has no hint", %{calls: calls} do
    stub(calls, 429, %{"name" => "rate_limit_exceeded", "message" => "Too many requests."})
    assert {:error, {:rate_limited, nil}} = send!()

    stub(calls, 429, %{"name" => "rate_limit_exceeded"}, [{"retry-after", "soon"}])
    assert {:error, {:rate_limited, nil}} = send!()

    stub(calls, 429, %{"name" => "rate_limit_exceeded"}, [{"retry-after", "-3"}])
    assert {:error, {:rate_limited, nil}} = send!()
  end

  test "an unknown 429 body is treated as a rate limit", %{calls: calls} do
    stub(calls, 429, %{"weird" => true})
    assert {:error, {:rate_limited, nil}} = send!()
  end

  test "a quota 429 says which quota", %{calls: calls} do
    stub(calls, 429, %{
      "name" => "daily_quota_exceeded",
      "message" => "You have reached your daily email sending quota."
    })

    assert {:error, {:quota_exceeded, :daily}} = send!()

    stub(calls, 429, %{"name" => "monthly_quota_exceeded", "message" => "Monthly quota."})
    assert {:error, {:quota_exceeded, :monthly}} = send!()
  end

  test "logs Resend's error name and message, never the recipient", %{calls: calls} do
    stub(calls, 429, %{
      "name" => "daily_quota_exceeded",
      "message" => "You have reached your daily email sending quota."
    })

    log = capture_log(fn -> send!() end)
    assert log =~ "Resend send failed"
    assert log =~ "status=429"
    assert log =~ "error_name=daily_quota_exceeded"
    assert log =~ "You have reached your daily email sending quota."
    refute log =~ "someone@example.com"
  end

  test "an error message carrying an address is dropped, not logged", %{calls: calls} do
    stub(calls, 422, %{
      "name" => "validation_error",
      "message" => "Invalid `to` field: someone@example.com"
    })

    log = capture_log(fn -> assert {:error, {:http_error, 422}} = send!() end)
    assert log =~ "error_name=validation_error"
    refute log =~ "someone@example.com"
  end

  # #3117: a 429 burst logged at error paged the error-rate alert.
  test "a rate-limit 429 logs at warning, a quota 429 at error", %{calls: calls} do
    stub(calls, 429, %{"name" => "rate_limit_exceeded", "message" => "Too many requests."})
    log = capture_log([level: :warning], fn -> send!() end)
    assert log =~ "[warning]"
    refute log =~ "[error]"

    stub(calls, 429, %{"name" => "daily_quota_exceeded", "message" => "Daily quota."})
    assert capture_log(fn -> send!() end) =~ "[error]"
  end

  test "an idempotency key is sent as the Idempotency-Key header", %{calls: calls} do
    test_pid = self()

    Req.Test.stub(Resend, fn conn ->
      Agent.update(calls, &(&1 + 1))
      send(test_pid, {:key, Plug.Conn.get_req_header(conn, "idempotency-key")})
      Req.Test.json(conn, %{"id" => "abc"})
    end)

    assert :ok = Resend.send("someone@example.com", "S", "<p>hi</p>", idempotency_key: "k-1")
    assert_receive {:key, ["k-1"]}

    assert :ok = send!()
    assert_receive {:key, []}
  end
end
