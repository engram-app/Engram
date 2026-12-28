defmodule Engram.AwsKms.ExAwsTest do
  use ExUnit.Case, async: false

  alias Engram.AwsKms.ExAws, as: KmsExAws
  alias Engram.Crypto
  alias Engram.Crypto.KeyProvider.AwsKms
  alias Engram.Test.PromExMetrics

  setup do
    bypass = Bypass.open()

    prev_ex_aws_kms =
      Application.get_env(:ex_aws, :kms)

    prev_ex_aws =
      [
        access_key_id: Application.get_env(:ex_aws, :access_key_id),
        secret_access_key: Application.get_env(:ex_aws, :secret_access_key),
        region: Application.get_env(:ex_aws, :region)
      ]

    Application.put_env(:ex_aws, :access_key_id, "AKIA_TEST")
    Application.put_env(:ex_aws, :secret_access_key, "secret_test")
    Application.put_env(:ex_aws, :region, "us-east-1")

    Application.put_env(
      :ex_aws,
      :kms,
      scheme: "http://",
      host: "localhost",
      port: bypass.port
    )

    Application.put_env(
      :engram,
      :aws_kms_key_id,
      "arn:aws:kms:us-east-1:000000000000:key/fixture-key-id"
    )

    on_exit(fn ->
      Application.put_env(:ex_aws, :kms, prev_ex_aws_kms)

      for {k, v} <- prev_ex_aws do
        if is_nil(v),
          do: Application.delete_env(:ex_aws, k),
          else: Application.put_env(:ex_aws, k, v)
      end
    end)

    {:ok, bypass: bypass}
  end

  test "encrypt/2 sends EncryptionContext + KeyId and returns ciphertext", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["KeyId"] ==
               "arn:aws:kms:us-east-1:000000000000:key/fixture-key-id"

      assert decoded["EncryptionContext"] == %{
               "user_id" => "42",
               "purpose" => "dek_wrap"
             }

      assert Base.decode64!(decoded["Plaintext"]) == <<1::256>>

      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "CiphertextBlob" => Base.encode64(<<0xDE, 0xAD, 0xBE, 0xEF>>),
          "KeyId" => decoded["KeyId"]
        })
      )
    end)

    assert {:ok, <<0xDE, 0xAD, 0xBE, 0xEF>>} =
             KmsExAws.encrypt(<<1::256>>, %{"user_id" => "42", "purpose" => "dek_wrap"})
  end

  test "decrypt/2 returns plaintext on 200", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["EncryptionContext"] == %{"user_id" => "9", "purpose" => "dek_wrap"}
      assert Base.decode64!(decoded["CiphertextBlob"]) == <<0xCA, 0xFE>>

      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{"Plaintext" => Base.encode64(<<2::256>>)})
      )
    end)

    assert {:ok, <<2::256>>} =
             KmsExAws.decrypt(<<0xCA, 0xFE>>, %{"user_id" => "9", "purpose" => "dek_wrap"})
  end

  test "a stalled call is dropped and tried again, not waited for", %{bypass: bypass} do
    calls = :counters.new(1, [])

    Bypass.expect(bypass, "POST", "/", fn conn ->
      :counters.add(calls, 1, 1)

      if :counters.get(calls, 1) == 1 do
        # The dropped connection kills this handler, which is no failure here.
        Bypass.pass(bypass)
        Process.sleep(6_000)
      end

      Plug.Conn.resp(conn, 200, Jason.encode!(%{"Plaintext" => Base.encode64(<<2::256>>)}))
    end)

    {us, result} = :timer.tc(fn -> KmsExAws.decrypt(<<0xCA, 0xFE>>, %{"user_id" => "9"}) end)

    assert result == {:ok, <<2::256>>}
    assert :counters.get(calls, 1) == 2
    assert us < 5_000_000
  end

  test "decrypt/2 maps AccessDeniedException to :access_denied", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/", fn conn ->
      Plug.Conn.resp(
        conn,
        400,
        Jason.encode!(%{
          "__type" => "AccessDeniedException",
          "message" => "User not authorized to perform kms:Decrypt"
        })
      )
    end)

    assert {:error, :access_denied} =
             KmsExAws.decrypt(<<0xCA, 0xFE>>, %{"user_id" => "9", "purpose" => "dek_wrap"})
  end

  test "decrypt/2 maps ThrottlingException to :throttled", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/", fn conn ->
      Plug.Conn.resp(
        conn,
        400,
        Jason.encode!(%{"__type" => "ThrottlingException", "message" => "Rate exceeded"})
      )
    end)

    assert {:error, :throttled} =
             KmsExAws.decrypt(<<0xCA, 0xFE>>, %{"user_id" => "9", "purpose" => "dek_wrap"})
  end

  test "decrypt/2 maps InvalidCiphertextException to :context_mismatch", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/", fn conn ->
      Plug.Conn.resp(
        conn,
        400,
        Jason.encode!(%{"__type" => "InvalidCiphertextException", "message" => ""})
      )
    end)

    assert {:error, :context_mismatch} =
             KmsExAws.decrypt(<<0xCA, 0xFE>>, %{"user_id" => "9", "purpose" => "dek_wrap"})
  end

  test "decrypt/2 maps NotFoundException to :key_not_found", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/", fn conn ->
      Plug.Conn.resp(
        conn,
        400,
        Jason.encode!(%{"__type" => "NotFoundException", "message" => "Key not found"})
      )
    end)

    assert {:error, :key_not_found} =
             KmsExAws.decrypt(<<0xCA, 0xFE>>, %{"user_id" => "9", "purpose" => "dek_wrap"})
  end

  describe "decrypt/2 on a response with no KMS error type" do
    for {status, expected} <- [
          {500, :network_error},
          {503, :network_error},
          {408, :network_error},
          {429, :throttled},
          {400, {:aws, "HTTP 400", ""}},
          {403, {:aws, "HTTP 403", ""}},
          {301, {:aws, "HTTP 301", ""}}
        ] do
      test "maps HTTP #{status} to #{inspect(expected)}", %{bypass: bypass} do
        Bypass.expect(bypass, "POST", "/", fn conn ->
          Plug.Conn.resp(conn, unquote(status), "<html>not from KMS</html>")
        end)

        assert KmsExAws.decrypt(<<0xCA, 0xFE>>, %{"user_id" => "9"}) ==
                 {:error, unquote(Macro.escape(expected))}
      end
    end
  end

  # From the wire to the one rule every caller asks. A 5xx keeps no error type:
  # ex_aws hands it over as a raw body.
  describe "a failed decrypt, as Crypto.transient_dek_error?/1 sees it" do
    for {status, type, transient?} <- [
          {400, "ThrottlingException", true},
          {500, "KMSInternalException", true},
          {500, "KeyUnavailableException", true},
          {503, "DependencyTimeoutException", true},
          {400, "AccessDeniedException", false},
          {400, "DisabledException", false},
          {400, "KMSInvalidStateException", false},
          {400, "NotFoundException", false},
          {400, "InvalidCiphertextException", false},
          {400, "IncorrectKeyException", false},
          {400, "SomethingNewException", false}
        ] do
      test "#{type} is #{if transient?, do: "temporary", else: "permanent"}", %{bypass: bypass} do
        Bypass.expect(bypass, "POST", "/", fn conn ->
          body = Jason.encode!(%{"__type" => unquote(type), "message" => "m"})
          Plug.Conn.resp(conn, unquote(status), body)
        end)

        assert unwrap_transient?() == unquote(transient?)
      end
    end

    test "a refused connection is temporary", %{bypass: bypass} do
      Bypass.down(bypass)
      assert unwrap_transient?()
    end

    test "a call that never answers is temporary", %{bypass: bypass} do
      Bypass.expect(bypass, "POST", "/", fn conn ->
        # The dropped connection kills this handler, which is no failure here.
        Bypass.pass(bypass)
        Process.sleep(4_000)
        Plug.Conn.resp(conn, 200, "{}")
      end)

      assert unwrap_transient?()
    end
  end

  test "describe_key/0 returns :ok on 200", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/", fn conn ->
      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "KeyMetadata" => %{
            "KeyId" => "fixture-key-id",
            "Enabled" => true
          }
        })
      )
    end)

    assert :ok = KmsExAws.describe_key()
  end

  test "re_encrypt/3 returns rewrapped ciphertext", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["SourceEncryptionContext"] == %{
               "user_id" => "5",
               "purpose" => "dek_wrap"
             }

      assert decoded["DestinationEncryptionContext"] == %{
               "user_id" => "5",
               "purpose" => "dek_wrap"
             }

      assert decoded["DestinationKeyId"] ==
               "arn:aws:kms:us-east-1:000000000000:key/fixture-key-id"

      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "CiphertextBlob" => Base.encode64(<<0xBB, 0xCC>>),
          "KeyId" => decoded["DestinationKeyId"],
          "SourceKeyId" => decoded["DestinationKeyId"]
        })
      )
    end)

    ctx = %{"user_id" => "5", "purpose" => "dek_wrap"}
    assert {:ok, <<0xBB, 0xCC>>} = KmsExAws.re_encrypt(<<0xAA>>, ctx, ctx)
  end

  describe "telemetry" do
    test "emits :request event with duration_us, op, status on successful encrypt", %{
      bypass: bypass
    } do
      Bypass.expect_once(bypass, "POST", "/", fn conn ->
        Plug.Conn.resp(conn, 200, ~s({"CiphertextBlob":"#{Base.encode64("ct")}"}))
      end)

      :telemetry.attach(
        "kms-req-ok",
        [:engram, :crypto, :kms, :request],
        fn _name, meas, meta, _ -> send(self(), {:tel_req, meas, meta}) end,
        nil
      )

      try do
        assert {:ok, "ct"} =
                 KmsExAws.encrypt("pt", %{"user_id" => "1", "purpose" => "dek_wrap"})

        assert_received {:tel_req, %{duration_us: dur}, %{op: :encrypt, status: :ok}}
        assert is_integer(dur) and dur >= 0
      after
        :telemetry.detach("kms-req-ok")
      end
    end

    test "emits :failure event with error_class on AccessDenied", %{bypass: bypass} do
      Bypass.expect(bypass, "POST", "/", fn conn ->
        Plug.Conn.resp(
          conn,
          400,
          ~s({"__type":"AccessDeniedException","message":"nope"})
        )
      end)

      :telemetry.attach_many(
        "kms-failure",
        [
          [:engram, :crypto, :kms, :request],
          [:engram, :crypto, :kms, :failure]
        ],
        fn name, _meas, meta, _ -> send(self(), {name, meta}) end,
        nil
      )

      try do
        assert {:error, :access_denied} =
                 KmsExAws.encrypt("pt", %{"user_id" => "1", "purpose" => "dek_wrap"})

        assert_received {[:engram, :crypto, :kms, :request],
                         %{op: :encrypt, status: :error, error_class: :access_denied}}

        assert_received {[:engram, :crypto, :kms, :failure],
                         %{op: :encrypt, error_class: :access_denied}}
      after
        :telemetry.detach("kms-failure")
      end
    end

    test "classifies a transport failure as :network_error", %{bypass: bypass} do
      # Regression guard for the hackney to Req swap: transport failures now
      # arrive as exception structs (for example %Mint.TransportError{}) rather
      # than hackney's bare :timeout / {:socket_error, _} atoms. Closing the
      # server forces a connection error through the real Req adapter.
      Bypass.down(bypass)

      prev_retries = Application.get_env(:ex_aws, :retries)
      Application.put_env(:ex_aws, :retries, max_attempts: 1)

      on_exit(fn ->
        if prev_retries,
          do: Application.put_env(:ex_aws, :retries, prev_retries),
          else: Application.delete_env(:ex_aws, :retries)
      end)

      :telemetry.attach_many(
        "kms-network-failure",
        [
          [:engram, :crypto, :kms, :request],
          [:engram, :crypto, :kms, :failure]
        ],
        fn name, _meas, meta, _ -> send(self(), {name, meta}) end,
        nil
      )

      try do
        assert {:error, :network_error} =
                 KmsExAws.encrypt("pt", %{"user_id" => "1", "purpose" => "dek_wrap"})

        assert_received {[:engram, :crypto, :kms, :request],
                         %{op: :encrypt, status: :error, error_class: :network_error}}

        assert_received {[:engram, :crypto, :kms, :failure],
                         %{op: :encrypt, error_class: :network_error}}
      after
        :telemetry.detach("kms-network-failure")
      end
    end

    test "emits :request and :failure with error_class :exception when the inner call raises" do
      prev_key_id = Application.get_env(:engram, :aws_kms_key_id)
      Application.delete_env(:engram, :aws_kms_key_id)

      :telemetry.attach_many(
        "kms-exception",
        [
          [:engram, :crypto, :kms, :request],
          [:engram, :crypto, :kms, :failure]
        ],
        fn name, _meas, meta, _ -> send(self(), {name, meta}) end,
        nil
      )

      try do
        assert_raise ArgumentError, fn ->
          KmsExAws.encrypt("pt", %{"user_id" => "1", "purpose" => "dek_wrap"})
        end

        assert_received {[:engram, :crypto, :kms, :request],
                         %{op: :encrypt, status: :error, error_class: :exception}}

        assert_received {[:engram, :crypto, :kms, :failure],
                         %{op: :encrypt, error_class: :exception}}
      after
        :telemetry.detach("kms-exception")
        if prev_key_id, do: Application.put_env(:engram, :aws_kms_key_id, prev_key_id)
      end
    end

    # The billing counter must see every attempt AWS receives: ExAws retries
    # 5xx inside one KmsExAws call, and each retry is a billed request.
    test "kms_requests_total counts each server-error retry as a request", %{bypass: bypass} do
      {:ok, hits} = Agent.start_link(fn -> 0 end)

      Bypass.expect(bypass, "POST", "/", fn conn ->
        n = Agent.get_and_update(hits, &{&1 + 1, &1 + 1})

        if n < 3,
          do: Plug.Conn.resp(conn, 500, ~s({"__type":"KMSInternalException"})),
          else: Plug.Conn.resp(conn, 200, ~s({"KeyMetadata":{}}))
      end)

      attach_kms_requests_counter()

      # Two 500s, then a 200: one call, three billed requests.
      assert :ok = KmsExAws.describe_key()

      for _ <- 1..2 do
        assert_received {:counted, %{operation: "TrentService.DescribeKey", result: :error}}
      end

      assert_received {:counted, %{operation: "TrentService.DescribeKey", result: :ok}}
      refute_received {:counted, _}
    end

    # A refused connection never reaches AWS, so nothing is billed, even
    # though ExAws retries it and emits a :stop per attempt.
    test "kms_requests_total ignores attempts that never got an HTTP response", %{
      bypass: bypass
    } do
      Bypass.down(bypass)
      attach_kms_requests_counter()

      assert {:error, :network_error} = KmsExAws.describe_key()
      refute_received {:counted, _}
    end
  end

  defp unwrap_transient? do
    prev = Application.get_env(:engram, :aws_kms_client)
    Application.put_env(:engram, :aws_kms_client, KmsExAws)
    on_exit(fn -> Application.put_env(:engram, :aws_kms_client, prev) end)

    {:error, reason} = AwsKms.unwrap_dek(<<0xAA, 0x01, 0xCA, 0xFE>>, %{user_id: 9})
    Crypto.transient_dek_error?(reason)
  end

  # Mirrors what PromEx does with the metric: keep filter, then tag values.
  defp attach_kms_requests_counter do
    metric =
      PromExMetrics.of(Engram.PromEx.Crypto)
      |> List.wrap()
      |> Enum.flat_map(& &1.metrics)
      |> Enum.find(&(&1.name == [:engram, :prom_ex, :crypto, :kms, :requests, :total]))

    test_pid = self()
    handler = "kms-requests-#{inspect(make_ref())}"

    :telemetry.attach(
      handler,
      metric.event_name,
      fn _event, _meas, meta, _ ->
        if metric.keep.(meta), do: send(test_pid, {:counted, Map.take(meta, metric.tags)})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end
end
