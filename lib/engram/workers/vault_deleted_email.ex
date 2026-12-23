defmodule Engram.Workers.VaultDeletedEmail do
  @moduledoc """
  Oban worker: emails a user that a vault was soft-deleted, with a link to the
  vault settings page (restore / purge-now). Self-host installs no-op via the
  NoOp mail provider. Sends asynchronously so the DELETE request is never
  blocked on mail delivery. A failed send is retried and a 429 snoozes
  (`Engram.Mailer.job_result/2`); the send is the job's only side effect.
  """

  use Oban.Worker, queue: :maintenance, max_attempts: 10

  alias Engram.Accounts.User
  alias Engram.Crypto
  alias Engram.Mailer
  alias Engram.Repo
  alias Engram.Vaults.Vault

  @retention_days 30

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  def enqueue(user_id, vault_id) do
    %{user_id: user_id, vault_id: vault_id}
    |> new()
    |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id, "vault_id" => vault_id}} = job) do
    # `users` carries no policy, so that read needs no scope. `vaults` does:
    # unscoped this came back nil, the `cond` below fell into its
    # `is_nil(vault)` arm, and the worker returned `:ok` having sent NOTHING.
    # The user is never told their vault is scheduled for purge, and Oban
    # records a clean success.
    user = Repo.get(User, user_id, skip_tenant_check: true)
    vault = Repo.with_tenant!(user_id, fn -> Repo.get(Vault, vault_id) end)

    cond do
      is_nil(user) or is_nil(vault) ->
        :ok

      is_nil(vault.deleted_at) ->
        :ok

      true ->
        purge_at = DateTime.add(vault.deleted_at, @retention_days * 86_400, :second)
        purge_date = DateTime.to_date(purge_at)

        # The section goes in the hash and `highlight` stays in the real query
        # string: a query placed inside a hash is never parsed by
        # location.search, so the SPA would never see it there.
        manage_url = EngramWeb.Endpoint.url() <> "/?highlight=#{vault.id}#settings/vaults"

        # One key per deletion, so a retry after a lost response is not sent
        # twice and a later delete of a restored vault still is.
        key = "vault-deleted-#{vault.id}-#{DateTime.to_unix(vault.deleted_at, :microsecond)}"

        user
        |> Mailer.send_vault_deletion_notice(
          vault_name(vault, user),
          purge_date,
          manage_url,
          idempotency_key: key
        )
        |> Mailer.job_result(job)
    end
  end

  defp vault_name(vault, user) do
    with {:ok, decrypted} <- Crypto.maybe_decrypt_vault_fields(vault, user),
         label when is_binary(label) and label != "" <- decrypted.name do
      label
    else
      # The slug derives from the name, so an unreadable name has no slug to
      # fall back to either.
      _ -> "Untitled vault"
    end
  end
end
