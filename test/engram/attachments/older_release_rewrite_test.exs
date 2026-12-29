defmodule Engram.Attachments.OlderReleaseRewriteTest do
  @moduledoc """
  Rollback carry-ins (a) and (b) of #2896 (the #2902 review): a release
  older than the verify columns rewrites a row's `storage_key` and leaves
  `storage_version_id` and `verified` as they were. After a roll-forward
  the row must not be pinned to a version of another object, nor keep a
  verdict that belonged to the bytes it replaced. `storage_key_fp`, set by
  every write of this release, tells the two apart.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Verify
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Workers.VerifyAttachment

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = Engram.Fixtures.insert_vault!(user, "Rollback")
    %{user: user, vault: vault}
  end

  defp upload!(user, vault, path, bytes) do
    {:ok, att} = Attachments.upsert_attachment(user, vault, %{path: path, content: bytes})
    raw(att.id)
  end

  defp raw(id), do: Repo.get!(Attachment, id, skip_tenant_check: true)

  defp set!(att, set) do
    {1, _} =
      Repo.update_all(from(a in Attachment, where: a.id == ^att.id), [set: set],
        skip_tenant_check: true
      )

    raw(att.id)
  end

  # What the older release's write does to the row: new bytes at a new key,
  # nothing else it does not know about.
  defp older_release_rewrite!(att) do
    key = Storage.object_key(att.user_id, att.vault_id, Ecto.UUID.generate())
    {:ok, _} = Storage.adapter().put(key, "older release bytes", [])
    set!(att, storage_key: key)
  end

  test "every write records the fingerprint of its storage key", %{user: user, vault: vault} do
    att = upload!(user, vault, "a.png", "bytes")
    assert att.storage_key_fp == Attachments.key_fp(att.storage_key)
    assert Attachments.pinned_version(att) == att.storage_version_id
    refute Attachments.rewritten_by_older_release?(att)
  end

  test "(a) a version id left by an older release's rewrite is not pinned",
       %{user: user, vault: vault} do
    att = upload!(user, vault, "a.png", "bytes") |> older_release_rewrite!()

    assert is_binary(att.storage_version_id)
    assert Attachments.rewritten_by_older_release?(att)
    assert Attachments.pinned_version(att) == nil
  end

  test "a row written before the column has no pinned version", %{user: user, vault: vault} do
    att = upload!(user, vault, "a.png", "bytes") |> set!(storage_key_fp: nil)

    assert Attachments.pinned_version(att) == nil
    refute Attachments.rewritten_by_older_release?(att)
  end

  test "(b) a failed row an older release rewrote is served", %{user: user, vault: vault} do
    att =
      upload!(user, vault, "a.png", "bytes")
      |> set!(verified: false, verify_failure: :hash_mismatch)

    assert Attachments.servable(att) == {:error, :unverified}

    att = older_release_rewrite!(att)
    assert Attachments.servable(att) == :ok
    assert Attachments.verified_state(att) == true
  end

  test "(b) a pending row an older release rewrote is settled verified with no read-back",
       %{user: user, vault: vault} do
    att =
      upload!(user, vault, "a.png", "bytes")
      |> set!(verified: nil, verify_requested_at: DateTime.utc_now())
      |> older_release_rewrite!()

    # The sweep's job for the row as it now is. The older release's bytes
    # are not a v2 object, so a read-back would fail it.
    %Ecto.Changeset{changes: %{args: args}} = Verify.job(att)
    assert :ok = perform_job(VerifyAttachment, Map.new(args, fn {k, v} -> {to_string(k), v} end))

    row = raw(att.id)
    assert row.verified == true
    assert row.verify_failure == nil
  end

  for {state, failure} <- [{false, :hash_mismatch}, {nil, nil}] do
    test "(b) pinning a rewritten row (verified: #{inspect(state)}) keeps it served",
         %{user: user, vault: vault} do
      att =
        upload!(user, vault, "a.png", "bytes")
        |> set!(verified: unquote(state), verify_failure: unquote(failure))
        |> older_release_rewrite!()

      assert Attachments.servable(att) == :ok
      :ok = Attachments.pin_version(user, vault.id, att.id, att.storage_key, "7")

      row = raw(att.id)
      assert Attachments.pinned_version(row) == "7"
      assert Attachments.servable(row) == :ok
      assert row.verify_failure == nil
      refute_enqueued(worker: VerifyAttachment)
    end
  end

  test "pinning keeps a failed verdict that belongs to the row's own bytes",
       %{user: user, vault: vault} do
    for {path, fp} <- [{"a.png", :keep}, {"b.png", nil}] do
      att = upload!(user, vault, path, "bytes")
      fp = if fp == :keep, do: att.storage_key_fp
      att = set!(att, verified: false, verify_failure: :hash_mismatch, storage_key_fp: fp)
      :ok = Attachments.pin_version(user, vault.id, att.id, att.storage_key, "7")

      assert Attachments.servable(raw(att.id)) == {:error, :unverified}
      assert raw(att.id).verify_failure == :hash_mismatch
    end
  end
end
