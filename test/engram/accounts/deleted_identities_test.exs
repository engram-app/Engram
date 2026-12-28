defmodule Engram.Accounts.DeletedIdentitiesTest do
  @moduledoc """
  #2893: a deleted Clerk account must not come back as an empty one through a
  session token that is still valid, or through a late `user.created` webhook.
  """
  use Engram.DataCase, async: false

  import Mox

  alias Engram.Accounts
  alias Engram.Accounts.DeletedIdentities
  alias Engram.Accounts.Lifecycle
  alias Engram.Accounts.User
  alias Engram.Auth.Clerk.Webhook

  @email "gone.person@example.com"

  setup :verify_on_exit!

  setup do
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
    end)
  end

  defp clerk_answers(result),
    do: expect(Engram.Auth.Clerk.ApiMock, :delete_user, fn _ -> result end)

  defp user_deleted(clerk_id),
    do: Webhook.handle(%{"type" => "user.deleted", "data" => %{"id" => clerk_id}})

  defp user_created(clerk_id, email) do
    Webhook.handle(%{
      "type" => "user.created",
      "data" => %{
        "id" => clerk_id,
        "primary_email_address_id" => "idn_1",
        "email_addresses" => [
          %{
            "id" => "idn_1",
            "email_address" => email,
            "verification" => %{"status" => "verified"}
          }
        ]
      }
    })
  end

  defp sign_in(clerk_id, email \\ @email),
    do: Accounts.find_or_create_by_external_id(clerk_id, %{email: email, email_verified: true})

  defp users, do: Repo.aggregate(User, :count, skip_tenant_check: true)

  defp blocked_for(clerk_id) do
    %{rows: [[seconds]]} =
      Repo.query!(
        "SELECT extract(epoch FROM expires_at - clock_timestamp())::float8 FROM deleted_clerk_ids WHERE id_hash = $1",
        [DeletedIdentities.hash(clerk_id)]
      )

    seconds
  end

  defp expire(clerk_id) do
    Repo.query!(
      "UPDATE deleted_clerk_ids SET expires_at = now() - interval '1 second' WHERE id_hash = $1",
      [DeletedIdentities.hash(clerk_id)]
    )
  end

  test "a live token of an account deleted in Clerk does not recreate it" do
    {:ok, _} = sign_in("clerk_gone")
    clerk_answers(:ok)
    assert :ok = user_deleted("clerk_gone")

    assert {:error, :account_deleted} = sign_in("clerk_gone")
    assert users() == 0
  end

  test "a live token of an account its owner deleted does not recreate it" do
    {:ok, user} = sign_in("clerk_self")
    clerk_answers(:ok)
    assert :ok = Lifecycle.delete_account(user, :user)

    assert {:error, :account_deleted} = sign_in("clerk_self")
    assert users() == 0
  end

  test "a late user.created does not recreate it either" do
    {:ok, _} = sign_in("clerk_late")
    clerk_answers(:ok)
    assert :ok = user_deleted("clerk_late")

    assert :ok = user_created("clerk_late", @email)
    assert users() == 0
  end

  # The person comes back: Clerk gives them a new id, same address.
  test "signing up again with the same email works, and the old token still does not" do
    {:ok, _} = sign_in("clerk_first")
    clerk_answers(:ok)
    assert :ok = user_deleted("clerk_first")
    assert {:error, :account_deleted} = sign_in("clerk_first")

    assert :ok = user_created("clerk_second", @email)

    assert {:ok, %User{external_id: "clerk_second", email: @email} = again} =
             sign_in("clerk_second")

    assert {:error, :account_deleted} = sign_in("clerk_first")
    assert Repo.reload!(again, skip_tenant_check: true).external_id == "clerk_second"
  end

  # user.deleted can beat the first request and every user.created delivery.
  test "a delete for an id that never had a row blocks it too" do
    assert :ok = user_deleted("clerk_never")
    assert {:error, :account_deleted} = sign_in("clerk_never")
    assert :ok = user_created("clerk_never", @email)
    assert users() == 0
  end

  test "a deleted id cannot claim an unbound account by email" do
    legacy = insert(:user, email: @email, external_id: nil)
    assert :ok = user_deleted("clerk_claimer")

    assert {:error, :account_deleted} = sign_in("clerk_claimer")
    assert Repo.reload!(legacy, skip_tenant_check: true).external_id == nil
  end

  # The request passed the first check, then the delete committed: the check
  # under the lock, right at the insert, is the one that must hold.
  test "an insert already past the first check is refused" do
    assert :ok = user_deleted("clerk_inflight")
    assert {:error, :account_deleted} = Accounts.insert_new_user("clerk_inflight", @email, 1)
    assert users() == 0
  end

  test "stores a hash and an end time, nothing else" do
    assert :ok = user_deleted("clerk_private")
    %{columns: columns, rows: [row]} = Repo.query!("SELECT * FROM deleted_clerk_ids")
    assert Enum.sort(columns) == ["expires_at", "id_hash"]
    refute inspect(row) =~ "clerk_private"
  end

  test "a failed delete keeps the account usable" do
    {:ok, user} = sign_in("clerk_rollback")

    assert {:error, :boom} =
             Repo.transaction(fn ->
               DeletedIdentities.record!("clerk_rollback")
               Repo.rollback(:boom)
             end)

    assert {:ok, found} = sign_in("clerk_rollback")
    assert found.id == user.id
  end

  describe "how long an id stays blocked" do
    # Svix retries one message for 27 h 35 min after the first attempt.
    test "past the last webhook retry" do
      assert :ok = user_deleted("clerk_window")
      assert blocked_for("clerk_window") > 28 * 3600
      assert blocked_for("clerk_window") <= 48 * 3600
    end

    # The Clerk user is still there, so its owner signs in with the SAME id.
    @tag capture_log: true
    test "only the life of a session token when Clerk kept the user" do
      {:ok, user} = sign_in("clerk_kept")
      clerk_answers({:error, :clerk_unavailable})
      assert :ok = Lifecycle.delete_account(user, :user)

      assert {:error, :account_deleted} = sign_in("clerk_kept")
      assert blocked_for("clerk_kept") > 60
      assert blocked_for("clerk_kept") <= 300

      expire("clerk_kept")
      assert {:ok, %User{external_id: "clerk_kept"}} = sign_in("clerk_kept")
    end

    # Our call timed out but Clerk did delete: its webhook is the last word.
    @tag capture_log: true
    test "in full when Clerk's own webhook said the user is gone" do
      {:ok, user} = sign_in("clerk_timeout")

      expect(Engram.Auth.Clerk.ApiMock, :delete_user, fn id ->
        assert :ok = user_deleted(id)
        {:error, :timeout}
      end)

      assert :ok = Lifecycle.delete_account(user, :user)
      assert blocked_for("clerk_timeout") > 28 * 3600
    end

    @tag capture_log: true
    test "in full when the delete came from Clerk, whatever our API call answers" do
      {:ok, _} = sign_in("clerk_origin")
      clerk_answers({:error, :clerk_unavailable})
      assert :ok = user_deleted("clerk_origin")
      assert blocked_for("clerk_origin") > 28 * 3600
    end

    # A deploy can stop us between our commit and Clerk's answer, and then
    # Clerk still has the user: its owner must be able to sign in again.
    @tag capture_log: true
    test "only the life of a session token when the delete stopped before Clerk answered" do
      {:ok, user} = sign_in("clerk_cut")
      expect(Engram.Auth.Clerk.ApiMock, :delete_user, fn _ -> exit(:killed) end)
      assert catch_exit(Lifecycle.hard_delete(user, :inactivity)) == :killed

      assert {:error, :account_deleted} = sign_in("clerk_cut")
      assert blocked_for("clerk_cut") > 60
      assert blocked_for("clerk_cut") <= 300
    end

    test "in full once Clerk confirmed our delete" do
      {:ok, user} = sign_in("clerk_confirmed")
      clerk_answers(:ok)
      assert :ok = Lifecycle.delete_account(user, :user)
      assert blocked_for("clerk_confirmed") > 28 * 3600
    end

    test "prune drops ended rows only, in capped batches" do
      for id <- ~w(old_a old_b old_c live), do: assert(:ok = user_deleted(id))
      for id <- ~w(old_a old_b old_c), do: expire(id)

      assert DeletedIdentities.prune(1, 2) == 2
      assert :ok = Engram.Workers.IdempotencyPrune.perform(%Oban.Job{})

      assert %{rows: [[hash]]} = Repo.query!("SELECT id_hash FROM deleted_clerk_ids")
      assert hash == DeletedIdentities.hash("live")
    end
  end
end
