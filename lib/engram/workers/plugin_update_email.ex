defmodule Engram.Workers.PluginUpdateEmail do
  @moduledoc """
  Tells a user one of their devices runs a plugin too old to sync
  (`Engram.PluginRefusals`, which decides who is due and how often). Sends
  nothing if the flag went off, the floor moved or the account is gone since,
  and gives the claim back.
  """

  use Oban.Worker, queue: :events, max_attempts: 10

  alias Engram.Accounts
  alias Engram.Accounts.User
  alias Engram.Mailer
  alias Engram.PluginRefusals
  alias Engram.PluginVersion

  @doc "Queues the email. Call it inside the transaction that claims the row."
  @spec enqueue!(Ecto.UUID.t(), String.t()) :: Oban.Job.t()
  def enqueue!(user_id, floor), do: Oban.insert!(new(%{user_id: user_id, floor: floor}))

  # One send: the pacer's wait plus the HTTP retries.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id, "floor" => floor}} = job) do
    with true <- PluginRefusals.sending?(),
         %{min: ^floor, show: version} <- PluginVersion.effective_minimum(),
         %User{deleted_at: nil, email: email} = user when is_binary(email) <-
           Accounts.get_user_uncached(user_id) do
      user
      |> Mailer.send_plugin_update(version, idempotency_key: "plugin-update-#{user_id}-#{floor}")
      |> Mailer.job_result(job)
    else
      _ -> PluginRefusals.release(user_id, floor)
    end
  end
end
