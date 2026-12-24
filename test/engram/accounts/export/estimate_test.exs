defmodule Engram.Accounts.Export.EstimateTest do
  use Engram.DataCase, async: true

  alias Engram.Accounts.Export.Estimate
  alias Engram.UsageMeters

  test "one vault and the account that holds only it come to the same size" do
    user = insert(:user)
    vault = insert(:vault, user: user)
    trashed = insert(:vault, user: user, deleted_at: DateTime.utc_now(:second))
    insert(:attachment, user: user, vault: vault, size_bytes: 5_000)
    insert(:attachment, user: user, vault: trashed, size_bytes: 7_000_000)
    :ok = UsageMeters.inc_notes_count(user.id, 3)

    size = Estimate.vault_bytes(user.id, vault.id, 3)
    assert size > 5_000
    assert Estimate.account_bytes(user.id) == size
  end
end
