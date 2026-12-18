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

  # Set by ECS (relative) or a container credential provider (full URI).
  @container_envs ~w(AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI)

  @doc "Credential source ex_aws uses for `service` (`:s3`, `:kms`)."
  @spec source(atom(), (String.t() -> String.t() | nil)) :: source()
  def source(service, getenv \\ &System.get_env/1) do
    cond do
      static?(service, :access_key_id, "AWS_ACCESS_KEY_ID", getenv) -> :static
      Enum.any?(@container_envs, &present?(getenv.(&1))) -> :task_role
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

  defp present?(v), do: is_binary(v) and v != ""
end
