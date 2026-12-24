defmodule Engram.Accounts.Export.StreamerTest do
  @moduledoc """
  What an export zip holds (`Contents`) and how it is stored (`Store`), through
  `Streamer.run/2`. The job around it is `Engram.Workers.AccountExportTest`.
  """

  use Engram.DataCase, async: false

  import Engram.Fixtures
  import Engram.Test.ExportZip, only: [files: 1, open_uploads: 0, stored_keys: 0]

  alias Engram.Accounts.Export.InterruptedError
  alias Engram.Accounts.Export.Schema
  alias Engram.Accounts.Export.Store
  alias Engram.Accounts.Export.Streamer
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Uploads
  alias Engram.Repo
  alias Engram.Storage.InMemory
  alias Engram.Test.AttachmentsV3
  alias Engram.Test.ExportZip
  alias Engram.Test.HeldBinaries
  alias Engram.Test.HookedStorage

  @warnings "EXPORT-WARNINGS.txt"
  @mib 1_048_576

  setup do
    ExportZip.reset_storage()
    Application.put_env(:engram, :account_export_retry_ms, 0)
    on_exit(fn -> Application.delete_env(:engram, :account_export_retry_ms) end)

    {:ok, user} = user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    %{user: user, vault: insert_vault!(user, "Main")}
  end

  defp export!(user) do
    %Schema{}
    |> Schema.changeset(%{user_id: user.id, status: :running, reason: :user_request})
    |> Repo.insert!(skip_tenant_check: true)
  end

  defp run!(user, opts \\ []) do
    export = export!(user)
    {:ok, archives, total} = Streamer.run(export, opts)
    # One active export per user: let a test run a second one.
    Repo.delete!(export, skip_tenant_check: true)
    assert total == archives |> Enum.map(& &1["size_bytes"]) |> Enum.sum()
    archives
  end

  defp put_bucket(name) do
    Application.put_env(:engram, :storage_export_bucket, name)
    on_exit(fn -> Application.delete_env(:engram, :storage_export_bucket) end)
  end

  defp v2!(user, vault, path, bytes) do
    {:ok, up} = Uploads.start(user, vault, %{path: path, size_bytes: byte_size(bytes)})

    bytes
    |> chunks(up.part_size)
    |> Enum.with_index(1)
    |> Enum.each(fn {part, n} -> {:ok, _} = Uploads.put_part(user, vault, up.id, n, part) end)

    {:ok, att} = Uploads.complete(user, vault, up.id)
    Repo.get!(Attachment, att.id, skip_tenant_check: true)
  end

  defp chunks(bytes, size) when byte_size(bytes) <= size, do: [bytes]

  defp chunks(bytes, size) do
    <<part::binary-size(^size), rest::binary>> = bytes
    [part | chunks(rest, size)]
  end

  describe "contents" do
    test "notes and canvases are readable, at their real paths", %{user: user, vault: vault} do
      insert_note!(user, vault, %{path: "Projects/Plan.md", content: "# Plan\n\nÜmlaut ✓"})
      insert_note!(user, vault, %{path: "Root.md", content: "root"})
      board = ~s({"nodes":[],"edges":[]})
      insert_note!(user, vault, %{path: "Boards/Map.canvas", content: board})

      [archive] = run!(user)

      assert files(archive) == %{
               "Projects/Plan.md" => "# Plan\n\nÜmlaut ✓",
               "Root.md" => "root",
               "Boards/Map.canvas" => board
             }

      assert archive["warnings"] == 0
      assert archive["vault_id"] == vault.id
      # A storage key reaches URLs and access logs: ids only.
      assert archive["key"] =~ ~r"^exports/#{user.id}/[0-9a-f-]{36}/#{vault.id}\.part-1of1\.zip$"
      refute inspect(archive) =~ "Main"
    end

    test "text the live document holds is exported, not only the stored body", ctx do
      {:ok, note} =
        Engram.Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "Live.md", "content" => "one"},
          actor: "api"
        )

      {:ok, _} =
        Engram.Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "Live.md", "content" => "two"},
          actor: "api"
        )

      [archive] = run!(ctx.user)
      assert %{"Live.md" => "two"} = files(archive)
      assert note.path == "Live.md"
    end

    test "files of every storage format come out byte for byte", %{user: user, vault: vault} do
      small = :crypto.strong_rand_bytes(5_000)
      # Over one 8 MiB segment, so the later-segment path runs too.
      large = :crypto.strong_rand_bytes(9 * @mib)
      text = String.duplicate("compressible ", 700_000)

      v1_attachment!(user, vault, "img/v1.png", small)
      v2!(user, vault, "img/v2.png", large)
      user_v3 = v2!(user, vault, "doc/v3.txt", text)
      AttachmentsV3.v3_row!(user, user_v3, text)

      [archive] = run!(user)
      files = files(archive)

      assert archive["warnings"] == 0
      assert files["img/v1.png"] == small
      assert files["img/v2.png"] == large
      assert files["doc/v3.txt"] == text
    end

    test "an empty file is exported as an empty file", %{user: user, vault: vault} do
      {:ok, _} =
        Engram.Attachments.upsert_attachment(user, vault, %{path: "empty.txt", content: ""})

      [archive] = run!(user)
      assert files(archive) == %{"empty.txt" => ""}
    end

    test "trashed notes, trashed files and trashed vaults are left out", ctx do
      %{user: user, vault: vault} = ctx
      insert_note!(user, vault, %{path: "Keep.md", content: "keep"})
      insert_note!(user, vault, %{path: "Gone.md", content: "gone"})
      {:ok, _} = Engram.Attachments.upsert_attachment(user, vault, %{path: "g.png", content: "x"})
      _ = Engram.Notes.delete_note(user, vault, "Gone.md")
      _ = Engram.Attachments.delete_attachment(user, vault, "g.png")

      trashed = insert_vault!(user, "Trashed")
      insert_note!(user, trashed, %{path: "T.md", content: "t"})

      trashed
      |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second))
      |> Repo.update!(skip_tenant_check: true)

      assert [archive] = run!(user)
      assert files(archive) == %{"Keep.md" => "keep"}
    end

    test "another user's rows in the same vault never come along", ctx do
      insert_note!(ctx.user, ctx.vault, %{path: "Mine.md", content: "mine"})
      insert(:note, user: insert(:user), vault: ctx.vault)

      [archive] = run!(ctx.user)
      assert files(archive) == %{"Mine.md" => "mine"}
      assert archive["warnings"] == 0
    end

    test "names that clash get a suffix, a real file wins over ours", ctx do
      insert_note!(ctx.user, ctx.vault, %{path: "a/Note.md", content: "1"})
      insert_note!(ctx.user, ctx.vault, %{path: "a/note.md", content: "2"})

      {:ok, _} =
        Engram.Attachments.upsert_attachment(ctx.user, ctx.vault, %{
          path: @warnings,
          content: "the user's own"
        })

      [archive] = run!(ctx.user)
      files = files(archive)

      assert map_size(files) == 3
      assert files |> Map.values() |> Enum.sort() == ["1", "2", "the user's own"]
      assert files |> Map.keys() |> Enum.uniq_by(&String.downcase/1) |> length() == 3
      assert files["EXPORT-WARNINGS (2).txt"] == "the user's own"
    end

    test "one zip per vault, numbered across the export; an empty vault has none", ctx do
      second = insert_vault!(ctx.user, "Second")
      insert_vault!(ctx.user, "Empty")
      insert_note!(ctx.user, ctx.vault, %{path: "A.md", content: "a"})
      insert_note!(ctx.user, second, %{path: "B.md", content: "b"})

      archives = run!(ctx.user)

      assert Enum.map(archives, & &1["part"]) == [1, 2]

      assert archives |> Enum.map(& &1["vault_id"]) |> Enum.sort() ==
               Enum.sort([ctx.vault.id, second.id])

      by_vault = Map.new(archives, &{&1["vault_id"], files(&1)})
      assert by_vault[ctx.vault.id] == %{"A.md" => "a"}
      assert by_vault[second.id] == %{"B.md" => "b"}
    end

    test "nothing to export stores nothing", %{user: user} do
      assert run!(user) == []
      assert stored_keys() == []
      assert open_uploads() == []
    end
  end

  describe "items that cannot be read" do
    test "are skipped and listed, the rest is exported", %{user: user, vault: vault} do
      insert_note!(user, vault, %{path: "Good.md", content: "good"})
      bad = insert_note!(user, vault, %{path: "Bad.md", content: "bad"})
      nameless = insert(:note, user: user, vault: vault)

      Repo.query!("UPDATE note_bodies SET content_ct = $1 WHERE note_id = $2", [
        :crypto.strong_rand_bytes(64),
        Ecto.UUID.dump!(bad.id)
      ])

      lost = v1_attachment!(user, vault, "img/lost.png", "bytes")
      :ok = InMemory.delete(lost.storage_key)

      [archive] = run!(user)
      files = files(archive)

      assert Map.keys(files) == [@warnings, "Good.md"]
      assert files["Good.md"] == "good"
      assert files[@warnings] =~ "Note: Bad.md (could not be read)"
      assert files[@warnings] =~ "Note: id #{nameless.id} (could not be read)"
      assert files[@warnings] =~ "File: img/lost.png (its content is missing from our storage)"
      assert archive["warnings"] == 3
    end

    test "a file whose later part is damaged is kept in part and listed", ctx do
      bytes = :crypto.strong_rand_bytes(9 * @mib)
      att = v2!(ctx.user, ctx.vault, "video.bin", bytes)
      {:ok, sealed} = InMemory.get(att.storage_key)
      size = byte_size(sealed) - 1
      <<head::binary-size(^size), last>> = sealed
      {:ok, _} = InMemory.put(att.storage_key, <<head::binary, Bitwise.bxor(last, 1)>>)

      [archive] = run!(ctx.user)
      files = files(archive)

      assert files["video.bin"] == binary_part(bytes, 0, 8 * @mib)
      assert files[@warnings] =~ "File: video.bin (could only be read in part"
    end

    test "storage being down is not 'unreadable': the attempt ends, nothing stays open", ctx do
      insert_note!(ctx.user, ctx.vault, %{path: "N.md", content: "n"})
      v1_attachment!(ctx.user, ctx.vault, "a.png", "bytes")
      HookedStorage.install()
      HookedStorage.hook({:get, 1}, fn _ -> {:error, {:http_error, 503, "SlowDown"}} end)

      export = export!(ctx.user)
      assert_raise InterruptedError, fn -> Streamer.run(export, []) end
      Repo.delete!(export, skip_tenant_check: true)
      assert open_uploads() == []
      assert stored_keys() == []

      # The last attempt takes what it can get.
      [archive] = run!(ctx.user, last?: true)
      assert %{"N.md" => "n", @warnings => warnings} = files(archive)
      assert warnings =~ "File: a.png"
    end

    test "a key that stops loading ends the attempt, the last one too, and is never a warning",
         ctx do
      for n <- 1..2, do: v1_attachment!(ctx.user, ctx.vault, "#{n}.png", "bytes")
      HookedStorage.install()

      # The first file's bytes are read, then the key service goes away.
      HookedStorage.hook({:get, 1}, fn _ ->
        HookedStorage.unhook({:get, 1})
        Engram.StalledDekLoad.stall!(ctx.user.id)
        :pass
      end)

      export = export!(ctx.user)
      error = assert_raise InterruptedError, fn -> Streamer.run(export, last?: true) end
      assert {:key, _} = error.reason
      assert stored_keys() == []
      assert open_uploads() == []
    end

    test "a key that no longer opens is a fault, not damage in every note", ctx do
      for n <- 1..3, do: insert_note!(ctx.user, ctx.vault, %{path: "#{n}.md", content: "n"})

      ctx.user
      |> Ecto.Changeset.change(encrypted_dek: :crypto.strong_rand_bytes(60))
      |> Repo.update!(skip_tenant_check: true)

      :ok = Engram.Crypto.DekCache.invalidate(ctx.user.id)
      export = export!(ctx.user)
      error = assert_raise InterruptedError, fn -> Streamer.run(export, last?: true) end
      assert {:key, _} = error.reason
    end

    test "a stored path with broken bytes is still listed", ctx do
      lost = v1_attachment!(ctx.user, ctx.vault, "lost.png", "bytes")
      :ok = InMemory.delete(lost.storage_key)
      {:ok, dek} = Engram.Crypto.get_dek(ctx.user)
      aad = Engram.Crypto.aad_for_row(:attachments, :path, lost.id)
      {ct, nonce} = Engram.Crypto.Envelope.encrypt("lo" <> <<0xFF>> <> "st.png", dek, aad)

      Repo.query!(
        "UPDATE attachments SET path_ciphertext = $1, path_nonce = $2, dek_version = 2 WHERE id = $3",
        [ct, nonce, Ecto.UUID.dump!(lost.id)]
      )

      [archive] = run!(ctx.user)
      assert files(archive)[@warnings] =~ "File: lo"
      assert files(archive)[@warnings] =~ "st.png"
    end

    test "a blip is retried within the attempt", ctx do
      v1_attachment!(ctx.user, ctx.vault, "a.png", "bytes")
      HookedStorage.install()
      blips = :counters.new(1, [])

      HookedStorage.hook({:get, 1}, fn _ ->
        :counters.add(blips, 1, 1)
        if :counters.get(blips, 1) <= 2, do: {:error, :timeout}, else: :pass
      end)

      [archive] = run!(ctx.user)
      assert files(archive) == %{"a.png" => "bytes"}
    end
  end

  describe "storage" do
    test "a type that is compressed already is stored as it is, the rest is deflated", ctx do
      bytes = String.duplicate("a", 100_000)
      size = fn archives -> hd(archives)["size_bytes"] end

      for path <- ["a.jpg", "b.mp4", "c.pdf", "d.zip"] do
        v1_attachment!(ctx.user, ctx.vault, path, bytes)
        assert run!(ctx.user) |> size.() > 100_000, path
        assert files(hd(run!(ctx.user))) == %{path => bytes}
        _ = Engram.Attachments.delete_attachment(ctx.user, ctx.vault, path)
      end

      for path <- ["a.svg", "b.txt", "c.wav"],
          do: v1_attachment!(ctx.user, ctx.vault, path, bytes)

      assert run!(ctx.user) |> size.() < 10_000
    end

    test "goes to the export bucket when there is one, and only there", ctx do
      put_bucket("exports-only")
      insert_note!(ctx.user, ctx.vault, %{path: "N.md", content: "n"})

      [archive] = run!(ctx.user)

      assert archive["bucket"] == "exports-only"
      assert stored_keys() == ["@exports-only/" <> archive["key"]]
      assert files(archive) == %{"N.md" => "n"}

      # The setting changed since: the archive is still found where it is.
      put_bucket(nil)
      assert files(archive) == %{"N.md" => "n"}
      assert :ok = Store.delete(archive)
      assert stored_keys() == []
    end

    test "the zip64 layout holds the same files", ctx do
      insert_note!(ctx.user, ctx.vault, %{path: "N.md", content: "n"})
      [archive] = run!(ctx.user, zip64: true)

      assert files(archive) == %{"N.md" => "n"}
      # The zip64 end-of-directory record is there, and not in a small zip.
      signature = <<0x06064B50::little-32>>
      assert :binary.match(ExportZip.bytes(archive), signature) != :nomatch
      [plain] = run!(ctx.user)
      assert :binary.match(ExportZip.bytes(plain), signature) == :nomatch
    end

    test "a vault larger than any part never sits in memory", ctx do
      bytes = :crypto.strong_rand_bytes(60 * @mib)
      att = v2!(ctx.user, ctx.vault, "big.bin", bytes)
      # The in-memory store hands out slices of this object: not the export's.
      {:ok, sealed} = InMemory.get(att.storage_key)
      parent = self()
      HookedStorage.install()

      HookedStorage.hook({:upload_part, 4}, fn [_, _, n, part] ->
        skip = MapSet.new([sealed_id(sealed)])
        send(parent, {:part, n, byte_size(part), HeldBinaries.bytes(parent, skip)})
        :pass
      end)

      {:ok, archives, _} = Streamer.run(export!(ctx.user), [])
      assert [%{"size_bytes" => size}] = archives
      assert size > 59 * @mib

      sizes = for {n, len, _held} <- drain_parts(), do: {n, len}
      assert length(sizes) >= 4
      held = Process.get(:held)
      # The test itself holds `bytes`: 60 MiB. On top: a part, its buffer and
      # the segment being zipped.
      assert Enum.max(held) - 60 * @mib < 40 * @mib
    end

    test "Postgres storage: numbered chunks, read back and deleted whole", ctx do
      insert_note!(ctx.user, ctx.vault, %{path: "N.md", content: "n"})
      prev = Application.get_env(:engram, :storage)
      Application.put_env(:engram, :storage, Engram.Storage.Database)
      on_exit(fn -> Application.put_env(:engram, :storage, prev) end)

      {:ok, _} =
        Engram.Attachments.upsert_attachment(ctx.user, ctx.vault, %{
          path: "big.bin",
          content: :crypto.strong_rand_bytes(9 * @mib)
        })

      [archive] = run!(ctx.user)

      assert archive["chunks"] == 2
      assert %{"N.md" => "n", "big.bin" => _} = files(archive)
      refute Store.presign?()

      count = fn ->
        Repo.query!("SELECT count(*) FROM storage_objects WHERE storage_key LIKE 'exports/%'").rows
      end

      assert count.() == [[2]]
      assert :ok = Store.delete(archive)
      assert count.() == [[0]]
    end
  end

  defp sealed_id(sealed) do
    # The id of the refc binary behind `sealed`, as `Process.info` names it.
    size = byte_size(sealed)
    {:binary, refs} = Process.info(self(), :binary)
    Enum.find_value(refs, fn {id, len, _} -> if len == size, do: id end)
  end

  defp drain_parts(acc \\ []) do
    receive do
      {:part, n, len, held} ->
        Process.put(:held, [held | Process.get(:held, [])])
        drain_parts([{n, len, held} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
