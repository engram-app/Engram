defmodule Engram.Workers.CleanupDeviceAuthWorker do
  @moduledoc """
  Hourly cleanup of expired auth state, both the legacy device
  flow (`Engram.Auth.DeviceFlow`) and the OAuth 2.1 server (`Engram.OAuth`),
  and of the IPs OAuth clients registered from, 30 days on
  (`Engram.OAuth.clear_old_client_ips/0`; the registration itself stays).
  """
  # `unique` dedups a double insert within one tick; runs cannot overlap (5-min
  # timeout, hourly cron). A failing DELETE waits for the next tick rather
  # than retrying 20 times.
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Auth.DeviceFlow
  alias Engram.OAuth

  require Logger

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    {device, _} = DeviceFlow.cleanup_expired()
    {oauth, _} = OAuth.cleanup_expired()
    ips = OAuth.clear_old_client_ips()

    Logger.info(
      "cleanup_device_auth device_rows=#{device} oauth_rows=#{oauth} client_ips_cleared=#{ips}"
    )

    :ok
  end
end
