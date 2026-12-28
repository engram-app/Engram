defmodule Engram.Accounts.DeletedIdentitiesRaceTest do
  @moduledoc """
  The delete webhook against a request in flight, with two real sessions (the
  sandbox gives every process one shared transaction, which hides the race).
  Everything is committed through `unboxed_run` and removed afterwards.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Accounts
  alias Engram.Accounts.DeletedIdentities
  alias Engram.Auth.Clerk.Webhook
  alias Engram.Repo

  setup do
    clerk_id = "clerk_race_#{System.unique_integer([:positive])}"
    email = "#{clerk_id}@example.com"

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!("DELETE FROM deleted_clerk_ids WHERE id_hash = $1", [
          DeletedIdentities.hash(clerk_id)
        ])

        Repo.query!("DELETE FROM users WHERE external_id = $1", [clerk_id])
      end)
    end)

    %{clerk_id: clerk_id, email: email}
  end

  defp session(fun), do: Task.async(fn -> Sandbox.unboxed_run(Repo, fun) end)

  test "a sign-in waits for the delete in progress, then is refused", ctx do
    test_pid = self()

    delete =
      session(fn ->
        Repo.transaction(fn ->
          DeletedIdentities.record!(ctx.clerk_id)
          send(test_pid, :recorded)
          receive do: (:commit -> :ok)
        end)
      end)

    assert_receive :recorded, 5_000

    sign_in =
      session(fn ->
        Accounts.find_or_create_by_external_id(ctx.clerk_id, %{email: ctx.email})
      end)

    # Uncommitted, so the sign-in cannot see the record: only the lock holds it.
    assert Task.yield(sign_in, 300) == nil
    send(delete.pid, :commit)
    assert {:error, :account_deleted} = Task.await(sign_in)
    assert {:ok, :ok} = Task.await(delete)
  end

  test "the webhook waits for a sign-in in progress, then removes its row", ctx do
    test_pid = self()

    prev = for key <- [:storage, :clerk_api], do: {key, Application.get_env(:engram, key)}
    Engram.Storage.InMemory.ensure_table()
    Application.put_env(:engram, :storage, Engram.Storage.InMemory)
    Application.put_env(:engram, :clerk_api, Engram.Auth.Clerk.ApiMock)

    on_exit(fn ->
      for {key, value} <- prev do
        if is_nil(value),
          do: Application.delete_env(:engram, key),
          else: Application.put_env(:engram, key, value)
      end

      Sandbox.unboxed_run(Repo, fn -> Repo.query!("DELETE FROM oban_jobs") end)
    end)

    sign_in =
      session(fn ->
        DeletedIdentities.unless_deleted(ctx.clerk_id, fn ->
          send(test_pid, :creating)
          receive do: (:commit -> :ok)

          %Engram.Accounts.User{}
          |> Ecto.Changeset.change(%{
            external_id: ctx.clerk_id,
            email: ctx.email,
            normalized_email: ctx.email
          })
          |> Repo.insert(skip_tenant_check: true)
        end)
      end)

    assert_receive :creating, 5_000

    webhook =
      session(fn ->
        Mox.stub(Engram.Auth.Clerk.ApiMock, :delete_user, fn _ -> :ok end)
        Webhook.handle(%{"type" => "user.deleted", "data" => %{"id" => ctx.clerk_id}})
      end)

    assert Task.yield(webhook, 300) == nil
    send(sign_in.pid, :commit)
    assert {:ok, _user} = Task.await(sign_in)
    assert :ok = Task.await(webhook)

    assert {:error, :user_not_found} =
             Sandbox.unboxed_run(Repo, fn -> Accounts.find_by_external_id(ctx.clerk_id) end)
  end
end
