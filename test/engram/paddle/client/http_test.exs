defmodule Engram.Paddle.Client.HTTPTest do
  use ExUnit.Case, async: false

  alias Engram.Paddle.Client.HTTP

  @since ~U[2026-01-01 00:00:00Z]

  setup do
    bypass = Bypass.open()

    Application.put_env(:engram, :paddle_api_key, "test-key")
    Application.put_env(:engram, :paddle_api_base_url, "http://localhost:#{bypass.port}")

    on_exit(fn ->
      Application.delete_env(:engram, :paddle_api_key)
      Application.delete_env(:engram, :paddle_api_base_url)
    end)

    %{bypass: bypass}
  end

  describe "list_subscriptions/1 pagination" do
    test "returns single-page flattened list when no next", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/subscriptions", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "data" => [%{"id" => "sub_1"}],
            "meta" => %{"pagination" => %{"next" => nil}}
          })
        )
      end)

      assert {:ok, [%{"id" => "sub_1"}]} = HTTP.list_subscriptions(@since)
    end

    test "stops on has_more=false even when next URL is present", %{bypass: bypass} do
      # Real Paddle ALWAYS returns a `next` URL, even on the last page —
      # `has_more` is the authoritative terminator (per Paddle docs). The
      # client must stop on has_more=false and NOT follow `next`, otherwise
      # it walks past the last page until the loop/cap guard trips.
      next_url = "http://localhost:#{bypass.port}/subscriptions?after=sub_1"
      counter = :counters.new(1, [])

      Bypass.expect(bypass, "GET", "/subscriptions", fn conn ->
        :counters.add(counter, 1, 1)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "data" => [%{"id" => "sub_1"}],
            "meta" => %{"pagination" => %{"next" => next_url, "has_more" => false}}
          })
        )
      end)

      assert {:ok, [%{"id" => "sub_1"}]} = HTTP.list_subscriptions(@since)
      # Exactly one request — the next URL must not be followed.
      assert :counters.get(counter, 1) == 1
    end

    test "follows next when has_more=true, stops on the has_more=false page",
         %{bypass: bypass} do
      # Multi-page walk driven by has_more, with `next` populated on every
      # page (including the last) the way real Paddle behaves.
      base = "http://localhost:#{bypass.port}"

      Bypass.expect(bypass, "GET", "/subscriptions", fn conn ->
        body =
          case conn.query_string do
            "after=sub_1" ->
              %{
                "data" => [%{"id" => "sub_2"}],
                "meta" => %{
                  "pagination" => %{
                    "next" => "#{base}/subscriptions?after=sub_2",
                    "has_more" => false
                  }
                }
              }

            _ ->
              %{
                "data" => [%{"id" => "sub_1"}],
                "meta" => %{
                  "pagination" => %{
                    "next" => "#{base}/subscriptions?after=sub_1",
                    "has_more" => true
                  }
                }
              }
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end)

      assert {:ok, [%{"id" => "sub_1"}, %{"id" => "sub_2"}]} = HTTP.list_subscriptions(@since)
    end

    test "follows meta.pagination.next URL with empty params on follow-up", %{bypass: bypass} do
      next_url = "http://localhost:#{bypass.port}/subscriptions?after=sub_1"

      Bypass.expect(bypass, "GET", "/subscriptions", fn conn ->
        body =
          case conn.query_string do
            "after=sub_1" ->
              %{"data" => [%{"id" => "sub_2"}], "meta" => %{"pagination" => %{"next" => nil}}}

            _ ->
              %{
                "data" => [%{"id" => "sub_1"}],
                "meta" => %{"pagination" => %{"next" => next_url, "has_more" => true}}
              }
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end)

      assert {:ok, [%{"id" => "sub_1"}, %{"id" => "sub_2"}]} = HTTP.list_subscriptions(@since)
    end

    test "treats empty-string next as terminator", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/subscriptions", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "data" => [%{"id" => "sub_1"}],
            "meta" => %{"pagination" => %{"next" => ""}}
          })
        )
      end)

      assert {:ok, [%{"id" => "sub_1"}]} = HTTP.list_subscriptions(@since)
    end

    test "returns :partial with :pagination_loop tag when same next URL is returned twice",
         %{bypass: bypass} do
      # Paddle returns the same next URL every time → would otherwise
      # infinite-recurse. The seen-URL guard must stop, return :partial
      # tagged with :pagination_loop, and surface what we've collected.
      loop_url = "http://localhost:#{bypass.port}/subscriptions?cursor=loop"

      Bypass.expect(bypass, "GET", "/subscriptions", fn conn ->
        body = %{
          "data" => [%{"id" => "sub_loop_" <> (conn.query_string || "first")}],
          "meta" => %{"pagination" => %{"next" => loop_url, "has_more" => true}}
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end)

      assert {:partial, results, :pagination_loop} = HTTP.list_subscriptions(@since)
      assert results != []
      # And critically — it terminates.
    end

    test "returns :partial with :max_pages_exceeded when Paddle keeps returning fresh next URLs",
         %{bypass: bypass} do
      # Bypass always returns a fresh next URL with the page number — the
      # seen-URL guard never trips. The @max_pages 50 cap MUST stop it
      # so the daily Oban worker can't be DoS'd by Paddle misbehavior.
      base = "http://localhost:#{bypass.port}"
      counter = :counters.new(1, [])

      Bypass.expect(bypass, "GET", "/subscriptions", fn conn ->
        n = :counters.get(counter, 1)
        :counters.add(counter, 1, 1)

        body = %{
          "data" => [%{"id" => "sub_p#{n}"}],
          "meta" => %{
            "pagination" => %{"next" => "#{base}/subscriptions?cursor=p#{n}", "has_more" => true}
          }
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end)

      assert {:partial, results, :max_pages_exceeded} = HTTP.list_subscriptions(@since)
      # Cap is @max_pages 50 — should hit it and stop.
      assert length(results) >= 50
    end

    test "returns {:error, {:paddle_error, status, body}} on non-200", %{bypass: bypass} do
      # Req's default retry policy retries 5xx up to 4 attempts. Use a
      # 400 (non-retried) so the test doesn't spend 7s in backoff.
      Bypass.expect_once(bypass, "GET", "/subscriptions", fn conn ->
        Plug.Conn.send_resp(conn, 400, ~s({"error": "bad request"}))
      end)

      # body is opaque here — Req may decode JSON if content-type is set,
      # otherwise pass through raw string. Match on status only.
      assert {:error, {:paddle_error, 400, _body}} = HTTP.list_subscriptions(@since)
    end

    test "sends updated_at[GTE] filter and per_page=200 on first request", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/subscriptions", fn conn ->
        assert conn.query_string =~ "updated_at"
        assert conn.query_string =~ "per_page=200"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(%{"data" => [], "meta" => %{}}))
      end)

      assert {:ok, []} = HTTP.list_subscriptions(@since)
    end
  end

  # Paddle caps the transactions list at 30 per page ("the default and
  # maximum"). Reading only the first page hid every older transaction from
  # history and from the invoice ownership check.
  describe "list_transactions/1 pagination" do
    test "walks every page on has_more, asking for 30 per page", %{bypass: bypass} do
      base = "http://localhost:#{bypass.port}"
      first = for i <- 1..30, do: %{"id" => "txn_#{i}"}

      Bypass.expect(bypass, "GET", "/transactions", fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        body =
          case conn.query_params do
            %{"after" => "txn_30"} ->
              %{
                "data" => [%{"id" => "txn_31"}],
                "meta" => %{
                  "pagination" => %{
                    "next" => "#{base}/transactions?after=txn_31",
                    "has_more" => false
                  }
                }
              }

            params ->
              assert params["per_page"] == "30"
              assert params["customer_id"] == "ctm_dev"
              refute Map.has_key?(params, "subscription_id")
              # draft and ready are unpaid checkouts, not history.
              assert params["status"] == "billed,paid,completed,past_due,canceled"

              %{
                "data" => first,
                "meta" => %{
                  "pagination" => %{
                    "next" => "#{base}/transactions?after=txn_30",
                    "has_more" => true
                  }
                }
              }
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end)

      assert {:ok, txns} = HTTP.list_transactions("ctm_dev")
      assert length(txns) == 31
      assert List.last(txns)["id"] == "txn_31"
    end
  end

  # A buyer on /pay waits for this read, and its quota is shared.
  describe "get_transaction/1" do
    test "asks once, whatever Paddle answers", %{bypass: bypass} do
      calls = :counters.new(1, [])

      for {status, n} <- [{500, 1}, {429, 2}] do
        Bypass.expect(bypass, "GET", "/transactions/txn_1", fn conn ->
          :counters.add(calls, 1, 1)

          conn
          |> Plug.Conn.put_resp_header("retry-after", "1")
          |> Plug.Conn.send_resp(status, "{}")
        end)

        assert {:error, {:paddle_error, ^status, _}} = HTTP.get_transaction("txn_1")
        assert :counters.get(calls, 1) == n
      end
    end
  end

  describe "cancel_subscription/3" do
    test "POSTs effective_from + forwards idempotency key", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/subscriptions/sub_abc/cancel", fn conn ->
        assert {"paddle-ik", "hard-delete-42"} in conn.req_headers
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body) == %{"effective_from" => "immediately"}

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(%{"data" => %{"id" => "sub_abc"}}))
      end)

      assert {:ok, %{"id" => "sub_abc"}} =
               HTTP.cancel_subscription("sub_abc", :immediately,
                 idempotency_key: "hard-delete-42"
               )
    end

    test "returns {:error, {:paddle_error, status, body}} on non-200", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/subscriptions/sub_x/cancel", fn conn ->
        Plug.Conn.send_resp(conn, 400, ~s({"error":"bad"}))
      end)

      assert {:error, {:paddle_error, 400, _body}} =
               HTTP.cancel_subscription("sub_x", :next_billing_period, [])
    end
  end
end
