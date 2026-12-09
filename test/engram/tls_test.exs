defmodule Engram.TLSTest do
  # Proves the BUILD does post-quantum TLS by default: OTP 29 ssl plus a crypto
  # linked against OpenSSL 3.5+. Fails on the old bookworm/OTP 27 toolchain.
  use ExUnit.Case, async: true

  test "linked OpenSSL supports ML-KEM-768" do
    assert Engram.TLS.pq_available?(), "crypto lacks mlkem768: #{inspect(:crypto.info_lib())}"
  end

  test "pre-OTP-28 crypto (no :kems key) reports unavailable instead of crashing" do
    refute Engram.TLS.pq_available?(hashs: [:sha256], ciphers: [], public_keys: [])
    refute Engram.TLS.pq_available?(kems: [])
    assert Engram.TLS.pq_available?(kems: [:mlkem768])
  end

  test "the boot status line carries a category that ships it to Loki" do
    {message, metadata} = Engram.TLS.status_entry()
    assert message =~ ~r/^tls_pq available=(true|false) first_group=/
    assert Engram.Logger.Category.loki_ship?(:info, Keyword.fetch!(metadata, :category))
  end

  test "x25519mlkem768 is the first default TLS 1.3 group" do
    assert [:x25519mlkem768 | _] = :ssl.groups(:default)
  end

  test "a client with DEFAULT options completes a handshake with a PQ-only server" do
    cert = [key: {:namedCurve, :secp256r1}, digest: :sha256]

    %{server_config: server} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: cert, intermediates: [], peer: cert},
        client_chain: %{root: cert, intermediates: [], peer: cert}
      })

    # The server accepts ONLY the hybrid group, so a completed handshake means
    # x25519mlkem768 was negotiated.
    {:ok, listen} =
      :ssl.listen(0, [versions: [:"tlsv1.3"], supported_groups: [:x25519mlkem768]] ++ server)

    on_exit(fn -> :ssl.close(listen) end)
    {:ok, {_, port}} = :ssl.sockname(listen)

    server_task =
      Task.async(fn ->
        {:ok, socket} = :ssl.transport_accept(listen, 5_000)
        :ssl.handshake(socket, 5_000)
      end)

    client_opts = [versions: [:"tlsv1.3"], verify: :verify_none]
    assert {:ok, client} = :ssl.connect(~c"localhost", port, client_opts, 5_000)
    assert {:ok, _} = Task.await(server_task)
    :ssl.close(client)
  end
end
