defmodule Engram.Webhooks.PaddleTest do
  use ExUnit.Case, async: true

  alias Engram.Webhooks.Paddle

  @old "pdl_ntfn_old_secret"
  @new "pdl_ntfn_new_secret"
  @payload ~s({"event_type":"transaction.completed","event_id":"evt_1"})

  defp now, do: to_string(System.system_time(:second))

  defp header(secret, ts, payload) do
    h1 = :crypto.mac(:hmac, :sha256, secret, "#{ts}:#{payload}") |> Base.encode16(case: :lower)
    "ts=#{ts};h1=#{h1}"
  end

  describe "verify/3" do
    test "a single secret keeps working and reports index 0" do
      ts = now()
      assert {:ok, 0} = Paddle.verify(@payload, header(@old, ts, @payload), @old)
    end

    test "matches on the second of two comma-separated secrets" do
      ts = now()
      assert {:ok, 1} = Paddle.verify(@payload, header(@new, ts, @payload), "#{@old},#{@new}")
    end

    test "matches on the first of two secrets" do
      ts = now()
      assert {:ok, 0} = Paddle.verify(@payload, header(@old, ts, @payload), "#{@old},#{@new}")
    end

    test "rejects when no secret in the list matches" do
      ts = now()

      assert {:error, "invalid signature"} =
               Paddle.verify(@payload, header("other", ts, @payload), "#{@old},#{@new}")
    end

    test "trims whitespace and ignores empty entries, index counts only real secrets" do
      ts = now()

      assert {:ok, 1} =
               Paddle.verify(@payload, header(@new, ts, @payload), " #{@old} , ,,#{@new} \n")
    end

    test "an empty entry is never usable as a key" do
      ts = now()

      assert {:error, "invalid signature"} =
               Paddle.verify(@payload, header("", ts, @payload), "#{@old},,")
    end

    test "rejects a tampered body even when signed by a configured secret" do
      ts = now()
      sig = header(@new, ts, @payload)

      assert {:error, "invalid signature"} =
               Paddle.verify(@payload <> " ", sig, "#{@old},#{@new}")
    end

    test "keeps the replay window for every secret" do
      ts = to_string(System.system_time(:second) - 600)

      assert {:error, "timestamp too old"} =
               Paddle.verify(@payload, header(@new, ts, @payload), "#{@old},#{@new}")
    end

    test "unset, blank or all-empty config is not configured" do
      ts = now()
      sig = header(@old, ts, @payload)

      for raw <- [nil, "", " , ,"] do
        assert {:error, "webhook secret not configured"} = Paddle.verify(@payload, sig, raw)
      end
    end

    # Paddle sends one h1 per live secret while it rotates a destination's
    # key (`ts=..;h1=<old>;h1=<new>`); only the first h1 was ever checked.
    test "matches any h1 when Paddle sends several" do
      ts = now()
      ["ts=" <> _, "h1=" <> old_h1] = String.split(header(@old, ts, @payload), ";")
      ["ts=" <> _, "h1=" <> new_h1] = String.split(header(@new, ts, @payload), ";")
      sig = "ts=#{ts};h1=#{old_h1};h1=#{new_h1}"

      assert {:ok, 0} = Paddle.verify(@payload, sig, @new)
      assert {:ok, 0} = Paddle.verify(@payload, sig, @old)
      assert {:error, "invalid signature"} = Paddle.verify(@payload, sig, "other")
    end

    test "an h1 inside another key's value is not a signature" do
      ts = now()
      ["ts=" <> _, "h1=" <> h1] = String.split(header(@old, ts, @payload), ";")

      assert {:error, "invalid signature format"} =
               Paddle.verify(@payload, "ts=#{ts};xh1=#{h1}", @old)
    end

    test "rejects a malformed header" do
      assert {:error, "invalid signature format"} = Paddle.verify(@payload, "garbage", @old)
    end
  end
end
