defmodule Engram.Aws.Credentials do
  @moduledoc """
  Which credentials ex_aws signs a service's calls with, without asking AWS.

  ex_aws resolves `access_key_id` per service in this order: the service
  scope (`config :ex_aws, :kms`), then top-level `:ex_aws` (set from
  `STORAGE_ACCESS_KEY_ID` in `config/runtime.exs`), then its default chain,
  whose first link is the `AWS_ACCESS_KEY_ID` env var and whose last is the
  ECS task role (`AWS_CONTAINER_CREDENTIALS_RELATIVE_URI`). So any static key
  at any of those levels wins over the task role, and removing a static key
  from the task is what moves a service onto the task role.

  `source/2` mirrors that order so boot can validate it and log it: the
  `aws_credentials s3=... kms=...` line is the prod signal that a deploy
  really runs on the task role (engram-infra#65).
  """

  alias Engram.Logger.Metadata

  require Logger

  @type source :: :static | :task_role | :none

  # ex_aws reads the ECS task role from the relative URI (ExAws.InstanceMeta)
  # and the full URI only through EKS Pod Identity, which also needs the token
  # file (ExAws.PodIdentity.available?/0). A full URI alone falls through to
  # EC2 IMDS, so it is not a task role.
  @ecs_env "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI"
  @pod_identity_envs ~w(AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE)

  @doc """
  The ex_aws default credential chain, minus Pod Identity when it is not
  configured, and minus the `AWS_*` env vars when they are set but hold no
  key. ex_aws takes the first link that is not nil, so an empty string wins
  over the task role and signs with an empty key; a secret set without a key
  id replaces the role's own secret. ex_aws caches nothing for an unconfigured `:pod_identity`
  link, so each lookup through it is a `GenServer.call` into
  `ExAws.Config.AuthCache` (two per AWS request), serialized node-wide and
  queued behind that process's task-role refresh HTTP call. A static key
  set later in `config/runtime.exs` still replaces this.
  """
  @spec ex_aws_chain((String.t() -> String.t() | nil)) :: keyword()
  def ex_aws_chain(getenv) do
    roles = if pod_identity?(getenv), do: [:pod_identity, :instance_role], else: [:instance_role]

    if keyless_env?(getenv) do
      [access_key_id: roles, secret_access_key: roles]
    else
      [
        access_key_id: [{:system, "AWS_ACCESS_KEY_ID"} | roles],
        secret_access_key: [{:system, "AWS_SECRET_ACCESS_KEY"} | roles]
      ]
    end
  end

  @doc "True when env var `name` holds a key: set and not empty."
  @spec env_key?(String.t(), (String.t() -> String.t() | nil)) :: boolean()
  def env_key?(name, getenv \\ &System.get_env/1), do: present?(getenv.(name))

  @doc "Credential source ex_aws uses for `service` (`:s3`, `:kms`)."
  @spec source(atom(), (String.t() -> String.t() | nil)) :: source()
  def source(service, getenv \\ &System.get_env/1) do
    cond do
      static?(service, :access_key_id, "AWS_ACCESS_KEY_ID", getenv) -> :static
      present?(getenv.(@ecs_env)) or pod_identity?(getenv) -> :task_role
      true -> :none
    end
  end

  @doc "True when a static secret key is configured for `service` at any level."
  @spec static_secret?(atom(), (String.t() -> String.t() | nil)) :: boolean()
  def static_secret?(service, getenv \\ &System.get_env/1),
    do: static?(service, :secret_access_key, "AWS_SECRET_ACCESS_KEY", getenv)

  @doc "Logs one boot line naming the source of each service in use."
  @spec log_status([atom()]) :: :ok
  def log_status(services) do
    {message, metadata} = status_entry(services)
    Logger.info(message, metadata)
  end

  @doc false
  # The `:boot` category is what ships an :info line to Loki.
  def status_entry(services, getenv \\ &System.get_env/1) do
    pairs = Enum.map_join(services, " ", &"#{&1}=#{source(&1, getenv)}")
    {"aws_credentials " <> pairs, Metadata.with_category(:info, :boot, [])}
  end

  defp static?(service, key, env, getenv) do
    scoped = Application.get_env(:ex_aws, service, [])

    present?(scoped[key]) or present?(Application.get_env(:ex_aws, key)) or
      present?(getenv.(env))
  end

  defp keyless_env?(getenv) do
    not env_key?("AWS_ACCESS_KEY_ID", getenv) and
      Enum.any?(~w(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY), &(getenv.(&1) != nil))
  end

  defp pod_identity?(getenv), do: Enum.all?(@pod_identity_envs, &present?(getenv.(&1)))

  defp present?(v), do: is_binary(v) and v != ""
end
