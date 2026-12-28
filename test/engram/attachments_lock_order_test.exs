defmodule Engram.AttachmentsLockOrderTest do
  @moduledoc """
  One lock order for every attachment write that takes both: the vault row
  (the seq counter) first, then attachment rows (#2159 review).

  An upload or delete takes the vault lock (`next_seq!`) and then writes the
  attachment row. A batch move that locked its source rows first and asked
  for the vault lock second formed a cycle with them: Postgres aborts one
  side with 40P01 after `deadlock_timeout`.

  `Engram.DataCase` runs everything on one sandbox connection, where row
  locks never block, so this runs on `Engram.RealConnections`: writes commit
  and locks really wait. The rows outlive the test, hence the cleanup.
  Determinism comes from the locks, not timing: a holder takes the vault
  lock, the move is started and observed blocked in `pg_stat_activity`, and
  only then does the holder write the attachment row the move wants.
  """
  use ExUnit.Case, async: false

  import Engram.Factory
  import Engram.RealConnections

  alias Engram.Attachments
  alias Engram.Repo

  setup do
    checkout!()
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)
    on_exit(fn -> cleanup(user.id) end)

    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => "Docs/a.png",
        "content_base64" => Base.encode64("bytes")
      })

    %{user: user, vault: vault, att: att}
  end

  defp cleanup(user_id) do
    checkout!()
    uid = Ecto.UUID.dump!(user_id)
    delete_jobs(user_id)
    Repo.query!("DELETE FROM attachments WHERE user_id = $1", [uid])
    Repo.query!("DELETE FROM vaults WHERE user_id = $1", [uid])
    Repo.query!("DELETE FROM users WHERE id = $1", [uid])
  end

  test "a batch move and an upload-shaped write on its file both complete", ctx do
    %{user: user, vault: vault, att: att} = ctx

    # Holds the vault seq lock, like an upload between next_seq! and its row
    # write; then writes the attachment row the move is about to take.
    holder =
      hold(
        fn ->
          Repo.query!("UPDATE vaults SET change_seq = change_seq + 1 WHERE id = $1", [
            Ecto.UUID.dump!(vault.id)
          ])
        end,
        fn ->
          Repo.query!("UPDATE attachments SET updated_at = now() WHERE id = $1", [
            Ecto.UUID.dump!(att.id)
          ])
        end
      )

    mover = async(fn -> Attachments.batch_move(user, vault, ["Docs/a.png"], "Archive") end)

    await_lock_waiters(1)
    release(holder)
    assert {:ok, %{moved: 1}} = Task.await(mover, 15_000)
  end
end
