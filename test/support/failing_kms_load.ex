defmodule Engram.FailingKmsLoad do
  @moduledoc """
  Gives a user a KMS-wrapped DEK whose every unwrap fails with `error` (an
  `Engram.AwsKms` error class), so `Crypto.get_dek/1` returns what the KMS
  provider makes of it. Private Mox stub: safe in async tests, seen by the
  calling process and its `$callers`. The user's real DEK is gone afterwards.
  """
  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Crypto.DekCache

  @spec fail!(term(), Engram.AwsKms.error_class()) :: :ok
  def fail!(user_id, error) do
    Mox.stub(Engram.AwsKmsMock, :decrypt, fn _ciphertext, _context -> {:error, error} end)

    {1, _} =
      Engram.Repo.update_all(
        from(u in User, where: u.id == ^user_id),
        [set: [encrypted_dek: <<0xAA, 0x01, 0xCA, 0xFE>>]],
        skip_tenant_check: true
      )

    DekCache.invalidate(user_id)
  end
end
