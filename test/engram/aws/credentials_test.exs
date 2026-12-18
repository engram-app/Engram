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

    test "the full-URI container endpoint also counts as a task role" do
      full = %{"AWS_CONTAINER_CREDENTIALS_FULL_URI" => "http://127.0.0.1/creds"}
      assert Credentials.source(:s3, env(full)) == :task_role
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
