defmodule Engram.Attachments.VerifySweepMaintenanceTest do
  @moduledoc """
  Proves `Engram.Attachments.Verify.sweep/1` reads and counts stuck pending
  rows of every tenant on the real maintenance pool, connected as the
  `engram_maintenance` role (no superuser, no BYPASSRLS): the
  `maintenance_all` policy is what lets it see two users' rows, and the
  counter UPDATE needs that role's grant. The pattern is
  `AttachmentBlobGCMaintenanceTest` (docs/context/rls-enforcement-testing-traps.md,
  trap 9). The rows are COMMITTED so the second connection sees them, and
  deleted on exit.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Verify
  alias Engram.Repo
  alias Engram.Repo.Maintenance
  alias Engram.Test.MaintenancePool
  alias Engram.Workers.VerifyAttachment

  setup do
    MaintenancePool.start!()
    stuck_at = DateTime.add(DateTime.utc_now(), -80 * 60, :second)

    rows =
      Sandbox.unboxed_run(Repo, fn ->
        for _ <- 1..2 do
          user = insert(:user)
          vault = insert(:vault, user: user)

          att =
            insert(:attachment,
              user: user,
              vault: vault,
              storage_key: "#{user.id}/#{vault.id}/objects/#{Ecto.UUID.generate()}"
            )

          # Set after the insert: a struct insert skips nil fields, so the
          # column default (true) would apply.
          Repo.query!(
            "UPDATE attachments SET verified = NULL, verify_requested_at = $2 WHERE id = $1",
            [Ecto.UUID.dump!(att.id), stuck_at]
          )

          {user, att}
        end
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        for {user, _} <- rows do
          uid = Ecto.UUID.dump!(user.id)
          Repo.query!("DELETE FROM attachments WHERE user_id = $1", [uid])
          Repo.query!("DELETE FROM vaults WHERE user_id = $1", [uid])
          Repo.query!("DELETE FROM users WHERE id = $1", [uid])
        end
      end)
    end)

    %{atts: Enum.map(rows, &elem(&1, 1))}
  end

  test "re-enqueues and counts both tenants' stuck rows", %{atts: atts} do
    assert %{enqueued: 2, oldest_age_s: age} = Verify.sweep()
    assert age >= 80 * 60

    queued = all_enqueued(worker: VerifyAttachment) |> Enum.map(& &1.args["attachment_id"])
    assert Enum.sort(queued) == atts |> Enum.map(& &1.id) |> Enum.sort()

    for att <- atts, do: assert(%{verify_reenqueues: 1} = Maintenance.get!(Attachment, att.id))
  end
end
