defmodule Engram.Crypto.OneTimeTokenTest do
  use ExUnit.Case, async: true

  alias Engram.Crypto.OneTimeToken

  @url_safe ~r/\A[A-Za-z0-9_-]+\z/

  describe "raw/1" do
    test "32 random bytes, URL-safe, no padding: 43 characters" do
      raw = OneTimeToken.raw()
      assert byte_size(raw) == 43
      assert raw =~ @url_safe
      assert {:ok, <<_::256>>} = Base.url_decode64(raw, padding: false)
    end

    test "a prefix is prepended to the same 43-character random part" do
      raw = OneTimeToken.raw(prefix: "eul_")
      assert "eul_" <> random = raw
      assert byte_size(random) == 43
      assert random =~ @url_safe
    end

    test "bytes: 24 keeps the setup token's 32 characters" do
      raw = OneTimeToken.raw(bytes: 24)
      assert byte_size(raw) == 32
      assert {:ok, <<_::192>>} = Base.url_decode64(raw, padding: false)
    end

    test "never repeats" do
      tokens = for _ <- 1..200, do: OneTimeToken.raw()
      assert length(Enum.uniq(tokens)) == 200
    end
  end

  describe "hash/1" do
    test "is byte-identical to Crypto.sha256_hex/1, so stored hashes stay valid" do
      raw = "eor_" <> String.duplicate("a", 43)
      assert OneTimeToken.hash(raw) == Engram.Crypto.sha256_hex(raw)

      assert OneTimeToken.hash(raw) ==
               :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)
    end
  end

  # One helper, not a copy per module (spec 2026-12-18 section 4.3): any
  # new `strong_rand_bytes |> url_encode64` minter in lib/ fails here.
  test "no module mints a URL-safe random secret by hand" do
    offenders =
      Path.wildcard("lib/**/*.ex")
      |> Enum.reject(&String.ends_with?(&1, "crypto/one_time_token.ex"))
      |> Enum.filter(fn file ->
        src = File.read!(file)

        Regex.match?(~r/strong_rand_bytes\([^)]*\)\s*\|>\s*Base\.url_encode64/, src) or
          Regex.match?(~r/Base\.url_encode64\(\s*:crypto\.strong_rand_bytes/, src) or
          Regex.match?(~r/:crypto\.strong_rand_bytes\(\)\s*\|>\s*Base\.url_encode64/, src)
      end)

    assert offenders == [], "mint through Engram.Crypto.OneTimeToken: #{inspect(offenders)}"
  end
end
