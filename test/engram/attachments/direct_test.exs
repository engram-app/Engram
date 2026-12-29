defmodule Engram.Attachments.DirectTest do
  @moduledoc """
  Direct-to-S3 client-sealed attachments, backend part 2 (#2896, spec
  2026-12-09 sections 5, 6 and 10). The client side is played here: it
  seals format v2 segments under its own file key and upload id, PUTs them
  through the presigned URLs (`InMemory.put_presigned/2` refuses a body
  whose length or SHA-256 differs from the signed one, as S3 does) and
  completes with its plaintext digest.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Mox, only: [stub: 3, stub_with: 2]

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Direct
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Upload
  alias Engram.Attachments.Uploads
  alias Engram.Attachments.Verify
  alias Engram.Billing.OverrideCache
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage.InMemory
  alias Engram.Workers.VerifyAttachment

  @mib 1024 * 1024
  @part 8 * @mib

  setup do
    ServiceConfig.put_override(:direct_attachments, true)
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    insert(:user_limit_override, user: user, key: "max_file_bytes", value: %{"v" => 100 * @mib})
    vault = Engram.Fixtures.insert_vault!(user, "Direct")
    %{user: user, vault: vault}
  end

  # ── The client ─────────────────────────────────────────────────────

  # A file sealed the way a client does: its own key and upload id.
  defp sealed(bytes, opts \\ []) do
    key = Keyword.get(opts, :key, SegmentedCipher.new_file_key())
    id = Keyword.get(opts, :id, Ecto.UUID.generate())
    seal_key = Keyword.get(opts, :seal_key, key)
    {:ok, ps, count} = SegmentedCipher.layout(byte_size(bytes))

    parts =
      for i <- 0..(count - 1) do
        plain =
          if byte_size(bytes) == 0,
            do: "",
            else: binary_part(bytes, i * ps, min(ps, byte_size(bytes) - i * ps))

        SegmentedCipher.seal_segment(plain, seal_key, id, i, count)
      end

    %{
      id: id,
      key: key,
      parts: parts,
      size: byte_size(bytes),
      digest: SegmentedCipher.plaintext_digest([bytes])
    }
  end

  defp item(file, path, extra \\ %{}) do
    Map.merge(
      %{
        "client_upload_id" => file.id,
        "path" => path,
        "size_bytes" => file.size,
        "mtime" => 1.0,
        "file_key" => Base.encode64(file.key),
        "part_sha256" => Enum.map(file.parts, &b64sum/1)
      },
      extra
    )
  end

  defp b64sum(part), do: Base.encode64(:crypto.hash(:sha256, part))

  defp start!(user, vault, file, path) do
    assert {:ok, [{:ok, session}]} = Direct.start(user, vault, [item(file, path)])
    session
  end

  defp put_all!(session, file) do
    for %{n: n, url: url} <- session.urls do
      assert {:ok, _etag} = InMemory.put_presigned(url, Enum.at(file.parts, n - 1))
    end

    :ok
  end

  defp complete(user, vault, file, extra \\ %{}) do
    {:ok, [result]} =
      Direct.complete(user, vault, [
        Map.merge(
          %{"upload_id" => file.id, "plaintext_digest" => Base.encode64(file.digest)},
          extra
        )
      ])

    result
  end

  defp upload!(user, vault, path, bytes, opts \\ []) do
    file = sealed(bytes, opts)
    session = start!(user, vault, file, path)
    :ok = put_all!(session, file)
    assert {:ok, %Attachment{} = att} = complete(user, vault, file)
    {file, raw(att.id)}
  end

  defp raw(id), do: Repo.get!(Attachment, id, skip_tenant_check: true)
  defp session(id), do: Repo.get(Upload, id, skip_tenant_check: true)

  defp run_verify(att) do
    %Ecto.Changeset{changes: %{args: args}} = Verify.job(att)
    perform_job(VerifyAttachment, Map.new(args, fn {k, v} -> {to_string(k), v} end))
  end

  defp data_versions(key) do
    {:ok, entries, _} = InMemory.list_versions(key, [])
    Enum.reject(entries, & &1.delete_marker?)
  end

  defp set!(%Attachment{id: id}, set) do
    {1, _} =
      Repo.update_all(from(a in Attachment, where: a.id == ^id), [set: set],
        skip_tenant_check: true
      )

    raw(id)
  end

  # ── Start ──────────────────────────────────────────────────────────

  describe "start" do
    test "presigns each part with its SHA-256 and exact sealed length signed in",
         %{user: user, vault: vault} do
      file = sealed(:crypto.strong_rand_bytes(@part + 10))
      session = start!(user, vault, file, "v/clip.mp4")

      assert session.upload_id == file.id
      assert session.part_count == 2
      assert [%{n: 1, url: u1}, %{n: 2, url: u2}] = session.urls

      # S3 refuses a body of another length or another digest.
      [p1, p2] = file.parts
      assert {:error, :signature_does_not_match} = InMemory.put_presigned(u2, p2 <> "x")

      assert {:error, :bad_digest} =
               InMemory.put_presigned(u2, p1 |> binary_part(0, byte_size(p2)))

      assert {:ok, _} = InMemory.put_presigned(u1, p1)

      up = session(file.id)
      assert up.direct
      # Never the client's id: a fresh server UUID.
      refute up.storage_key =~ file.id
    end

    test "a 0-byte file is one part holding one 28-byte segment", %{user: user, vault: vault} do
      file = sealed("")
      session = start!(user, vault, file, "empty.txt")
      assert session.part_count == 1
      assert [%{n: 1, url: url}] = session.urls
      assert byte_size(hd(file.parts)) == 28
      assert {:ok, _} = InMemory.put_presigned(url, hd(file.parts))
    end

    test "a retry with the same id and params returns the same session, others conflict",
         %{user: user, vault: vault} do
      file = sealed("hello")
      first = start!(user, vault, file, "a.txt")
      again = start!(user, vault, file, "a.txt")
      assert again.upload_id == first.upload_id

      assert Repo.aggregate(from(u in Upload, where: u.id == ^file.id), :count,
               skip_tenant_check: true
             ) == 1

      other_key = %{file | key: SegmentedCipher.new_file_key()}

      assert {:ok, [{:error, :upload_id_conflict}]} =
               Direct.start(user, vault, [item(other_key, "a.txt")])

      assert {:ok, [{:error, :upload_id_conflict}]} =
               Direct.start(user, vault, [item(file, "b.txt")])
    end

    test "an id held by another user's session conflicts", %{user: user, vault: vault} do
      file = sealed("hello")
      start!(user, vault, file, "a.txt")

      {:ok, other} = Engram.Fixtures.user_with_dek_fixture()
      insert(:subscription, user: other, tier: "pro", status: "active")
      other_vault = Engram.Fixtures.insert_vault!(other, "Other")

      assert {:ok, [{:error, :upload_id_conflict}]} =
               Direct.start(other, other_vault, [item(file, "a.txt")])
    end

    test "a retry on an assembled session answers assembled and no URL; part-urls refuses",
         %{user: user, vault: vault} do
      file = sealed("hello")
      session = start!(user, vault, file, "a.txt")
      :ok = put_all!(session, file)
      assemble_only!(user, vault, file)

      assert {:ok, [{:assembled, id}]} = Direct.start(user, vault, [item(file, "a.txt")])
      assert id == file.id

      assert {:error, {:not_open, true}} =
               Direct.part_urls(user, vault, file.id, [
                 %{"n" => 1, "sha256" => b64sum(hd(file.parts))}
               ])
    end

    test "a retry on a completed session returns the committed row and no URL",
         %{user: user, vault: vault} do
      {file, att} = upload!(user, vault, "a.txt", "hello")

      assert {:ok, [{:committed, %Attachment{id: id}}]} =
               Direct.start(user, vault, [item(file, "a.txt")])

      assert id == att.id
    end

    test "an id whose completed session expired never touches the live object",
         %{user: user, vault: vault} do
      {file, att} = upload!(user, vault, "a.txt", "hello")
      :ok = Uploads.expire(session(file.id))
      assert session(file.id) == nil

      # The old id passes the unique index again, but gets a fresh key.
      again = start!(user, vault, file, "a.txt")
      refute session(again.upload_id).storage_key == att.storage_key
      :ok = Uploads.abort(user, vault, again.upload_id)
      assert {:ok, _} = InMemory.get(att.storage_key)
    end

    test "a path whose live row failed its read-back is refused until a server write heals it",
         %{user: user, vault: vault} do
      {_file, att} = upload!(user, vault, "a.png", "bytes")
      set!(att, verified: false, verify_failure: :hash_mismatch)

      file = sealed("bytes")

      assert {:ok, [{:error, :direct_refused_unverified}]} =
               Direct.start(user, vault, [item(file, "a.png")])

      {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "a.png", content: "bytes"})
      assert raw(att.id).verified == true
      assert {:ok, [{:ok, _}]} = Direct.start(user, vault, [item(file, "a.png")])
    end

    test "kill switch: with the flag off start refuses every file, open sessions still finish",
         %{user: user, vault: vault} do
      file = sealed("hello")
      session = start!(user, vault, file, "a.txt")

      ServiceConfig.put_override(:direct_attachments, false)
      refute Direct.enabled?()

      assert {:ok, [{:error, :via_server}]} =
               Direct.start(user, vault, [item(sealed("x"), "b.txt")])

      assert {:ok, %{urls: [_]}} =
               Direct.part_urls(user, vault, file.id, [
                 %{"n" => 1, "sha256" => b64sum(hd(file.parts))}
               ])

      :ok = put_all!(session, file)
      assert {:ok, %Attachment{}} = complete(user, vault, file)
      assert {:ok, [:via_server]} = Direct.download_targets(user, vault, {:paths, ["a.txt"]})
    end

    test "rotation drain: start is refused, a started session still finishes (M-2)",
         %{user: user, vault: vault} do
      file = sealed("hello")
      session = start!(user, vault, file, "a.txt")
      set_requested_at!(user, DateTime.add(DateTime.utc_now(), -11 * 60))

      assert {:error, :rotation_draining} =
               Direct.start(user, vault, [item(sealed("x"), "b.txt")])

      assert {:ok, _} =
               Direct.part_urls(user, vault, file.id, [
                 %{"n" => 1, "sha256" => b64sum(hd(file.parts))}
               ])

      :ok = put_all!(session, file)
      assert {:ok, %Attachment{}} = complete(user, vault, file)

      # A deferral older than 16 hours lapsed: nothing is refused.
      set_requested_at!(user, DateTime.add(DateTime.utc_now(), -17 * 3600))
      assert {:ok, [{:ok, _}]} = Direct.start(user, vault, [item(sealed("x"), "b.txt")])
    end

    test "a rotation holding the user refuses start", %{user: user, vault: vault} do
      lock!(user)

      assert {:error, :rotation_in_progress} =
               Direct.start(user, vault, [item(sealed("x"), "b.txt")])
    end

    test "a reserved path is refused per file, like every write", %{user: user, vault: vault} do
      assert {:ok, [{:error, :invalid_path}, {:ok, _}]} =
               Direct.start(user, vault, [
                 item(sealed("x"), ".obsidian/plugins/x.js"),
                 item(sealed("y"), "ok.txt")
               ])
    end

    test "batch bounds: 50 files and 64 MiB of sealed parts", %{user: user, vault: vault} do
      files = for i <- 1..51, do: item(sealed("f#{i}"), "f#{i}.txt")
      assert {:error, :too_many_files} = Direct.start(user, vault, files)

      # Nine full parts are past 64 MiB once sealed.
      big = %{
        "client_upload_id" => Ecto.UUID.generate(),
        "path" => "big.bin",
        "size_bytes" => 9 * @part,
        "file_key" => Base.encode64(SegmentedCipher.new_file_key()),
        "part_sha256" => List.duplicate(Base.encode64(:crypto.hash(:sha256, "x")), 9)
      }

      assert {:error, :batch_too_large} = Direct.start(user, vault, [big])
    end

    test "a 50-file direct batch open never makes a chunked start too_many_uploads",
         %{user: user, vault: vault} do
      items = for i <- 1..50, do: item(sealed("f#{i}"), "f#{i}.txt")
      assert {:ok, results} = Direct.start(user, vault, items)
      assert Enum.all?(results, &match?({:ok, _}, &1))

      assert {:ok, _} = Uploads.start(user, vault, %{"path" => "c.bin", "size_bytes" => 10})
    end

    test "abort before fallback frees the direct session's declared bytes",
         %{user: user, vault: vault} do
      insert(:user_limit_override,
        user: user,
        key: "attachment_bytes_cap",
        value: %{"v" => 30 * @mib}
      )

      file = %{sealed("") | size: 20 * @mib, parts: []}

      assert {:ok, [{:ok, _}]} =
               Direct.start(user, vault, [item(file, "big.bin", %{"part_sha256" => []})])

      assert {:error, {:storage_cap_reached, _, _}} =
               Uploads.start(user, vault, %{"path" => "big.bin", "size_bytes" => 20 * @mib})

      :ok = Uploads.abort(user, vault, file.id)

      assert {:ok, _} =
               Uploads.start(user, vault, %{"path" => "big.bin", "size_bytes" => 20 * @mib})
    end
  end

  # ── Part URLs ──────────────────────────────────────────────────────

  describe "part-urls" do
    test "presigns more parts and keeps the session alive", %{user: user, vault: vault} do
      file = sealed(:crypto.strong_rand_bytes(@part + 10))

      {:ok, [{:ok, %{urls: []}}]} =
        Direct.start(user, vault, [item(file, "v.bin", %{"part_sha256" => []})])

      old = DateTime.add(DateTime.utc_now(:second), -3600)

      {1, _} =
        Repo.update_all(from(u in Upload, where: u.id == ^file.id), [set: [updated_at: old]],
          skip_tenant_check: true
        )

      parts = for {p, n} <- Enum.with_index(file.parts, 1), do: %{"n" => n, "sha256" => b64sum(p)}
      assert {:ok, session} = Direct.part_urls(user, vault, file.id, parts)
      assert DateTime.compare(session(file.id).updated_at, old) == :gt

      :ok = put_all!(session, file)
      assert {:ok, %Attachment{}} = complete(user, vault, file)
    end

    test "refuses a session older than 6 days and a part outside it", %{user: user, vault: vault} do
      file = sealed("hello")
      start!(user, vault, file, "a.txt")
      part = [%{"n" => 1, "sha256" => b64sum(hd(file.parts))}]

      assert {:error, :bad_part_number} =
               Direct.part_urls(user, vault, file.id, [%{"n" => 2, "sha256" => b64sum("x")}])

      old = DateTime.add(DateTime.utc_now(:second), -7 * 86_400)

      {1, _} =
        Repo.update_all(from(u in Upload, where: u.id == ^file.id), [set: [inserted_at: old]],
          skip_tenant_check: true
        )

      assert {:error, :upload_too_old} = Direct.part_urls(user, vault, file.id, part)
    end

    test "a retried start of a session older than 6 days gets no URLs either",
         %{user: user, vault: vault} do
      file = sealed("hello")
      start!(user, vault, file, "a.txt")
      old = DateTime.add(DateTime.utc_now(:second), -7 * 86_400)

      {1, _} =
        Repo.update_all(from(u in Upload, where: u.id == ^file.id), [set: [inserted_at: old]],
          skip_tenant_check: true
        )

      # The bucket aborts it at 7 days: a replay must not hand out part URLs
      # that part-urls itself refuses.
      assert {:ok, [{:error, :upload_too_old}]} =
               Direct.start(user, vault, [item(file, "a.txt")])
    end

    test "a chunked (server-route) session is not a direct one", %{user: user, vault: vault} do
      {:ok, up} = Uploads.start(user, vault, %{"path" => "c.bin", "size_bytes" => 10})

      assert {:error, :not_found} =
               Direct.part_urls(user, vault, up.id, [%{"n" => 1, "sha256" => b64sum("x")}])
    end
  end

  # ── Complete ───────────────────────────────────────────────────────

  describe "complete" do
    test "commits the row pending with its job in the transaction, and no broadcast",
         %{user: user, vault: vault} do
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")
      {file, att} = upload!(user, vault, "a.png", :crypto.strong_rand_bytes(5000))

      # Key presence: asserted on the row, not through a reader.
      assert att.verified == nil
      assert att.verify_requested_at
      assert att.verify_reenqueues == 0
      assert att.upload_id == file.id
      assert is_binary(att.storage_version_id)
      assert att.storage_key_fp == Attachments.key_fp(att.storage_key)

      assert_enqueued(
        worker: VerifyAttachment,
        args: %{"attachment_id" => att.id, "storage_key" => att.storage_key}
      )

      refute_receive %Phoenix.Socket.Broadcast{payload: %{"event_type" => "upsert"}}, 50

      assert {:error, :verify_pending} = Attachments.servable(att)
      assert session(file.id).completed_at
    end

    test "the read-back verifies a correct client seal and announces it", %{
      user: user,
      vault: vault
    } do
      bytes = :crypto.strong_rand_bytes(@part + 10)
      {_file, att} = upload!(user, vault, "v.bin", bytes)
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

      assert :ok = run_verify(att)
      assert raw(att.id).verified == true

      assert_receive %Phoenix.Socket.Broadcast{
        payload: %{"event_type" => "upsert", "path" => "v.bin"}
      }

      {:ok, loaded} = Attachments.get_attachment(user, vault, "v.bin")
      assert collect(loaded) == bytes
    end

    test "a part sealed with another key fails the read-back; the same bytes then write again",
         %{user: user, vault: vault} do
      {file, att} =
        upload!(user, vault, "a.png", "bytes", seal_key: SegmentedCipher.new_file_key())

      assert :ok = run_verify(att)

      row = raw(att.id)
      assert row.verified == false
      assert row.verify_failure == :open_failed
      # The claimed hash is kept.
      assert row.content_hash == att.content_hash

      # A server-route upload of the same bytes is a write, not an adopt.
      {:ok, healed} =
        Attachments.upsert_attachment(user, vault, %{path: "a.png", content: "bytes"})

      healed = raw(healed.id)
      assert healed.verified == true
      refute healed.storage_key == row.storage_key
      _ = file
    end

    test "0 bytes through both routes: one 28-byte segment, opens to empty, same content_hash",
         %{user: user, vault: vault} do
      {_file, att} = upload!(user, vault, "empty.txt", "")
      assert att.segment_count == 1
      assert {:ok, blob} = InMemory.get(att.storage_key)
      assert byte_size(blob) == 28
      assert :ok = run_verify(att)

      {:ok, server} =
        Attachments.upsert_attachment(user, vault, %{path: "empty2.txt", content: ""})

      assert server.content_hash == att.content_hash

      {:ok, loaded} = Attachments.get_attachment(user, vault, "empty.txt")
      assert collect(loaded) == ""
    end

    test "the same file through the server route and the direct route hashes the same",
         %{user: user, vault: vault} do
      bytes = :crypto.strong_rand_bytes(@part + 3)
      {_file, direct} = upload!(user, vault, "d.bin", bytes)
      {:ok, server} = Attachments.upsert_attachment(user, vault, %{path: "s.bin", content: bytes})
      assert direct.content_hash == server.content_hash
    end

    test "a missing part is retryable: the session and the other parts are kept",
         %{user: user, vault: vault} do
      file = sealed(:crypto.strong_rand_bytes(@part + 10))
      session = start!(user, vault, file, "v.bin")
      [%{url: u1}, %{url: u2}] = session.urls
      {:ok, _} = InMemory.put_presigned(u1, Enum.at(file.parts, 0))

      assert {:error, {:missing_parts, [2]}} = complete(user, vault, file)
      assert session(file.id)

      {:ok, _} = InMemory.put_presigned(u2, Enum.at(file.parts, 1))
      assert {:ok, %Attachment{}} = complete(user, vault, file)
    end

    test "a rotation mid-flight is retryable and keeps the multipart upload",
         %{user: user, vault: vault} do
      file = sealed("hello")
      session = start!(user, vault, file, "a.txt")
      :ok = put_all!(session, file)

      lock!(user)
      assert {:error, {:rotation_in_progress, false}} = complete(user, vault, file)

      assert {:ok, [_], _} =
               InMemory.list_parts(
                 session(file.id).storage_key,
                 session(file.id).s3_upload_id,
                 []
               )

      unlock!(user)
      assert {:ok, %Attachment{}} = complete(user, vault, file)
    end

    test "a part of the wrong size drops the session and leaves no object version",
         %{user: user, vault: vault} do
      file = sealed(:crypto.strong_rand_bytes(@part + 10))
      start!(user, vault, file, "v.bin")
      up = session(file.id)
      {:ok, _} = InMemory.upload_part(up.storage_key, up.s3_upload_id, 1, Enum.at(file.parts, 0))
      {:ok, _} = InMemory.upload_part(up.storage_key, up.s3_upload_id, 2, "short")

      assert {:error, :bad_part_size} = complete(user, vault, file)
      assert session(file.id) == nil
      assert data_versions(up.storage_key) == []
      assert {:error, :no_such_upload} = InMemory.list_parts(up.storage_key, up.s3_upload_id, [])
    end

    test "over quota at complete drops the session, no version", %{user: user, vault: vault} do
      file = sealed(String.duplicate("a", 1000))
      session = start!(user, vault, file, "a.txt")
      :ok = put_all!(session, file)
      up = session(file.id)

      insert(:user_limit_override, user: user, key: "attachment_bytes_cap", value: %{"v" => 10})
      OverrideCache.evict(user.id)
      assert {:error, {:storage_cap_reached, _, 10}} = complete(user, vault, file)
      assert session(file.id) == nil
      assert data_versions(up.storage_key) == []
    end

    test "at the folder limit a new folder's file is refused, the rest of the batch opens",
         %{user: user, vault: vault} do
      insert(:user_limit_override, user: user, key: "folders_cap", value: %{"v" => 0})
      OverrideCache.evict(user.id)

      assert {:ok, [{:error, {:folders_cap_reached, 0, 0}}, {:ok, _}]} =
               Direct.start(user, vault, [
                 item(sealed("a"), "new/a.txt"),
                 item(sealed("b"), "b.txt")
               ])
    end

    test "the folder limit reached before complete drops the session, no version",
         %{user: user, vault: vault} do
      file = sealed("abc")
      session = start!(user, vault, file, "new/a.txt")
      :ok = put_all!(session, file)
      up = session(file.id)
      insert(:user_limit_override, user: user, key: "folders_cap", value: %{"v" => 0})
      OverrideCache.evict(user.id)

      assert {:error, {:folders_cap_reached, 0, 0}} = complete(user, vault, file)
      assert session(file.id) == nil
      assert data_versions(up.storage_key) == []
    end

    test "a session whose path will not open is kept for the retry", ctx do
      file = sealed("abc")
      session = start!(ctx.user, ctx.vault, file, "new/a.txt")
      :ok = put_all!(session, file)

      Repo.update_all(
        from(u in Engram.Attachments.Upload, where: u.id == ^file.id),
        [set: [path_ciphertext: :crypto.strong_rand_bytes(32)]],
        skip_tenant_check: true
      )

      assert {:error, _} = complete(ctx.user, ctx.vault, file)
      assert session(file.id)
    end

    test "a live row whose read-back failed is refused before S3, no version",
         %{user: user, vault: vault} do
      {_old, att} = upload!(user, vault, "a.png", "one")
      file = sealed("two")
      session = start!(user, vault, file, "a.png")
      :ok = put_all!(session, file)
      up = session(file.id)

      set!(att, verified: false, verify_failure: :open_failed)
      assert {:error, :direct_refused_unverified} = complete(user, vault, file)
      assert session(file.id) == nil
      assert data_versions(up.storage_key) == []
      assert raw(att.id).verified == false
    end

    test "an assembled retry is refused after lock_seq! when a verdict failed the row meanwhile; no job",
         %{user: user, vault: vault} do
      {_old, att} = upload!(user, vault, "a.png", "one")
      :ok = run_verify(att)
      file = sealed("two")
      session = start!(user, vault, file, "a.png")
      :ok = put_all!(session, file)
      assemble_only!(user, vault, file)

      # The verdict lands after the pre-S3 checks (skipped on the retry).
      set!(att, verified: false, verify_failure: :hash_mismatch)
      jobs_before = all_enqueued(worker: VerifyAttachment)

      assert {:error, :direct_refused_unverified} = complete(user, vault, file)
      assert raw(att.id).verified == false
      assert session(file.id) == nil
      # Transactional enqueue: the rolled-back commit left no job.
      assert all_enqueued(worker: VerifyAttachment) == jobs_before
    end

    test "an identical upload is adopted before S3 assembles: no version, no seq, no job",
         %{user: user, vault: vault} do
      bytes = "same bytes"
      {first, att} = upload!(user, vault, "a.png", bytes)
      jobs_before = all_enqueued(worker: VerifyAttachment)

      file = sealed(bytes, key: first.key)
      session = start!(user, vault, file, "a.png")
      :ok = put_all!(session, file)
      up = session(file.id)

      assert {:ok, %Attachment{id: id}} = complete(user, vault, file)
      assert id == att.id
      assert raw(att.id).seq == att.seq
      assert data_versions(up.storage_key) == []
      assert {:error, :no_such_upload} = InMemory.list_parts(up.storage_key, up.s3_upload_id, [])
      assert all_enqueued(worker: VerifyAttachment) == jobs_before
      assert session(file.id).completed_at
    end

    test "a crash between S3's complete and the marker: the retry HEADs and commits",
         %{user: user, vault: vault} do
      file = sealed("hello")
      session = start!(user, vault, file, "a.txt")
      :ok = put_all!(session, file)
      up = session(file.id)
      {:ok, parts, nil} = InMemory.list_parts(up.storage_key, up.s3_upload_id, [])
      {:ok, _} = InMemory.complete_multipart_upload(up.storage_key, up.s3_upload_id, parts)

      assert {:ok, %Attachment{} = att} = complete(user, vault, file)
      assert raw(att.id).storage_key == up.storage_key
    end

    test "with the multipart upload aborted and no object, the session is dropped",
         %{user: user, vault: vault} do
      file = sealed("hello")
      start!(user, vault, file, "a.txt")
      up = session(file.id)
      :ok = InMemory.abort_multipart_upload(up.storage_key, up.s3_upload_id)

      assert {:error, :upload_gone} = complete(user, vault, file)
      assert session(file.id) == nil
    end

    test "a foreign or unknown upload id is not found", %{user: user, vault: vault} do
      file = sealed("hello")
      start!(user, vault, file, "a.txt")

      {:ok, other} = Engram.Fixtures.user_with_dek_fixture()
      other_vault = Engram.Fixtures.insert_vault!(other, "Other")
      assert {:error, :not_found} = complete(other, other_vault, file)
      assert session(file.id)
    end

    test "more than 10,000 parts in one call is refused before any S3 call",
         %{user: user, vault: vault} do
      ids =
        for _ <- 1..2 do
          file = sealed("x")
          start!(user, vault, file, "#{file.id}.bin")

          {1, _} =
            Repo.update_all(
              from(u in Upload, where: u.id == ^file.id),
              [set: [part_count: 6_000]],
              skip_tenant_check: true
            )

          %{"upload_id" => file.id, "plaintext_digest" => Base.encode64(file.digest)}
        end

      assert {:error, :too_many_parts} = Direct.complete(user, vault, ids)
    end

    test "complete is idempotent once committed", %{user: user, vault: vault} do
      {file, att} = upload!(user, vault, "a.txt", "hello")
      assert {:ok, %Attachment{id: id}} = complete(user, vault, file)
      assert id == att.id
    end

    test "a replayed complete after a later write replaced the row is superseded, not missing",
         %{user: user, vault: vault} do
      {file, _att} = upload!(user, vault, "a.txt", "hello")
      {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "a.txt", content: "newer"})
      assert {:error, :upload_superseded} = complete(user, vault, file)
    end

    test "a complete of a session a terminal refusal dropped is not found",
         %{user: user, vault: vault} do
      file = sealed("hello")
      session = start!(user, vault, file, "a.txt")
      :ok = put_all!(session, file)
      :ok = Uploads.drop(user, vault, session(file.id))
      assert {:error, :not_found} = complete(user, vault, file)
    end

    test "the sweep drops an abandoned session: its multipart upload is aborted, no version",
         %{user: user, vault: vault} do
      file = sealed("hello")
      session = start!(user, vault, file, "a.txt")
      :ok = put_all!(session, file)
      up = session(file.id)

      :ok = Uploads.expire(up)
      assert {:error, :no_such_upload} = InMemory.list_parts(up.storage_key, up.s3_upload_id, [])
      assert data_versions(up.storage_key) == []
      # A replayed part URL after the abort finds no upload.
      assert {:error, :no_such_upload} =
               InMemory.put_presigned(hd(session.urls).url, hd(file.parts))
    end
  end

  # ── Download targets ───────────────────────────────────────────────

  # Engram-obsidian#662: a complete that declares the `content_hash` its edit
  # was made from never replaces a version the device has not seen.
  describe "complete with a base_hash" do
    # Two server versions of a.png, then a direct upload of "mine" made from
    # the first one.
    setup %{user: user, vault: vault} do
      {:ok, v1} = Attachments.upsert_attachment(user, vault, %{path: "a.png", content: "v1"})
      {:ok, v2} = Attachments.upsert_attachment(user, vault, %{path: "a.png", content: "v2"})
      file = sealed("mine")
      session = start!(user, vault, file, "a.png")
      :ok = put_all!(session, file)
      %{h1: v1.content_hash, h2: v2.content_hash, v2: v2, upload: file}
    end

    # Runs `fun` once, right after the first ListParts of `complete` read
    # storage and before any gate looks at the live row.
    defp after_list_parts(fun) do
      prev = Application.get_env(:engram, :storage)
      Application.put_env(:engram, :storage, Engram.MockStorage)
      on_exit(fn -> Application.put_env(:engram, :storage, prev) end)
      stub_with(Engram.MockStorage, InMemory)
      ran = :counters.new(1, [])

      stub(Engram.MockStorage, :list_parts, fn key, upload_id, opts ->
        parts = InMemory.list_parts(key, upload_id, opts)

        if :counters.get(ran, 1) == 0 do
          :counters.add(ran, 1, 1)
          fun.()
        end

        parts
      end)
    end

    test "a stale one is refused before S3 assembles, the session kept", ctx do
      %{user: user, vault: vault, upload: file, h1: h1, h2: h2, v2: v2} = ctx
      before = raw(v2.id)
      up = session(file.id)

      assert {:error, {:stale_base, live}} = complete(user, vault, file, %{"base_hash" => h1})
      assert {live.id, live.content_hash, live.path} == {v2.id, h2, "a.png"}

      # The live row and its bytes are untouched, and no object was written.
      assert raw(v2.id) == before
      assert InMemory.exists?(before.storage_key)
      assert data_versions(up.storage_key) == []
      assert {:ok, [_], _} = InMemory.list_parts(up.storage_key, up.s3_upload_id, [])

      # The client may still complete it over the version it has now seen.
      assert {:ok, %Attachment{}} = complete(user, vault, file, %{"base_hash" => h2})
      refute raw(v2.id).content_hash == h2
    end

    test "a stale one on an assembled session is refused under the path lock", ctx do
      %{user: user, vault: vault, upload: file, h1: h1, h2: h2, v2: v2} = ctx
      before = raw(v2.id)
      # An assembled session skips the pre-S3 checks: only the commit's holds.
      assemble_only!(user, vault, file)

      assert {:error, {:stale_base, live}} = complete(user, vault, file, %{"base_hash" => h1})
      assert live.content_hash == h2
      assert raw(v2.id) == before
      assert InMemory.exists?(before.storage_key)
      refute session(file.id).completed_at

      assert {:ok, %Attachment{}} = complete(user, vault, file, %{"base_hash" => h2})
    end

    test "the current one commits, in any letter case", ctx do
      %{user: user, vault: vault, upload: file, h2: h2, v2: v2} = ctx

      assert {:ok, %Attachment{id: id}} =
               complete(user, vault, file, %{"base_hash" => String.upcase(h2)})

      assert id == v2.id
      refute raw(id).content_hash == h2
    end

    test "none sent, null or empty: the last write wins, as before", ctx do
      %{user: user, vault: vault, upload: file, v2: v2} = ctx
      assert {:ok, %Attachment{id: id}} = complete(user, vault, file)
      assert id == v2.id

      for {base, bytes} <- [{nil, "null"}, {"", "empty"}] do
        file = sealed(bytes)
        session = start!(user, vault, file, "a.png")
        :ok = put_all!(session, file)
        assert {:ok, %Attachment{id: ^id}} = complete(user, vault, file, %{"base_hash" => base})
      end
    end

    test "a lost reply: the same session, and a new one with the same bytes, both succeed", ctx do
      %{user: user, vault: vault, upload: file, h2: h2, v2: v2} = ctx
      base = %{"base_hash" => h2}
      assert {:ok, %Attachment{}} = complete(user, vault, file, base)
      written = raw(v2.id)

      assert {:ok, %Attachment{} = again} = complete(user, vault, file, base)
      assert again.content_hash == written.content_hash

      # The client sealed the file again: another key, id and session.
      retry = sealed("mine")
      session = start!(user, vault, retry, "a.png")
      :ok = put_all!(session, retry)
      assert {:ok, %Attachment{} = again} = complete(user, vault, retry, base)
      assert again.content_hash == written.content_hash
      assert raw(v2.id) == written

      # And through the single-request route.
      assert {:ok, %Attachment{} = again} =
               Attachments.upsert_attachment(user, vault, %{
                 path: "a.png",
                 content: "mine",
                 base_hash: h2
               })

      assert again.content_hash == written.content_hash
      assert raw(v2.id) == written
    end

    test "an assembled retry with the same bytes as the live row succeeds", ctx do
      %{user: user, vault: vault, upload: file, h2: h2, v2: v2} = ctx
      assert {:ok, %Attachment{}} = complete(user, vault, file, %{"base_hash" => h2})
      written = raw(v2.id)

      retry = sealed("mine")
      session = start!(user, vault, retry, "a.png")
      :ok = put_all!(session, retry)
      assemble_only!(user, vault, retry)

      assert {:ok, %Attachment{}} = complete(user, vault, retry, %{"base_hash" => h2})
      assert raw(v2.id) == written
    end

    test "a retry whose session committed meanwhile answers its row", ctx do
      %{user: user, vault: vault, upload: file, h2: h2, v2: v2} = ctx
      base = %{"base_hash" => h2}
      after_list_parts(fn -> {:ok, _} = complete(user, vault, file, base) end)

      assert {:ok, %Attachment{id: id}} = complete(user, vault, file, base)
      assert id == v2.id
      assert session(file.id).completed_at
    end

    # The first attempt commits, and another device writes over it, while the
    # retry is in flight: the upload is done, not in conflict.
    test "a retry whose session committed meanwhile is superseded, not a conflict", ctx do
      %{user: user, vault: vault, upload: file, h2: h2, v2: v2} = ctx
      base = %{"base_hash" => h2}

      after_list_parts(fn ->
        assert {:ok, %Attachment{}} = complete(user, vault, file, base)
        {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "a.png", content: "v4"})
      end)

      assert {:error, :upload_superseded} = complete(user, vault, file, base)
      {:ok, v4} = Engram.Fixtures.get_attachment(user, vault, "a.png")
      assert v4.id == v2.id
      assert v4.content == "v4"
    end

    # Across a rotation the incoming hash is keyed by the old DEK and can
    # match nothing, so a stale answer would be a guess.
    test "a rotation that started meanwhile is the answer, not a conflict", ctx do
      %{user: user, vault: vault, upload: file, h1: h1} = ctx
      after_list_parts(fn -> lock!(user) end)

      assert {:error, {:rotation_in_progress, false}} =
               complete(user, vault, file, %{"base_hash" => h1})

      unlock!(user)
      assert {:error, {:stale_base, _}} = complete(user, vault, file, %{"base_hash" => h1})
    end
  end

  describe "download-targets" do
    test "a verified v2 row: a URL pinned to its version and the key that opens it",
         %{user: user, vault: vault} do
      bytes = :crypto.strong_rand_bytes(3000)
      {:ok, att} = Attachments.upsert_attachment(user, vault, %{path: "a.png", content: bytes})
      att = raw(att.id)

      assert {:ok, [{:ok, target}]} = Direct.download_targets(user, vault, {:paths, ["a.png"]})
      assert target.att.storage_version_id == att.storage_version_id
      assert target.url =~ "versionId=#{att.storage_version_id}"

      {:ok, blob} = InMemory.get_presigned(target.url)

      assert {:ok, ^bytes} =
               SegmentedCipher.open_segment(blob, target.file_key, att.upload_id, 0, 1)

      # An overwrite keeps the pinned version readable.
      {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "a.png", content: "new"})
      assert {:ok, ^blob} = InMemory.get_presigned(target.url)
    end

    test "by id too, and a foreign, deleted or unknown item is not found",
         %{user: user, vault: vault} do
      {:ok, att} = Attachments.upsert_attachment(user, vault, %{path: "a.png", content: "x"})
      {:ok, gone} = Attachments.upsert_attachment(user, vault, %{path: "b.png", content: "y"})
      :ok = Attachments.delete_attachment(user, vault, "b.png")

      {:ok, other} = Engram.Fixtures.user_with_dek_fixture()
      other_vault = Engram.Fixtures.insert_vault!(other, "Other")

      {:ok, foreign} =
        Attachments.upsert_attachment(other, other_vault, %{path: "a.png", content: "z"})

      assert {:ok,
              [
                {:ok, %{att: %{id: id}}},
                {:error, :not_found},
                {:error, :not_found},
                {:error, :not_found}
              ]} =
               Direct.download_targets(user, vault, {:ids, [att.id, gone.id, foreign.id, "nope"]})

      assert id == att.id

      assert {:ok, [{:error, :not_found}]} =
               Direct.download_targets(user, vault, {:paths, ["b.png"]})
    end

    test "v1 rows go through the server; pending and failed rows get no URL",
         %{user: user, vault: vault} do
      _v1 = Engram.Fixtures.v1_attachment!(user, vault, "old.png", "old")
      {:ok, p} = Attachments.upsert_attachment(user, vault, %{path: "p.png", content: "p"})
      {:ok, f} = Attachments.upsert_attachment(user, vault, %{path: "f.png", content: "f"})
      set!(p, verified: nil, verify_requested_at: DateTime.utc_now())
      set!(f, verified: false, verify_failure: :open_failed)

      assert {:ok,
              [
                :via_server,
                {:error, :verify_pending},
                {:error, {:unverified, %Attachment{content_hash: h}}}
              ]} =
               Direct.download_targets(user, vault, {:paths, ["old.png", "p.png", "f.png"]})

      assert h == f.content_hash
    end

    test "a row with no trusted version gets one HEAD, and the answer is saved",
         %{user: user, vault: vault} do
      {:ok, att} = Attachments.upsert_attachment(user, vault, %{path: "a.png", content: "x"})
      att = set!(att, storage_version_id: nil, storage_key_fp: nil)

      assert {:ok, [{:ok, target}]} = Direct.download_targets(user, vault, {:paths, ["a.png"]})
      saved = raw(att.id)
      assert is_binary(saved.storage_version_id)
      assert saved.storage_key_fp == Attachments.key_fp(att.storage_key)
      assert target.url =~ "versionId=#{saved.storage_version_id}"
      assert raw(att.id).seq == att.seq
      refute_enqueued(worker: VerifyAttachment)
    end

    test "at most 100 items", %{user: user, vault: vault} do
      paths = for i <- 1..101, do: "f#{i}.png"
      assert {:error, :too_many_files} = Direct.download_targets(user, vault, {:paths, paths})
    end
  end

  test "advertised only to credentials the routes accept" do
    ServiceConfig.put_override(:direct_attachments, true)
    assert Direct.advertised?(nil)
    assert Direct.advertised?(%{"sub" => "u"})
    refute Direct.advertised?(%{"scope" => "mcp"})
    refute Direct.advertised?(%{"gid" => "g"})

    ServiceConfig.put_override(:direct_attachments, false)
    refute Direct.advertised?(nil)
  end

  # ── Helpers ────────────────────────────────────────────────────────

  # S3 assembles the session and the marker is written, then the request
  # stops: what a crash (or a retryable refusal) after step 3 leaves.
  defp assemble_only!(user, vault, file) do
    up = session(file.id)
    {:ok, parts, nil} = InMemory.list_parts(up.storage_key, up.s3_upload_id, [])
    {:ok, version} = InMemory.complete_multipart_upload(up.storage_key, up.s3_upload_id, parts)
    {:ok, _} = Uploads.mark_assembled(user, vault, up, version)
    :ok
  end

  defp lock!(user), do: set_user!(user, dek_rotation_locked_at: DateTime.utc_now())
  defp unlock!(user), do: set_user!(user, dek_rotation_locked_at: nil)
  defp set_requested_at!(user, at), do: set_user!(user, dek_rotation_requested_at: at)

  defp set_user!(user, set) do
    {1, _} =
      Repo.update_all(from(u in Engram.Accounts.User, where: u.id == ^user.id), [set: set],
        skip_tenant_check: true
      )

    Engram.Cache.evict(:user, user.id)
    :ok
  end

  defp collect(%Attachment{content: {:segments, stream}}),
    do: stream |> Enum.map(fn {:ok, b} -> b end) |> IO.iodata_to_binary()

  defp collect(%Attachment{content: bytes}) when is_binary(bytes), do: bytes
end
