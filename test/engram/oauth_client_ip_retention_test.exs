defmodule Engram.OAuthClientIpRetentionTest do
  @moduledoc """
  The IP a client registered from (`oauth_clients.first_ip`) is cleared 30
  days after registration by the hourly `CleanupDeviceAuthWorker`. The
  registration itself is never deleted or changed: every connection an
  assistant holds depends on it.
  """
  use Engram.DataCase, async: true
  use Oban.Testing, repo: Engram.Repo

  alias Engram.OAuth
  alias Engram.OAuth.Client
  alias Engram.QueryPlan
  alias Engram.QueryRecorder
  alias Engram.Workers.CleanupDeviceAuthWorker

  defp registered(days_ago) do
    at = DateTime.add(DateTime.utc_now(), -days_ago, :day)

    insert(:oauth_client,
      first_ip: "203.0.113.7",
      first_user_agent: "App/1.0",
      inserted_at: at,
      updated_at: at
    )
  end

  defp reload(client), do: Repo.get!(Client, client.client_id)

  test "clears the IP after 30 days and changes nothing else on the registration" do
    old = registered(31)
    recent = registered(29)
    before = reload(old)

    assert :ok = perform_job(CleanupDeviceAuthWorker, %{})

    assert before.first_ip == "203.0.113.7"
    assert reload(old) == %{before | first_ip: nil}
    assert reload(recent).first_ip == "203.0.113.7"
  end

  test "a client whose IP was cleared can still start an authorization" do
    client = registered(31)

    request = %{
      "client_id" => client.client_id,
      "redirect_uri" => hd(client.redirect_uris),
      "response_type" => "code",
      "scope" => client.scope,
      "code_challenge" => String.duplicate("a", 43),
      "code_challenge_method" => "S256"
    }

    assert elem(OAuth.validate_authorization_request(request), 0) == :ok
    assert OAuth.clear_old_client_ips() == 1
    assert elem(OAuth.validate_authorization_request(request), 0) == :ok
  end

  test "a second run clears nothing" do
    registered(31)
    assert OAuth.clear_old_client_ips() == 1
    assert OAuth.clear_old_client_ips() == 0
  end

  # The backlog (every client ever registered) is read through the partial
  # index, oldest first, one bounded batch a statement.
  test "each batch is an ordered read of the partial index" do
    registered(31)
    {_, queries} = QueryRecorder.record(fn -> OAuth.clear_old_client_ips() end)
    me = self()

    # `pid`: other async tests run the same cleanup, and the recorder sees them.
    [sql] =
      for %{sql: "UPDATE" <> _ = sql, pid: ^me} <- queries, sql =~ "oauth_clients", do: sql

    refute sql =~ ~r/LIMIT \$\d/i, sql
    plan = QueryPlan.generic_plan(sql, analyze: ["oauth_clients"], fresh: true)
    assert plan =~ "oauth_clients_first_ip_inserted_at", plan
    refute plan =~ "Seq Scan", plan
    refute plan =~ "Sort", plan
  end
end
