defmodule Engram.Workers.ResealAttachmentsFleetTest do
  @moduledoc """
  The attachment re-seal, its undo and its sweep on the fleet path prod takes:
  the walk and the sweep on the maintenance pool as `engram_maintenance`, over
  committed files of three tenants. The rest of the suite runs the per-user pool.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Attachments.{Attachment, Reseal, ResealRecord}
  alias Engram.Backfill.TenantScan
  alias Engram.DataMigrations.AttachmentReseal
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage.InMemory
  alias Engram.Workers.ResealAttachments

  setup do
    Engram.Test.MaintenancePool.start!()
    ServiceConfig.put_override(:attachment_reseal, true)
    ServiceConfig.put_override(:attachment_reseal_per_s, 20)

    made =
      committed(fn ->
        for {role, i} <- [{"member", 1}, {"admin", 2}, {"operator", 3}] do
          {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user, role: role))
          insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
          {:ok, vault, _} = Engram.Vaults.register_vault(user, "Reseal#{i}", Ecto.UUID.generate())
          {user, Engram.Fixtures.v1_attachment!(user, vault, "f#{i}.png", "bytes #{i}")}
        end
      end)

    on_exit(fn ->
      committed(fn ->
        for {user, _} <- made do
          Repo.delete_all(from(v in Engram.Vaults.Vault, where: v.user_id == ^user.id),
            skip_tenant_check: true
          )

          Repo.delete!(user, skip_tenant_check: true)
        end
      end)
    end)

    [member, admin, operator] = made
    %{member: member, admin: admin, operator: operator}
  end

  defp committed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp run(mode),
    do: committed(fn -> perform_job(ResealAttachments, %{"mode" => mode, "pause_ms" => 0}) end)

  defp format({_user, att}),
    do:
      committed(fn ->
        Repo.get!(Attachment, att.id, skip_tenant_check: true).encryption_version
      end)

  defp records(users) do
    ids = Enum.map(users, fn {_user, att} -> att.id end)

    committed(fn ->
      Repo.aggregate(from(r in ResealRecord, where: r.attachment_id in ^ids), :count,
        skip_tenant_check: true
      )
    end)
  end

  test "our own accounts first, then everyone, back again, and the old objects expire", ctx do
    %{member: member, admin: admin, operator: operator} = ctx
    all = [member, admin, operator]
    assert {:fleet, _} = TenantScan.pool()

    assert :ok = run("convert")
    assert Enum.map(all, &format/1) == [1, 2, 2]

    ServiceConfig.put_override(:attachment_reseal_scope, "all")
    assert :ok = run("convert")
    assert Enum.map(all, &format/1) == [2, 2, 2]
    assert :done = committed(fn -> AttachmentReseal.run_pass() end)

    ServiceConfig.put_override(:attachment_reseal_undo, true)
    assert :ok = run("undo")
    assert Enum.map(all, &format/1) == [1, 1, 1]
    assert records(all) == 0

    ServiceConfig.put_override(:attachment_reseal_undo, false)
    assert :ok = run("convert")
    assert records(all) == 3

    in_a_month = DateTime.add(DateTime.utc_now(), 31, :day)
    assert :ok = committed(fn -> Reseal.sweep(in_a_month) end)
    assert records(all) == 0

    for {_user, att} <- all,
        do: assert({:error, :not_found} = InMemory.get(att.storage_key))

    assert Enum.map(all, &format/1) == [2, 2, 2]
  end
end
