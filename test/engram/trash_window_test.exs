defmodule Engram.TrashWindowTest do
  @moduledoc """
  The trash window went from 30 to 28 days for deletions from a stored moment
  on (`Engram.Trash.switch_at/0`). Every test sets that moment, so none
  depends on a release date. Restore, purge and the date a user is shown must
  agree on each side of it.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.{Attachments, Folders, Storage, Trash, Vaults}
  alias Engram.Attachments.Attachment
  alias Engram.Notes.Note
  alias Engram.ServiceConfig
  alias Engram.Vaults.Vault
  alias Engram.Workers.{AttachmentBlobGC, CleanupVault, TrashPurgeOwner}

  @skip [skip_tenant_check: true]
  @hour 3600

  setup do
    bypass = Bypass.open()
    Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

    Bypass.stub(bypass, "POST", "/collections/engram_notes/points/delete", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)

    ServiceConfig.put_override(:trash_purge, true)
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp ago(days, plus_s \\ 0),
    do: DateTime.utc_now(:second) |> DateTime.add(-days, :day) |> DateTime.add(plus_s, :second)

  # Every deletion below is before the switch, or well after it.
  defp before_switch, do: Trash.put_switch_at(DateTime.utc_now())
  defp after_switch, do: Trash.put_switch_at(ago(100))

  defp backdate!(schema, id, at),
    do:
      {1, _} =
        Repo.update_all(from(r in schema, where: r.id == ^id), [set: [deleted_at: at]], @skip)

  defp trashed_note(user, vault, path, at) do
    op = Ecto.UUID.generate()
    attrs = %{"path" => path, "content" => "words"}
    {:ok, note} = Engram.Notes.upsert_note(user, vault, attrs, actor: "api")
    :deleted = Engram.Notes.delete_note_reporting(user, vault, path, op_id: op)
    backdate!(Note, note.id, at)
    {note.id, op}
  end

  defp trashed_file(user, vault, path, at) do
    op = Ecto.UUID.generate()

    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64("bytes"),
        "mime_type" => "image/png"
      })

    :ok = Attachments.delete_attachment(user, vault, path, op_id: op)
    backdate!(Attachment, att.id, at)
    {Repo.get!(Attachment, att.id, @skip).storage_key, op}
  end

  defp trashed_vault(user, at) do
    {:ok, v, _} = Vaults.register_vault(user, "V", Ecto.UUID.generate())
    {:ok, _} = Vaults.delete_vault(user, v.id)
    backdate!(Vault, v.id, at)
    v.id
  end

  defp stripped?(id),
    do: Repo.one(from(n in Note, where: n.id == ^id, select: n.content_hash), @skip) == ""

  defp stored?(key), do: match?({:ok, _}, Storage.adapter().get(key))
  defp vault?(id), do: Repo.exists?(from(v in Vault, where: v.id == ^id), @skip)

  # `{days, deleted before or after the switch}`: an hour short of the window
  # everything is kept and restorable, an hour past it all is purged and
  # refused.
  for {days, switch} <- [{30, :before_switch}, {28, :after_switch}] do
    describe "deleted #{switch}: #{days} days" do
      setup do
        unquote(switch)()
        :ok
      end

      test "an hour short, nothing is purged and all of it restores", %{user: u, vault: v} do
        at = ago(unquote(days), @hour)
        {note, note_op} = trashed_note(u, v, "a.md", at)
        {key, file_op} = trashed_file(u, v, "a.png", at)
        vault = trashed_vault(u, at)

        assert :ok = perform_job(TrashPurgeOwner, %{"user_id" => u.id})
        AttachmentBlobGC.sweep()
        assert {:snooze, s} = CleanupVault.perform_cleanup(vault, u.id)
        assert s in 1..@hour

        refute stripped?(note)
        assert stored?(key)
        assert {:ok, %{notes: 1, skipped: []}} = Folders.restore_op(u, v, note_op)
        assert {:ok, %{attachments: 1, skipped: []}} = Folders.restore_op(u, v, file_op)
        assert [%{id: ^vault}] = Vaults.list_deleted_vaults(u)
        assert {:ok, _} = Vaults.restore_vault(u, vault)
      end

      # Restore first: the refusal must come from the window, not from the
      # purge having run.
      test "an hour past, restore refuses all of it and the purges take it",
           %{user: u, vault: v} do
        at = ago(unquote(days), -@hour)
        {note, note_op} = trashed_note(u, v, "a.md", at)
        {key, file_op} = trashed_file(u, v, "a.png", at)
        vault = trashed_vault(u, at)

        assert {:ok, %{notes: 0, skipped: [%{reason: :expired}]}} =
                 Folders.restore_op(u, v, note_op)

        assert {:ok, %{attachments: 0, skipped: [%{reason: :expired}]}} =
                 Folders.restore_op(u, v, file_op)

        assert [] = Vaults.list_deleted_vaults(u)
        assert {:error, :purge_started} = Vaults.restore_vault(u, vault)

        assert :ok = perform_job(TrashPurgeOwner, %{"user_id" => u.id})
        AttachmentBlobGC.sweep()
        assert :ok = CleanupVault.perform_cleanup(vault, u.id)

        assert stripped?(note)
        refute stored?(key)
        refute vault?(vault)
      end
    end
  end

  test "deleted before the switch and still 29 days old after it: kept", %{user: u, vault: v} do
    Trash.put_switch_at(ago(1))
    {note, op} = trashed_note(u, v, "a.md", ago(29))

    assert :ok = perform_job(TrashPurgeOwner, %{"user_id" => u.id})

    refute stripped?(note)
    assert {:ok, %{notes: 1}} = Folders.restore_op(u, v, op)
  end

  # The note strip has its own floor (the standard window), so a Free owner's
  # note is unrestorable after 7 days and stripped with everyone else's.
  test "Free keeps its 7-day restore window on both sides of the switch" do
    {:ok, free} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: free)

    for switch <- [&before_switch/0, &after_switch/0] do
      switch.()
      {_, kept} = trashed_note(free, vault, "kept.md", ago(7, @hour))
      {late, gone} = trashed_note(free, vault, "gone.md", ago(7, -@hour))

      assert {:ok, %{notes: 1}} = Folders.restore_op(free, vault, kept)
      assert {:ok, %{notes: 0}} = Folders.restore_op(free, vault, gone)

      assert :ok = perform_job(TrashPurgeOwner, %{"user_id" => free.id})
      refute stripped?(late)

      {key, _} = trashed_file(free, vault, "gone.png", ago(7, -@hour))
      AttachmentBlobGC.sweep()
      refute stored?(key)
    end
  end

  test "a per-user window is kept as set", %{user: u, vault: v} do
    after_switch()
    insert(:user_limit_override, user: u, key: "trash_retention_days", value: %{"v" => 90})
    {note, op} = trashed_note(u, v, "a.md", ago(60))

    assert :ok = perform_job(TrashPurgeOwner, %{"user_id" => u.id})
    refute stripped?(note)
    assert {:ok, %{notes: 1}} = Folders.restore_op(u, v, op)
  end

  describe "the dates a user is shown" do
    test "a delete reports the window it gets", %{user: u} do
      after_switch()

      assert_in_delta DateTime.diff(Folders.restorable_until(u), DateTime.utc_now()),
                      28 * 86_400,
                      5

      Trash.put_switch_at(DateTime.add(DateTime.utc_now(), 7, :day))

      assert_in_delta DateTime.diff(Folders.restorable_until(u), DateTime.utc_now()),
                      30 * 86_400,
                      5
    end

    test "a vault's cleanup is scheduled for the moment it expires", %{user: u} do
      for {switch_at, days} <- [{ago(100), 28}, {DateTime.add(DateTime.utc_now(), 7, :day), 30}] do
        Trash.put_switch_at(switch_at)
        {:ok, v, _} = Vaults.register_vault(u, "V", Ecto.UUID.generate())
        {:ok, deleted} = Vaults.delete_vault(u, v.id)

        [job] = all_enqueued(worker: CleanupVault, args: %{"vault_id" => v.id})
        assert DateTime.diff(job.scheduled_at, deleted.deleted_at) == days * 86_400
      end
    end
  end

  describe "the rule itself" do
    @switch ~U[2027-01-10 00:00:00Z]

    # Hourly over the ten days around the switch: never under 30 days before
    # it, 28 to 30 after it, never earlier for a later deletion, and the
    # cutoff agrees with the expiry to the second.
    test "expiry and cutoff agree, and nothing deleted before the switch goes early" do
      hours = for h <- -120..120, do: DateTime.add(@switch, h, :hour)
      expiries = Enum.map(hours, &Trash.expires_at(&1, 28, @switch))

      assert expiries == Enum.sort(expiries, DateTime)

      for {deleted, expires} <- Enum.zip(hours, expiries) do
        kept = DateTime.diff(expires, deleted)

        if DateTime.before?(deleted, @switch),
          do: assert(kept == 30 * 86_400),
          else: assert(kept in (28 * 86_400)..(30 * 86_400))

        just_before = DateTime.add(expires, -1, :second)
        just_after = DateTime.add(expires, 1, :second)
        refute DateTime.before?(deleted, Trash.cutoff(just_before, 28, @switch))
        assert DateTime.before?(deleted, Trash.cutoff(just_after, 28, @switch))
      end

      two_days_on = DateTime.add(@switch, 2, :day)
      assert Trash.expires_at(two_days_on, 28, @switch) == DateTime.add(two_days_on, 28, :day)
    end

    test "with no stored switch every deletion keeps 30 days" do
      Engram.Maintenance.Cursor.reset("trash_window_28_days")
      at = DateTime.utc_now()
      assert Trash.expires_at(at) == DateTime.add(at, 30, :day)
    end

    # What the migration stored on this database: a week after it ran.
    test "the migration sets the switch in the future" do
      assert DateTime.diff(Trash.switch_at(), DateTime.utc_now(), :hour) in 144..168
    end
  end
end
