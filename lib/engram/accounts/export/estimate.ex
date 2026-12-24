defmodule Engram.Accounts.Export.Estimate do
  @moduledoc """
  How large an export will be, before it is made. The one estimate: the plan's
  size cap (`Engram.Accounts.Export`) and the choice of zip layout (`Streamer`)
  both use it, so they cannot disagree about a vault.

  Files count at their size, notes at a flat rate. Trashed files and trashed
  vaults are not exported and do not count. The account's notes come from the
  counter `Engram.UsageMeters` keeps, which still holds the notes of a trashed
  vault until it is cleaned up: a little high, for one row read per visit to
  Settings instead of every note.
  """

  import Ecto.Query

  alias Engram.Attachments
  alias Engram.Repo
  alias Engram.UsageMeters
  alias Engram.Vaults.Vault

  # Most markdown bodies with their frontmatter fit.
  @note_bytes 4_096

  @doc "Bytes an export of the whole account holds."
  @spec account_bytes(Ecto.UUID.t()) :: integer()
  def account_bytes(user_id) do
    user_id
    |> vault_ids()
    |> Enum.map(&file_bytes(user_id, &1))
    |> Enum.sum()
    |> total(UsageMeters.notes_count(user_id))
  end

  @doc "Bytes the zip of one vault with `notes` notes holds."
  @spec vault_bytes(Ecto.UUID.t(), Ecto.UUID.t(), non_neg_integer()) :: integer()
  def vault_bytes(user_id, vault_id, notes), do: user_id |> file_bytes(vault_id) |> total(notes)

  @doc "The vaults an export covers, in the order they are zipped."
  @spec vault_ids(Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def vault_ids(user_id) do
    Repo.with_tenant!(user_id, fn ->
      Repo.all(
        from(v in Vault,
          where: v.user_id == ^user_id and is_nil(v.deleted_at),
          order_by: v.id,
          select: v.id
        )
      )
    end)
  end

  # Tenant-scoped in `storage_usage/2`: unscoped it would read 0, which is
  # under every cap.
  defp file_bytes(user_id, vault_id) do
    {:ok, %{used_bytes: bytes}} = Attachments.storage_usage(%{id: user_id}, vault_id)
    bytes
  end

  # The guards tell dialyzer the sum is no float.
  defp total(files, notes) when is_integer(files) and is_integer(notes),
    do: files + notes * @note_bytes
end
