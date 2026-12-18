defmodule Engram.Aws.CredentialsTest do
  # Mutates :ex_aws app env, so not async.
  use ExUnit.Case, async: false

  alias Engram.Aws.Credentials

  @keys [:access_key_id, :secret_access_key]

  setup do
    prev_common = Map.new(@keys, &{&1, Application.get_env(:ex_aws, &1)})
    prev_kms = Application.get_env(:ex_aws, :kms)
    prev_s3 = Application.get_env(:ex_aws, :s3)

    on_exit(fn ->
      Enum.each(prev_common, fn
        {k, nil} -> Application.delete_env(:ex_aws, k)
        {k, v} -> Application.put_env(:ex_aws, k, v)
      end)

      restore(:kms, prev_kms)
      restore(:s3, prev_s3)
    end)

    Enum.each(@keys, &Application.delete_env(:ex_aws, &1))
    Application.put_env(:ex_aws, :kms, region: "us-east-1")
    Application.put_env(:ex_aws, :s3, [])
    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:ex_aws, key)
  defp restore(key, v), do: Application.put_env(:ex_aws, key, v)

  defp env(map), do: &Map.get(map, &1)

  @ecs %{"AWS_CONTAINER_CREDENTIALS_RELATIVE_URI" => "/v2/credentials/x"}

  describe "source/2" do
    test "ECS task role when no static key is set anywhere" do
      assert Credentials.source(:kms, env(@ecs)) == :task_role
      assert Credentials.source(:s3, env(@ecs)) == :task_role
    end

    test "the full-URI endpoint counts only with its token file (ex_aws Pod Identity)" do
      full = %{"AWS_CONTAINER_CREDENTIALS_FULL_URI" => "http://127.0.0.1/creds"}
      # ex_aws reads FULL_URI only through Pod Identity, which also needs the
      # token file; without it ex_aws falls through to EC2 IMDS, not a role.
      assert Credentials.source(:s3, env(full)) == :none

      pod = Map.put(full, "AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE", "/var/run/token")
      assert Credentials.source(:s3, env(pod)) == :task_role
    end

    test "a static key in the process env wins over the task role (ex_aws default chain)" do
      e = Map.merge(@ecs, %{"AWS_ACCESS_KEY_ID" => "AKIA", "AWS_SECRET_ACCESS_KEY" => "s"})
      assert Credentials.source(:kms, env(e)) == :static
    end

    test "top-level :ex_aws keys (STORAGE_ACCESS_KEY_ID) win over the task role" do
      Application.put_env(:ex_aws, :access_key_id, "AKIA")
      Application.put_env(:ex_aws, :secret_access_key, "s")
      assert Credentials.source(:s3, env(@ecs)) == :static
    end

    test "service-scoped keys win over the task role" do
      Application.put_env(:ex_aws, :kms, region: "us-east-1", access_key_id: "AKIA")
      assert Credentials.source(:kms, env(@ecs)) == :static
    end

    test "none when there is neither a key nor a container endpoint" do
      assert Credentials.source(:kms, env(%{})) == :none
    end

    test "empty strings are not keys" do
      e = Map.merge(@ecs, %{"AWS_ACCESS_KEY_ID" => ""})
      assert Credentials.source(:kms, env(e)) == :task_role
    end
  end

  describe "ex_aws_chain/1" do
    # With Pod Identity unconfigured, ex_aws's :pod_identity link caches
    # nothing, so it is a GenServer.call into ExAws.Config.AuthCache on every
    # credential lookup (two per AWS request), queued behind that process's
    # task-role refresh HTTP call.
    test "drops Pod Identity from the chain when it is not configured" do
      chain = Credentials.ex_aws_chain(env(@ecs))
      assert chain[:access_key_id] == [{:system, "AWS_ACCESS_KEY_ID"}, :instance_role]
      assert chain[:secret_access_key] == [{:system, "AWS_SECRET_ACCESS_KEY"}, :instance_role]
    end

    test "keeps Pod Identity, ahead of the task role, when it is configured" do
      pod = %{
        "AWS_CONTAINER_CREDENTIALS_FULL_URI" => "http://169.254.170.23/v1/credentials",
        "AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE" => "/var/run/token"
      }

      assert Credentials.ex_aws_chain(env(pod))[:access_key_id] ==
               [{:system, "AWS_ACCESS_KEY_ID"}, :pod_identity, :instance_role]
    end

    test "runtime.exs installs the chain before any static key can override it" do
      src = File.read!(Path.expand("../../../config/runtime.exs", __DIR__))
      {chain_at, _} = :binary.match(src, "Engram.Aws.Credentials.ex_aws_chain(")
      {static_at, _} = :binary.match(src, ~s|System.fetch_env!("STORAGE_ACCESS_KEY_ID")|)
      assert chain_at < static_at
    end
  end

  describe "static_secret?/2" do
    test "finds the secret at any level ex_aws reads" do
      refute Credentials.static_secret?(:kms, env(%{}))
      assert Credentials.static_secret?(:kms, env(%{"AWS_SECRET_ACCESS_KEY" => "s"}))
      Application.put_env(:ex_aws, :secret_access_key, "s")
      assert Credentials.static_secret?(:kms, env(%{}))
    end
  end

  test "the boot line names each source and ships to Loki" do
    {message, metadata} = Credentials.status_entry([:s3, :kms], env(@ecs))
    assert message == "aws_credentials s3=task_role kms=task_role"
    assert Engram.Logger.Category.loki_ship?(:info, Keyword.fetch!(metadata, :category))
  end

  # A presigned URL dies with the credentials that signed it. ex_aws reuses
  # cached task-role credentials until `auth_refresh_lead_time` before they
  # expire, so the lead time must outlive every presigned URL we hand out.
  test "ex_aws refreshes task-role credentials before any presigned URL could outlive them" do
    lead_ms = Application.get_env(:ex_aws, :auth_refresh_lead_time, 300_000)
    margin_ms = 5 * 60 * 1000
    assert lead_ms >= Engram.Attachments.Direct.url_ttl_seconds() * 1000 + margin_ms
  end
end
