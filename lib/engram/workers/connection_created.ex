defmodule Engram.Workers.ConnectionCreated do
  @moduledoc """
  Oban worker: what a successful OAuth code exchange announces, run off the
  exchange path (`Engram.OAuth` enqueues it) so a failure here can never fail
  a token response.

  For a user's FIRST connection of a client (none of theirs active in the
  last 30 days, see `Engram.OAuth.prior_connection?/3`) it:

    * broadcasts `connection_created` on `user:{id}`, which an open vault tab
      shows as "{client} is connected" (first run only, so a retried or
      snoozed email does not repeat it);
    * for an MCP client, sends the "you're connected" email with the vault
      link (`Engram.Mailer.send_connected/4`), its result mapped by
      `Engram.Mailer.job_result/2`: a failed send is retried, a 429 snoozes,
      a suppressed address is not retried.

  The dedupe is `OAuth.prior_connection?/3`, a query over the token table:
  re-authorizing a client the user already has sends nothing. The unique
  window below only collapses a burst of exchanges; the Pruner deletes
  completed jobs after a day, so it cannot be the 30-day dedupe
  (ObanRetentionTest).
  Self-host sends nothing via the NoOp mail provider.
  """

  use Oban.Worker,
    queue: :events,
    max_attempts: 3,
    # The same look-back as `OAuth.prior_connection?/3`, which is the real
    # dedupe. Effective only as long as the Pruner keeps completed jobs.
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Accounts.User
  alias Engram.Mailer
  alias Engram.OAuth
  alias Engram.OAuth.Client
  alias Engram.Repo
  alias Engram.Workers.NewAccessEmail

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)

  @doc "Queues the announce for connection `connection_id` (the token family id)."
  def enqueue(user_id, client_id, connection_id) do
    %{user_id: user_id, client_id: client_id, connection_id: connection_id}
    |> new()
    |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    %{"user_id" => user_id, "client_id" => client_id, "connection_id" => connection_id} = args

    with %User{} = user <- Repo.get(User, user_id),
         %Client{} = client <- Repo.get(Client, client_id),
         false <- OAuth.prior_connection?(user_id, client_id, connection_id) do
      if first_run?(job), do: broadcast(user_id, client)
      if client.kind == "mcp", do: email(user, client, job), else: :ok
    else
      _ -> :ok
    end
  end

  defp broadcast(user_id, client) do
    _ =
      EngramWeb.Endpoint.broadcast("user:#{user_id}", "connection_created", %{
        client_name: client.client_name,
        kind: client.kind
      })

    :ok
  end

  # Oban 2.24 snooze decrements `attempt`, so the run after a 429 snooze is
  # attempt 1 again; `meta["snoozed"]` marks it as a rerun.
  defp first_run?(%Oban.Job{attempt: 1, meta: meta}), do: not is_map_key(meta || %{}, "snoozed")
  defp first_run?(_job), do: false

  defp email(user, client, job) do
    # The time is new with the other access emails (#855), behind their flag.
    opts = if NewAccessEmail.sending?(), do: [at: NewAccessEmail.at(job)], else: []

    user
    |> Mailer.send_connected(client.client_name, app_url(), opts)
    |> Mailer.job_result(job)
  end

  # The SPA host (app.engram.page in SaaS), not this endpoint's api/mcp host.
  defp app_url, do: EngramWeb.FrontendUrl.url("/")
end
