defmodule Engram.Workers.VaultDeletedEmailTest do
  use Engram.DataCase, async: false

  import Mox

  alias Engram.Repo
  alias Engram.Vaults
  alias Engram.Vaults.Vault
  alias Engram.Workers.VaultDeletedEmail

  setup :verify_on_exit!

  setup do
    prev_provider = Application.get_env(:engram, :email_provider)
    Application.put_env(:engram, :email_provider, Engram.Email.ProviderMock)

    on_exit(fn ->
      if is_nil(prev_provider),
        do: Application.delete_env(:engram, :email_provider),
        else: Application.put_env(:engram, :email_provider, prev_provider)
    end)

    user = insert(:user, email: "u@example.com")
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => 10})
    %{user: user}
  end

  test "a failed send is retried under the same idempotency key", %{user: user} do
    v = insert(:vault, user: user, deleted_at: DateTime.utc_now())
    test_pid = self()

    for result <- [{:error, {:rate_limited, 7}}, {:error, :timeout}, :ok] do
      expect(Engram.Email.ProviderMock, :send, fn _, _, _, opts ->
        send(test_pid, {:key, opts[:idempotency_key]})
        result
      end)
    end

    job = %Oban.Job{args: %{"user_id" => user.id, "vault_id" => v.id}}
    assert {:snooze, seconds} = VaultDeletedEmail.perform(job)
    assert seconds >= 7
    assert {:error, :timeout} = VaultDeletedEmail.perform(job)
    assert :ok = VaultDeletedEmail.perform(job)

    assert_received {:key, key}
    assert key =~ v.id
    assert_received {:key, ^key}
    assert_received {:key, ^key}
  end

  test "perform sends the notice for a soft-deleted vault", %{user: user} do
    {:ok, v, _} = Vaults.register_vault(user, "Gone", Ecto.UUID.generate())
    {:ok, _} = Vaults.delete_vault(user, v.id)

    expect(Engram.Email.ProviderMock, :send, 1, fn to, subject, _html, _opts ->
      assert to == "u@example.com"
      assert subject =~ "vault was deleted"
      :ok
    end)

    job = %Oban.Job{args: %{"user_id" => user.id, "vault_id" => v.id}}
    assert :ok = VaultDeletedEmail.perform(job)
  end

  test "an undecryptable name falls back to a generic label, never a slug", %{user: user} do
    # Factory ciphertext is random bytes, so the name cannot be decrypted.
    # A legacy row still holding a plaintext slug must not leak it either.
    vault = insert(:vault, user: user, slug: "secret-slug", deleted_at: DateTime.utc_now())

    expect(Engram.Email.ProviderMock, :send, 1, fn _to, _subject, html, _opts ->
      assert html =~ "Untitled vault"
      refute html =~ "secret-slug"
      :ok
    end)

    job = %Oban.Job{args: %{"user_id" => user.id, "vault_id" => vault.id}}
    assert :ok = VaultDeletedEmail.perform(job)
  end

  test "perform is a no-op when the vault was restored before send", %{user: user} do
    {:ok, v, _} = Vaults.register_vault(user, "Restored", Ecto.UUID.generate())
    {:ok, _} = Vaults.delete_vault(user, v.id)

    # Restore the vault (clear deleted_at) before the job runs.
    {1, _} =
      Repo.update_all(
        from(vault in Vault, where: vault.id == ^v.id),
        [set: [deleted_at: nil]],
        skip_tenant_check: true
      )

    # No expect/0 set → if the provider is called, Mox raises on verify.
    job = %Oban.Job{args: %{"user_id" => user.id, "vault_id" => v.id}}
    assert :ok = VaultDeletedEmail.perform(job)
  end

  test "perform is a no-op when the vault is missing", %{user: user} do
    job = %Oban.Job{args: %{"user_id" => user.id, "vault_id" => Ecto.UUID.generate()}}
    assert :ok = VaultDeletedEmail.perform(job)
  end

  test "manage_url keeps the query ahead of the fragment so location.search can parse it",
       %{user: user} do
    {:ok, v, _} = Vaults.register_vault(user, "Gone", Ecto.UUID.generate())
    {:ok, _} = Vaults.delete_vault(user, v.id)

    expect(Engram.Email.ProviderMock, :send, 1, fn _to, _subject, html, _opts ->
      # `/#settings/vaults?highlight=<id>` would be WRONG: everything after `#`
      # is fragment, so the SPA's location.search never sees `highlight`.
      [manage_url] =
        Regex.run(~r{href="([^"]*highlight=#{v.id}[^"]*)"}, html, capture: :all_but_first)

      assert manage_url =~ ~r{/\?highlight=#{v.id}#settings/vaults\z}
      refute manage_url =~ ~r{#.*\?}
      :ok
    end)

    job = %Oban.Job{args: %{"user_id" => user.id, "vault_id" => v.id}}
    assert :ok = VaultDeletedEmail.perform(job)
  end
end
