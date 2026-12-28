defmodule Engram.Workers.WelcomeEmailTest do
  # async: false: swaps the email provider and turns the real SaaS gate on.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox

  alias Engram.LegalFixtures
  alias Engram.Onboarding
  alias Engram.Onboarding.GateCache
  alias Engram.ServiceConfig
  alias Engram.Vaults
  alias Engram.Workers.WelcomeEmail

  setup :verify_on_exit!

  setup do
    billing = Application.get_env(:engram, :billing_enabled)
    provider = Application.get_env(:engram, :email_provider)
    Application.put_env(:engram, :billing_enabled, true)
    Application.put_env(:engram, :email_provider, Engram.Email.ProviderMock)

    LegalFixtures.insert_version(
      document: "terms_of_service",
      version: "2026-05-15",
      material: true,
      effective_date: nil
    )

    LegalFixtures.reset_version_cache()
    GateCache.evict_all()

    on_exit(fn ->
      Application.put_env(:engram, :billing_enabled, billing)
      Application.put_env(:engram, :email_provider, provider)
      LegalFixtures.reset_version_cache()
      GateCache.evict_all()
    end)
  end

  # The wizard's own steps; the vault is the one that opens the gate.
  defp finish_onboarding(profile \\ %{}) do
    user = insert(:user, onboarding_profile: profile)
    {:ok, _} = Onboarding.accept_terms(user, "2026-05-15", "canonical", "2026-05-15", "p", %{})
    {:ok, _} = Onboarding.set_profile(user, %{uses_obsidian: false})
    refute_enqueued(worker: WelcomeEmail, args: %{user_id: user.id})
    {:ok, vault, :created} = Vaults.register_vault(user, "Main", Ecto.UUID.generate())
    assert %{gate_ok: true} = Onboarding.status(Engram.Accounts.get_user!(user.id))
    {user, vault}
  end

  defp close_and_reopen({user, vault}) do
    {:ok, _} = Vaults.delete_vault(user, vault.id)
    {:ok, _} = Vaults.restore_vault(user, vault.id)
    user
  end

  defp queued(user), do: length(all_enqueued(worker: WelcomeEmail, args: %{user_id: user.id}))

  defp days_ago(days),
    do: DateTime.utc_now(:second) |> DateTime.add(-days, :day) |> DateTime.to_iso8601()

  describe "finishing onboarding" do
    test "with the flag on queues one welcome email, however often the gate reopens" do
      ServiceConfig.put_override(:welcome_email, true)
      {user, _vault} = finished = finish_onboarding()
      assert queued(user) == 1

      close_and_reopen(finished)
      assert queued(user) == 1
    end

    test "with the flag off sends nothing, also not after it is turned on" do
      {user, _vault} = finished = finish_onboarding()
      assert queued(user) == 0

      ServiceConfig.put_override(:welcome_email, true)
      close_and_reopen(finished)
      assert queued(user) == 0
    end

    # No row of ours yet, but the questionnaire is old: it finished before this
    # shipped, and only its gate is opening again.
    test "an account that finished long ago is not welcomed when its gate opens" do
      ServiceConfig.put_override(:welcome_email, true)
      {user, _vault} = finish_onboarding(%{"completed_at" => days_ago(8)})
      assert queued(user) == 0
    end

    test "a failed claim never raises into the onboarding step" do
      # No such user: the foreign key refuses the row.
      assert :ok = WelcomeEmail.first_finish(Ecto.UUID.generate())
    end
  end

  describe "the job" do
    setup do
      ServiceConfig.put_override(:welcome_email, true)
      :ok
    end

    defp run(user), do: perform_job(WelcomeEmail, %{user_id: user.id})

    test "sends the welcome email under one idempotency key per user" do
      user = insert(:user)

      expect(Engram.Email.ProviderMock, :send, fn to, subject, _html, opts ->
        assert to == user.email
        assert subject == "Welcome to Engram"
        assert opts[:idempotency_key] == "welcome-#{user.id}"
        :ok
      end)

      assert :ok = run(user)
    end

    # No expectation on the provider: any send fails these.
    test "sends nothing once the flag is off" do
      ServiceConfig.put_override(:welcome_email, false)
      assert :ok = run(insert(:user))
    end

    test "sends nothing to a deleted or suspended account" do
      assert :ok = run(insert(:user, deleted_at: DateTime.utc_now()))
      assert :ok = run(insert(:user, suspended_at: DateTime.utc_now()))
    end
  end
end
