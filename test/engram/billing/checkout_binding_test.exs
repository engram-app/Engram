defmodule Engram.Billing.CheckoutBindingTest do
  # Mutates the :secret_key_base_previous app env, so not async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Engram.Billing.CheckoutBinding

  @salt "paddle_checkout"
  @previous String.duplicate("p", 64)
  @user_id "6f1c1f0e-5b6a-4f7e-9d3c-2a1b0c9d8e7f"

  setup do
    original = Application.get_env(:engram, :secret_key_base_previous)
    # config/test.exs sets the logger to :warning; the key line is info.
    level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      Application.put_env(:engram, :secret_key_base_previous, original)
      Logger.configure(level: level)
    end)

    Application.delete_env(:engram, :secret_key_base_previous)
    :ok
  end

  defp data(sig), do: %{"user_id" => @user_id, "sig" => sig}
  defp sign(secret, opts \\ []), do: Phoenix.Token.sign(secret, @salt, @user_id, opts)
  defp days_ago(n), do: System.system_time(:second) - n * 24 * 60 * 60

  test "accepts a token from custom_data/1 and logs the current key" do
    %{sig: sig} = CheckoutBinding.custom_data(@user_id)

    log =
      capture_log([level: :info], fn ->
        assert {:ok, @user_id} = CheckoutBinding.verify(data(sig))
      end)

    assert log =~ "key=current"
  end

  test "accepts a token signed with the previous key when it is configured" do
    Application.put_env(:engram, :secret_key_base_previous, @previous)

    log =
      capture_log([level: :info], fn ->
        assert {:ok, @user_id} = CheckoutBinding.verify(data(sign(@previous)))
      end)

    assert log =~ "key=previous"
    refute log =~ @previous
  end

  test "rejects a token signed with the previous key when none is configured" do
    assert :unverified = CheckoutBinding.verify(data(sign(@previous)))
  end

  test "rejects a tampered previous-key token" do
    Application.put_env(:engram, :secret_key_base_previous, @previous)
    sig = sign(@previous)
    # The signature's first character: its last one has spare bits, so a swap
    # there can decode to the same, still valid signature.
    [header, payload, <<first, rest::binary>>] = String.split(sig, ".")
    swapped = if first == ?A, do: "B", else: "A"
    tampered = Enum.join([header, payload, swapped <> rest], ".")

    assert :unverified = CheckoutBinding.verify(data(tampered))
  end

  test "rejects a previous-key token minted for another user" do
    Application.put_env(:engram, :secret_key_base_previous, @previous)
    sig = Phoenix.Token.sign(@previous, @salt, Ecto.UUID.generate())

    assert :unverified = CheckoutBinding.verify(data(sig))
  end

  test "rejects an expired previous-key token, same max age as the current key" do
    Application.put_env(:engram, :secret_key_base_previous, @previous)

    assert {:ok, @user_id} =
             CheckoutBinding.verify(data(sign(@previous, signed_at: days_ago(29))))

    assert :unverified = CheckoutBinding.verify(data(sign(@previous, signed_at: days_ago(31))))
  end

  test "rejects an expired current-key token even with a previous key set" do
    Application.put_env(:engram, :secret_key_base_previous, @previous)
    current = Application.fetch_env!(:engram, EngramWeb.Endpoint)[:secret_key_base]
    sig = sign(current, signed_at: days_ago(31))

    assert :unverified = CheckoutBinding.verify(data(sig))
  end

  test "an empty previous key is treated as unset" do
    Application.put_env(:engram, :secret_key_base_previous, "")

    assert :unverified = CheckoutBinding.verify(data(sign(@previous)))
  end
end
