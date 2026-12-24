defmodule Engram.Attachments.DownloadCopiesRlsTest do
  @moduledoc """
  `Engram.Attachments.DownloadCopies` under the enforced tenant policy, as
  the prod pool runs it: a statement outside its tenant would touch zero
  rows and leave plaintext in the staging bucket.
  """
  use Engram.RlsCase, async: false

  import Ecto.Query

  alias Engram.Attachments
  alias Engram.Attachments.DownloadCopies
  alias Engram.Attachments.DownloadCopy
  alias Engram.Fixtures
  alias Engram.ServiceConfig
  alias Engram.Storage.InMemory

  setup do
    ServiceConfig.put_override(:mcp_direct_downloads, true)
    prev = Application.get_env(:engram, :storage_staging_bucket)
    Application.put_env(:engram, :storage_staging_bucket, "engram-test-upload-staging")
    on_exit(fn -> Application.put_env(:engram, :storage_staging_bucket, prev) end)

    {:ok, user} = Fixtures.user_with_dek_fixture()
    vault = Fixtures.insert_vault!(user, "Copies")
    {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "a.pdf", content: "bytes"})
    {:ok, att} = Attachments.get_attachment_meta(user, vault, "a.pdf")
    %{user: user, vault: vault, att: att}
  end

  defp copy, do: Repo.one!(from(c in DownloadCopy), skip_tenant_check: true)
  defp args(copy), do: %{"copy_id" => copy.id, "user_id" => copy.user_id}

  test "request, copy, file delete and purge all reach their rows", ctx do
    ask = fn -> DownloadCopies.request(ctx.user, ctx.vault, ctx.att) end

    assert {:preparing, _} = as_prod_role_committing(ask)
    made = copy()
    assert :ok = as_prod_role_committing(fn -> DownloadCopies.run(args(made)) end)
    assert {:ready, _} = as_prod_role_committing(ask)
    assert InMemory.staged?(made.object_key)

    as_prod_role_committing(fn ->
      :ok = Attachments.delete_attachment(ctx.user, ctx.vault, "a.pdf")
    end)

    assert %{dropped_at: %DateTime{}} = copy()
    assert :ok = as_prod_role_committing(fn -> DownloadCopies.expire(args(made)) end)
    refute InMemory.staged?(made.object_key)
    assert %{object_key: nil} = copy()
  end

  test "the vault delete and the purge reach them too", ctx do
    as_prod_role_committing(fn -> DownloadCopies.request(ctx.user, ctx.vault, ctx.att) end)
    made = copy()
    as_prod_role_committing(fn -> DownloadCopies.run(args(made)) end)
    as_prod_role_committing(fn -> Engram.Vaults.delete_vault(ctx.user, ctx.vault.id) end)
    assert %{dropped_at: %DateTime{}, object_key: key} = copy()
    assert key

    as_prod_role_committing(fn -> DownloadCopies.purge(ctx.user, :all) end)
    refute InMemory.staged?(key)
  end

  test "another tenant sees no copy", ctx do
    as_prod_role_committing(fn -> DownloadCopies.request(ctx.user, ctx.vault, ctx.att) end)
    {:ok, other} = Fixtures.user_with_dek_fixture()

    count = fn id ->
      as_prod_role_committing(fn ->
        Repo.with_tenant!(id, fn -> Repo.aggregate(DownloadCopy, :count) end)
      end)
    end

    assert count.(other.id) == 0
    assert count.(ctx.user.id) == 1
  end
end
