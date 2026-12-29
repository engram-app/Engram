defmodule Engram.CryptoTest do
  use Engram.DataCase, async: false
  alias Engram.Crypto
  alias Engram.Crypto.DekCache

  setup do
    DekCache.invalidate_all()
    user = insert(:user)
    {:ok, user: user}
  end

  test "ensure_user_dek provisions a DEK once", %{user: user} do
    {:ok, user1} = Crypto.ensure_user_dek(user)
    assert is_binary(user1.encrypted_dek)
    assert user1.dek_version == 1
    assert user1.key_provider == "local"

    # Idempotent: calling again returns the same wrapped DEK
    {:ok, user2} = Crypto.ensure_user_dek(user1)
    assert user2.encrypted_dek == user1.encrypted_dek
  end

  test "ensure_user_dek does NOT rotate when caller holds a stale struct (encrypted_dek=nil) but DB has a blob",
       %{user: user} do
    # Regression for the data-corruption bug fixed in B.2.6: callers holding
    # a stale user struct (e.g. an in-memory copy fetched before encryption was
    # toggled on) would silently rotate the DEK on every ensure_user_dek call,
    # invalidating every existing ciphertext for the user.
    {:ok, provisioned} = Crypto.ensure_user_dek(user)
    assert is_binary(provisioned.encrypted_dek)
    original_blob = provisioned.encrypted_dek

    # `user` is the original fixture struct, still carrying encrypted_dek=nil.
    assert is_nil(user.encrypted_dek)

    {:ok, after_call} = Crypto.ensure_user_dek(user)

    assert after_call.encrypted_dek == original_blob,
           "stale-struct call rotated the DEK — every existing ciphertext is now unrecoverable"

    assert after_call.dek_version == provisioned.dek_version
    assert after_call.key_provider == provisioned.key_provider
  end

  test "get_dek caches after first unwrap", %{user: user} do
    {:ok, user} = Crypto.ensure_user_dek(user)
    # ensure_user_dek pre-populates the cache; clear it to exercise the unwrap path.
    DekCache.invalidate(user.id)
    assert :miss = DekCache.get(user.id)

    {:ok, dek} = Crypto.get_dek(user)
    assert byte_size(dek) == 32
    assert {:ok, ^dek} = DekCache.get(user.id)
  end

  test "get_dek returns error if no DEK provisioned", %{user: user} do
    assert {:error, :no_dek} = Crypto.get_dek(user)
  end

  describe "aad_for_row/3 (uuid PK rework)" do
    test "produces stable AAD for the same uuid row_id" do
      uuid = "01923a4b-cdef-7000-89ab-cdef01234567"
      aad1 = Crypto.aad_for_row(:notes, :content, uuid)
      aad2 = Crypto.aad_for_row(:notes, :content, uuid)

      assert is_binary(aad1)
      assert aad1 == aad2
    end

    test "distinguishes between different uuids" do
      a = "01923a4b-cdef-7000-89ab-cdef01234567"
      b = "01923a4b-cdef-7000-89ab-cdef01234568"

      refute Crypto.aad_for_row(:notes, :content, a) ==
               Crypto.aad_for_row(:notes, :content, b)
    end

    test "distinguishes between different tables / columns" do
      uuid = "01923a4b-cdef-7000-89ab-cdef01234567"

      refute Crypto.aad_for_row(:notes, :content, uuid) ==
               Crypto.aad_for_row(:vaults, :content, uuid)

      refute Crypto.aad_for_row(:notes, :content, uuid) ==
               Crypto.aad_for_row(:notes, :title, uuid)
    end

    test "encodes uuid as 16 raw bytes, not the string form" do
      uuid = "01923a4b-cdef-7000-89ab-cdef01234567"
      aad = Crypto.aad_for_row(:notes, :content, uuid)

      # "notes" + 0x00 + "content" + 0x00 + 16 bytes = 5 + 1 + 7 + 1 + 16 = 30
      assert byte_size(aad) == 30
      # Tail is the raw 16-byte uuid binary.
      assert binary_part(aad, byte_size(aad) - 16, 16) ==
               elem(Ecto.UUID.dump(uuid), 1)
    end

    test "round-trips: encrypt with uuid-bound AAD decrypts with same AAD" do
      # Pure helper round-trip — no DB user needed. Uses a raw DEK to isolate
      # the AAD wiring from DEK provisioning (which depends on factory PKs
      # that Phases E/F update).
      dek = :crypto.strong_rand_bytes(32)

      uuid = Ecto.UUID.generate()
      plaintext = "secret"
      aad = Crypto.aad_for_row(:notes, :content, uuid)

      {ct, nonce} = Crypto.Envelope.encrypt(plaintext, dek, aad)

      assert {:ok, ^plaintext} = Crypto.Envelope.decrypt(ct, nonce, dek, aad)

      # Wrong AAD (different uuid) must fail.
      wrong_aad = Crypto.aad_for_row(:notes, :content, Ecto.UUID.generate())
      assert :error = Crypto.Envelope.decrypt(ct, nonce, dek, wrong_aad)
    end

    test "raises on non-uuid binary row_id" do
      assert_raise ArgumentError, ~r/canonical UUID string/, fn ->
        Crypto.aad_for_row(:notes, :content, "not-a-uuid")
      end
    end

    test "raises on bigint (integer) row_id — legacy callers must drop coercion" do
      assert_raise ArgumentError, ~r/canonical UUID string/, fn ->
        Crypto.aad_for_row(:notes, :content, Engram.Test.Opaque.opaque(1234))
      end
    end
  end

  # The attachment batch decrypt picks each row's AAD with aad_bound?/1; the
  # per-row path (row_aad/3) must agree on EVERY version, nil included, or
  # a row the per-row path reads fails the batch and drags the whole listing
  # onto the slow path.
  describe "aad_bound?/1" do
    test "matches the per-row decrypt for every dek_version", %{user: user} do
      {:ok, user} = Crypto.ensure_user_dek(user)
      {:ok, dek} = Crypto.get_dek(user)

      for v <- [nil, 1, 2, 3] do
        id = Ecto.UUID.generate()
        aad = if Crypto.aad_bound?(v), do: Crypto.aad_for_row(:attachments, :path, id), else: <<>>
        {ct, nonce} = Engram.Crypto.Envelope.encrypt("p.png", dek, aad)

        att = %Engram.Attachments.Attachment{
          id: id,
          dek_version: v,
          path_ciphertext: ct,
          path_nonce: nonce
        }

        assert {:ok, %{path: "p.png"}} = Crypto.maybe_decrypt_attachment_fields(att, user),
               "dek_version #{inspect(v)}"
      end
    end

    test "nil reads as bound, like row_aad/3's guard" do
      assert Crypto.aad_bound?(nil)
      refute Crypto.aad_bound?(1)
      assert Crypto.aad_bound?(2)
    end

    test "row_aad/3: the bind string for a bound row, empty for legacy or no version" do
      id = Ecto.UUID.generate()
      bound = Crypto.aad_for_row(:notes, :content, id)

      assert Crypto.row_aad(%Engram.Notes.Note{id: id, dek_version: 2}, :notes, :content) == bound

      assert Crypto.row_aad(%Engram.Notes.Note{id: id, dek_version: nil}, :notes, :content) ==
               bound

      assert Crypto.row_aad(%Engram.Notes.Note{id: id, dek_version: 1}, :notes, :content) == <<>>
      assert Crypto.row_aad(%{id: id}, :notes, :content) == <<>>
    end
  end

  describe "encrypt_note_fields/3" do
    test "encrypts content + title with row-id-bound AAD (T3.6)", %{user: user} do
      {:ok, user} = Crypto.ensure_user_dek(user)

      note_id = Ecto.UUID.generate()
      attrs = %{content: "secret", title: "Journal", tags: ["mood"]}
      {:ok, out} = Crypto.encrypt_note_fields(attrs, user, note_id)

      refute Map.has_key?(out, :content)
      refute Map.has_key?(out, :title)
      # Phase B.3+: tags are produced by phase_b_keyword_for only.
      refute Map.has_key?(out, :tags_ciphertext)
      assert is_binary(out.content_ciphertext)
      # content is in the compression policy (format 1, 13-byte nonce); title is not
      assert byte_size(out.content_nonce) == 13
      assert is_binary(out.title_ciphertext)
      assert byte_size(out.title_nonce) == 12
      # T3.6 — encrypt stamps the AAD-bound row version + propagates :id so
      # the caller can drop the changeset onto the pre-allocated row.
      assert out.id == note_id
      assert out.dek_version == Crypto.row_version_aad_bound()
    end
  end

  describe "maybe_decrypt_note_fields/2" do
    test "passes through note with no ciphertext", %{user: user} do
      {:ok, user} = Crypto.ensure_user_dek(user)
      note = %Engram.Notes.Note{content: nil, title: nil, tags: []}
      {:ok, out} = Crypto.maybe_decrypt_note_fields(note, user)
      assert out.content == nil
    end

    test "decrypts when ciphertext columns are present", %{user: user} do
      {:ok, user} = Crypto.ensure_user_dek(user)

      note_id = Ecto.UUID.generate()

      {:ok, encrypted} =
        Crypto.encrypt_note_fields(%{content: "secret", title: "T"}, user, note_id)

      {:ok, dek} = Crypto.get_dek(user)
      tags_bin = :erlang.term_to_binary(["x"])

      {tags_ct, tags_n} =
        Crypto.Envelope.encrypt(tags_bin, dek, Crypto.aad_for_row(:notes, :tags, note_id))

      note = %Engram.Notes.Note{
        id: note_id,
        dek_version: Crypto.row_version_aad_bound(),
        content_ciphertext: encrypted.content_ciphertext,
        content_nonce: encrypted.content_nonce,
        title_ciphertext: encrypted.title_ciphertext,
        title_nonce: encrypted.title_nonce,
        tags_ciphertext: tags_ct,
        tags_nonce: tags_n
      }

      {:ok, out} = Crypto.maybe_decrypt_note_fields(note, user)
      assert out.content == "secret"
      assert out.title == "T"
      assert out.tags == ["x"]
    end

    test "scrubs invalid UTF-8 in decrypted note fields so reads are JSON-safe (#727/#738)",
         %{user: user} do
      {:ok, user} = Crypto.ensure_user_dek(user)
      note_id = Ecto.UUID.generate()

      # Encryption is byte-preserving, so invalid UTF-8 survives at rest — the
      # legacy-row corruption that crashed Jason on get_note / REST / Channel
      # reads. `–` (U+2013) truncated to its lead byte.
      bad = "PRs #71" <> <<0xE2>> <> "#85"

      {:ok, encrypted} =
        Crypto.encrypt_note_fields(%{content: bad, title: "T" <> <<0xE2>>}, user, note_id)

      note = %Engram.Notes.Note{
        id: note_id,
        dek_version: Crypto.row_version_aad_bound(),
        content_ciphertext: encrypted.content_ciphertext,
        content_nonce: encrypted.content_nonce,
        title_ciphertext: encrypted.title_ciphertext,
        title_nonce: encrypted.title_nonce
      }

      {:ok, out} = Crypto.maybe_decrypt_note_fields(note, user)

      assert String.valid?(out.content)
      assert String.valid?(out.title)
      # The whole decrypted note must JSON-encode — this is what 500'd the REST
      # read / Channel broadcast before the read-boundary scrub.
      assert {:ok, _} = Jason.encode(%{content: out.content, title: out.title})
      assert out.content =~ "PRs #71"
    end

    test "scrubs invalid UTF-8 in a decrypted path so the changes feed is JSON-safe (#798)",
         %{user: user} do
      {:ok, user} = Crypto.ensure_user_dek(user)

      # `change_map/1` emits :path on the REST /api/changes feed, but the
      # read-boundary scrub skipped path — the one egress text field left
      # unscrubbed. A legacy path holding a truncated multibyte char (`–`
      # cut to its 0xE2 lead byte) would crash Jason on that feed.
      note = %Engram.Notes.Note{
        id: Ecto.UUID.generate(),
        path: "Notes/PRs #71" <> <<0xE2>> <> ".md",
        folder: "Notes"
      }

      {:ok, out} = Crypto.maybe_decrypt_note_fields(note, user)

      assert String.valid?(out.path)
      assert {:ok, _} = Jason.encode(%{path: out.path})
      assert out.path =~ "PRs #71"
    end

    test "newly-inserted note rows carry dek_version=1 (T3.4 / H5)", %{user: user} do
      # T3.4 / H5 — the per-row column was added with default 1. New rows
      # inserted via the factory satisfy that default. This test locks the
      # contract so the column doesn't get accidentally dropped or
      # repurposed before the rotation flywheel uses it.
      vault = insert(:vault, user: user)
      note = insert(:note, user: user, vault: vault)

      reloaded =
        Engram.Fixtures.raw_note!(note.id)

      assert reloaded.dek_version == 1
    end

    test "decrypts tags-only row (regression: T3.0.4 / M7 gate fix)", %{user: user} do
      # T3.0.4 — gate previously skipped decrypt when only tags_ciphertext
      # was set (content_ciphertext + path_ciphertext both nil). Latent
      # post-B.4, but a single ordering change in upsert could expose it.
      {:ok, user} = Crypto.ensure_user_dek(user)
      {:ok, dek} = Crypto.get_dek(user)
      tags_bin = :erlang.term_to_binary(["alpha", "beta"])
      {tags_ct, tags_n} = Crypto.Envelope.encrypt(tags_bin, dek)

      note = %Engram.Notes.Note{
        content_ciphertext: nil,
        path_ciphertext: nil,
        tags_ciphertext: tags_ct,
        tags_nonce: tags_n
      }

      {:ok, out} = Crypto.maybe_decrypt_note_fields(note, user)
      assert out.tags == ["alpha", "beta"]
    end

    test "decrypts title when content_ciphertext is absent (sparse projection)", %{user: user} do
      # Metadata-only listings project out content_ciphertext to skip the
      # big-column I/O + decrypt. Title must still decrypt — the phase-4
      # gate may not couple title to content presence.
      {:ok, user} = Crypto.ensure_user_dek(user)

      note_id = Ecto.UUID.generate()

      {:ok, enc} =
        Crypto.encrypt_note_fields(%{content: "body", title: "My Title"}, user, note_id)

      note = %Engram.Notes.Note{
        id: note_id,
        dek_version: Crypto.row_version_aad_bound(),
        content_ciphertext: nil,
        content_nonce: nil,
        title_ciphertext: enc.title_ciphertext,
        title_nonce: enc.title_nonce
      }

      {:ok, out} = Crypto.maybe_decrypt_note_fields(note, user)
      assert out.title == "My Title"
      assert out.content == nil
    end
  end

  defp build_encrypted_note(user, content, title) do
    note_id = Ecto.UUID.generate()

    {:ok, enc} =
      Crypto.encrypt_note_fields(%{content: content, title: title}, user, note_id)

    %Engram.Notes.Note{
      id: note_id,
      dek_version: Crypto.row_version_aad_bound(),
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce,
      title_ciphertext: enc.title_ciphertext,
      title_nonce: enc.title_nonce
    }
  end

  describe "decrypt_notes_batch/2" do
    test "decrypts notes preserving order and emits batch telemetry", %{user: user} do
      {:ok, user} = Crypto.ensure_user_dek(user)

      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :crypto, :decrypt_batch]])

      notes = for i <- 1..3, do: build_encrypted_note(user, "c#{i}", "t#{i}")

      results = Crypto.decrypt_notes_batch(notes, user)

      assert [
               {:ok, %{content: "c1", title: "t1"}},
               {:ok, %{content: "c2", title: "t2"}},
               {:ok, %{content: "c3", title: "t3"}}
             ] = results

      assert_receive {[:engram, :crypto, :decrypt_batch], ^ref, measurements, %{kind: :notes}}
      assert measurements.count == 3
      assert is_integer(measurements.duration_us) and measurements.duration_us >= 0
    end

    test "corrupt note yields an error tuple in place, others still decrypt", %{user: user} do
      {:ok, user} = Crypto.ensure_user_dek(user)

      good = build_encrypted_note(user, "good", "g")
      bad = build_encrypted_note(user, "bad", "b")
      bad = %{bad | content_ciphertext: :crypto.strong_rand_bytes(32)}

      assert [{:ok, %{content: "good"}}, {:error, :decrypt_failed}] =
               Crypto.decrypt_notes_batch([good, bad], user)
    end

    test "large batch decrypts in order with errors contained (parallel path)", %{user: user} do
      {:ok, user} = Crypto.ensure_user_dek(user)

      notes = for i <- 1..40, do: build_encrypted_note(user, "c#{i}", "t#{i}")
      corrupt = %{Enum.at(notes, 17) | content_ciphertext: :crypto.strong_rand_bytes(32)}
      notes = List.replace_at(notes, 17, corrupt)

      results = Crypto.decrypt_notes_batch(notes, user)

      assert length(results) == 40
      assert {:error, :decrypt_failed} = Enum.at(results, 17)

      for {result, i} <- Enum.with_index(results), i != 17 do
        assert {:ok, %{content: content}} = result
        assert content == "c#{i + 1}"
      end
    end

    test "empty list returns empty without telemetry noise", %{user: user} do
      {:ok, user} = Crypto.ensure_user_dek(user)

      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :crypto, :decrypt_batch]])

      assert [] = Crypto.decrypt_notes_batch([], user)
      refute_receive {[:engram, :crypto, :decrypt_batch], ^ref, _, _}, 50
    end
  end

  describe "dek_filter_key/1" do
    test "returns a deterministic 32-byte key for the same user" do
      user = insert(:user)
      {:ok, user} = Crypto.ensure_user_dek(user)

      {:ok, key1} = Crypto.dek_filter_key(user)
      {:ok, key2} = Crypto.dek_filter_key(user)

      assert is_binary(key1)
      assert byte_size(key1) == 32
      assert key1 == key2
    end

    test "returns different keys for different users" do
      user_a = insert(:user) |> Crypto.ensure_user_dek() |> elem(1)
      user_b = insert(:user) |> Crypto.ensure_user_dek() |> elem(1)

      {:ok, key_a} = Crypto.dek_filter_key(user_a)
      {:ok, key_b} = Crypto.dek_filter_key(user_b)

      refute key_a == key_b
    end

    test "is independent of the DEK itself (HKDF separation)" do
      user = insert(:user) |> Crypto.ensure_user_dek() |> elem(1)
      {:ok, dek} = Crypto.get_dek(user)
      {:ok, filter_key} = Crypto.dek_filter_key(user)

      refute filter_key == dek
    end
  end

  describe "dek_filter_key_from_bytes/1" do
    test "derives the same key as dek_filter_key/1 for the same DEK" do
      user = insert(:user) |> Crypto.ensure_user_dek() |> elem(1)
      {:ok, dek} = Crypto.get_dek(user)

      fk_via_cache = Crypto.dek_filter_key(user) |> elem(1)
      fk_from_bytes = Crypto.dek_filter_key_from_bytes(dek)

      assert byte_size(fk_from_bytes) == 32
      assert fk_from_bytes == fk_via_cache
    end

    test "returns a 32-byte binary from raw DEK bytes" do
      dek = :crypto.strong_rand_bytes(32)
      fk = Crypto.dek_filter_key_from_bytes(dek)

      assert is_binary(fk)
      assert byte_size(fk) == 32
    end

    test "different DEK bytes yield different filter keys" do
      dek_a = :crypto.strong_rand_bytes(32)
      dek_b = :crypto.strong_rand_bytes(32)

      refute Crypto.dek_filter_key_from_bytes(dek_a) == Crypto.dek_filter_key_from_bytes(dek_b)
    end

    test "dek_filter_key_from_bytes/1 equals dek_filter_key/1 for any user" do
      for _ <- 1..5 do
        user = insert(:user)
        {:ok, user} = Crypto.ensure_user_dek(user)
        {:ok, dek_bytes} = Crypto.get_dek(user)
        {:ok, key_via_user} = Crypto.dek_filter_key(user)
        key_via_bytes = Crypto.dek_filter_key_from_bytes(dek_bytes)
        assert key_via_user == key_via_bytes
      end
    end
  end

  describe "hmac_field/2" do
    test "returns deterministic 32-byte binary" do
      key = :crypto.strong_rand_bytes(32)

      h1 = Crypto.hmac_field(key, "projects/2026-q3")
      h2 = Crypto.hmac_field(key, "projects/2026-q3")

      assert is_binary(h1)
      assert byte_size(h1) == 32
      assert h1 == h2
    end

    test "different inputs yield different hashes for the same key" do
      key = :crypto.strong_rand_bytes(32)

      refute Crypto.hmac_field(key, "a") == Crypto.hmac_field(key, "b")
    end

    test "different keys yield different hashes for the same input" do
      k1 = :crypto.strong_rand_bytes(32)
      k2 = :crypto.strong_rand_bytes(32)

      refute Crypto.hmac_field(k1, "x") == Crypto.hmac_field(k2, "x")
    end
  end

  describe "dek_content_hash_key/1" do
    test "returns deterministic 32-byte key for the same user" do
      user = insert(:user) |> Crypto.ensure_user_dek() |> elem(1)

      {:ok, key1} = Crypto.dek_content_hash_key(user)
      {:ok, key2} = Crypto.dek_content_hash_key(user)

      assert is_binary(key1)
      assert byte_size(key1) == 32
      assert key1 == key2
    end

    test "returns different keys for different users" do
      a = insert(:user) |> Crypto.ensure_user_dek() |> elem(1)
      b = insert(:user) |> Crypto.ensure_user_dek() |> elem(1)

      {:ok, key_a} = Crypto.dek_content_hash_key(a)
      {:ok, key_b} = Crypto.dek_content_hash_key(b)

      refute key_a == key_b
    end

    test "domain-separated from filter_key (different HKDF info strings)" do
      user = insert(:user) |> Crypto.ensure_user_dek() |> elem(1)

      {:ok, content_key} = Crypto.dek_content_hash_key(user)
      {:ok, filter_key} = Crypto.dek_filter_key(user)

      refute content_key == filter_key
    end

    test "independent of the DEK itself" do
      user = insert(:user) |> Crypto.ensure_user_dek() |> elem(1)
      {:ok, dek} = Crypto.get_dek(user)
      {:ok, content_key} = Crypto.dek_content_hash_key(user)

      refute content_key == dek
    end

    test "returns {:error, :no_dek} when user has no DEK" do
      user = insert(:user)

      assert {:error, :no_dek} = Crypto.dek_content_hash_key(user)
    end
  end

  describe "hmac_content_hash/2" do
    test "returns 64-char lowercase hex string" do
      key = :crypto.strong_rand_bytes(32)

      hash = Crypto.hmac_content_hash(key, "any content here")

      assert is_binary(hash)
      assert String.length(hash) == 64
      assert hash =~ ~r/^[0-9a-f]{64}$/
    end

    test "deterministic for same key + content" do
      key = :crypto.strong_rand_bytes(32)

      assert Crypto.hmac_content_hash(key, "abc") ==
               Crypto.hmac_content_hash(key, "abc")
    end

    test "different content yields different hashes for same key" do
      key = :crypto.strong_rand_bytes(32)

      refute Crypto.hmac_content_hash(key, "a") ==
               Crypto.hmac_content_hash(key, "b")
    end

    test "different keys yield different hashes for same content" do
      k1 = :crypto.strong_rand_bytes(32)
      k2 = :crypto.strong_rand_bytes(32)

      refute Crypto.hmac_content_hash(k1, "x") ==
               Crypto.hmac_content_hash(k2, "x")
    end

    test "result is NOT equal to legacy MD5 hex of same content" do
      key = :crypto.strong_rand_bytes(32)
      content = "hello"
      legacy_md5 = :crypto.hash(:md5, content) |> Base.encode16(case: :lower)

      refute Crypto.hmac_content_hash(key, content) == legacy_md5
    end

    test "handles empty content" do
      key = :crypto.strong_rand_bytes(32)
      hash = Crypto.hmac_content_hash(key, "")
      assert String.length(hash) == 64
      assert hash =~ ~r/^[0-9a-f]{64}$/
    end
  end

  describe "get_dek/1 dual-read + lazy migration" do
    use Oban.Testing, repo: Engram.Repo
    import Mox
    setup :verify_on_exit!

    setup do
      original_master_key = Application.get_env(:engram, :encryption_master_key)
      original_kms_client = Application.get_env(:engram, :aws_kms_client)
      original_provider = Application.get_env(:engram, :key_provider)

      on_exit(fn ->
        if original_master_key,
          do: Application.put_env(:engram, :encryption_master_key, original_master_key),
          else: Application.delete_env(:engram, :encryption_master_key)

        if original_kms_client,
          do: Application.put_env(:engram, :aws_kms_client, original_kms_client),
          else: Application.delete_env(:engram, :aws_kms_client)

        if original_provider,
          do: Application.put_env(:engram, :key_provider, original_provider),
          else: Application.delete_env(:engram, :key_provider)
      end)

      Application.put_env(
        :engram,
        :encryption_master_key,
        Base.encode64(:crypto.strong_rand_bytes(32))
      )

      Application.put_env(:engram, :aws_kms_client, Engram.AwsKmsMock)

      table = :ets.new(:dual_read_stub, [:set, :public, :named_table])

      stub(Engram.AwsKmsMock, :encrypt, fn pt, _ ->
        ct = :crypto.strong_rand_bytes(48)
        :ets.insert(table, {ct, pt})
        {:ok, ct}
      end)

      stub(Engram.AwsKmsMock, :decrypt, fn ct, _ ->
        case :ets.lookup(table, ct) do
          [{^ct, pt}] -> {:ok, pt}
          [] -> {:error, :context_mismatch}
        end
      end)

      stub(Engram.AwsKmsMock, :describe_key, fn -> :ok end)
      :ok
    end

    defp make_user_with_provider!(provider_module) do
      Application.put_env(:engram, :key_provider, provider_module)
      user = insert(:user)
      {:ok, user} = Crypto.ensure_user_dek(user)
      DekCache.delete(user.id)
      user
    end

    test "Local blob + KEY_PROVIDER=local → succeeds, no enqueue" do
      user = make_user_with_provider!(Engram.Crypto.KeyProvider.Local)
      Application.put_env(:engram, :key_provider, Engram.Crypto.KeyProvider.Local)

      assert {:ok, <<_::256>>} = Crypto.get_dek(user)

      refute_enqueued(worker: Engram.Workers.MigrateUserProvider, args: %{"user_id" => user.id})
    end

    test "Local blob + KEY_PROVIDER=aws_kms → succeeds via Local, enqueues lazy migration to KMS" do
      user = make_user_with_provider!(Engram.Crypto.KeyProvider.Local)
      Application.put_env(:engram, :key_provider, Engram.Crypto.KeyProvider.AwsKms)

      assert {:ok, <<_::256>>} = Crypto.get_dek(user)

      assert_enqueued(
        worker: Engram.Workers.MigrateUserProvider,
        args: %{"user_id" => user.id, "target_provider" => "aws_kms"}
      )
    end

    test "KMS blob + KEY_PROVIDER=aws_kms → succeeds, no enqueue" do
      user = make_user_with_provider!(Engram.Crypto.KeyProvider.AwsKms)
      Application.put_env(:engram, :key_provider, Engram.Crypto.KeyProvider.AwsKms)

      assert {:ok, <<_::256>>} = Crypto.get_dek(user)

      refute_enqueued(worker: Engram.Workers.MigrateUserProvider, args: %{"user_id" => user.id})
    end

    test "KMS blob + KEY_PROVIDER=local → succeeds via KMS, enqueues reverse migration to local" do
      user = make_user_with_provider!(Engram.Crypto.KeyProvider.AwsKms)
      Application.put_env(:engram, :key_provider, Engram.Crypto.KeyProvider.Local)

      assert {:ok, <<_::256>>} = Crypto.get_dek(user)

      assert_enqueued(
        worker: Engram.Workers.MigrateUserProvider,
        args: %{"user_id" => user.id, "target_provider" => "local"}
      )
    end

    # Concurrent misses for one user used to each call KMS: a claimed slot read
    # as a miss, every caller claimed over the last, and all but one cached
    # nothing. Prod paid ~1:1 KMS Decrypts per cache miss under bursts.
    test "concurrent misses for one user make ONE KMS Decrypt" do
      user = make_user_with_provider!(Engram.Crypto.KeyProvider.AwsKms)
      Application.put_env(:engram, :key_provider, Engram.Crypto.KeyProvider.AwsKms)

      calls = :counters.new(1, [])
      table = :ets.whereis(:dual_read_stub)

      stub(Engram.AwsKmsMock, :decrypt, fn ct, _ ->
        :counters.add(calls, 1, 1)
        Process.sleep(100)
        [{^ct, pt}] = :ets.lookup(table, ct)
        {:ok, pt}
      end)

      deks =
        1..20
        |> Enum.map(fn _ -> Task.async(fn -> Crypto.get_dek(user) end) end)
        |> Task.await_many(5_000)

      assert [{:ok, <<_::256>>}] = Enum.uniq(deks)
      assert :counters.get(calls, 1) == 1
    end

    test "a failing unwrap fails every waiter with its error, in ONE KMS call" do
      user = make_user_with_provider!(Engram.Crypto.KeyProvider.AwsKms)
      Application.put_env(:engram, :key_provider, Engram.Crypto.KeyProvider.AwsKms)
      calls = :counters.new(1, [])
      test = self()

      stub(Engram.AwsKmsMock, :decrypt, fn _ct, _ ->
        :counters.add(calls, 1, 1)
        send(test, {:unwrapping, self()})
        receive do: (:fail -> {:error, :throttled})
      end)

      loader = Task.async(fn -> Crypto.get_dek(user) end)
      assert_receive {:unwrapping, loader_pid}
      waiters = Enum.map(1..9, fn _ -> Task.async(fn -> Crypto.get_dek(user) end) end)
      await(fn -> waiter_count(user.id) == 9 end)

      send(loader_pid, :fail)

      assert [{:error, :kms_throttled}] = Enum.uniq(Task.await_many([loader | waiters]))
      assert :counters.get(calls, 1) == 1
      assert {:claimed, _} = DekCache.claim_or_await(user.id)
    end

    test "a raising loader releases its claim and fails its waiters" do
      user = make_user_with_provider!(Engram.Crypto.KeyProvider.AwsKms)
      Application.put_env(:engram, :key_provider, Engram.Crypto.KeyProvider.AwsKms)
      test = self()

      stub(Engram.AwsKmsMock, :decrypt, fn _ct, _ ->
        send(test, {:unwrapping, self()})
        receive do: (:raise -> raise DBConnection.ConnectionError, "boom")
      end)

      loader =
        Task.async(fn ->
          try do
            Crypto.get_dek(user)
          rescue
            DBConnection.ConnectionError -> :raised
          end
        end)

      assert_receive {:unwrapping, loader_pid}
      waiter = Task.async(fn -> Crypto.get_dek(user) end)
      await(fn -> waiting?(user.id) end)

      send(loader_pid, :raise)
      assert :raised = Task.await(loader)
      assert {:error, :dek_load_crashed} = Task.await(waiter)
      # Released, not left claimed: the next caller claims at once.
      assert {:claimed, _} = DekCache.claim_or_await(user.id)
    end

    test "a waiter gives up after the retry budget instead of claiming over" do
      user = make_user_with_provider!(Engram.Crypto.KeyProvider.AwsKms)
      Application.put_env(:engram, :key_provider, Engram.Crypto.KeyProvider.AwsKms)
      stub(Engram.AwsKmsMock, :decrypt, fn _, _ -> flunk("waiter must not unwrap") end)

      holder = hold_claim(user.id)
      waiter = Task.async(fn -> Crypto.get_dek(user) end)

      # Each round: the holder dies and, in the same owner turn, a new holder
      # claims before the waiter's retry arrives, so the waiter parks again.
      holder =
        Enum.reduce(1..2, holder, fn _, prev ->
          await(fn -> waiting?(user.id) end)
          :sys.suspend(DekCache)
          Process.exit(prev, :kill)
          await(fn -> queue_len() >= 1 end)
          next = spawn_holder(user.id)
          await(fn -> queue_len() >= 2 end)
          :sys.resume(DekCache)
          assert_receive {:holding, ^next}
          next
        end)

      await(fn -> waiting?(user.id) end)
      Process.exit(holder, :kill)
      assert {:error, :dek_load_contended} = Task.await(waiter)
    end

    test "cache hit short-circuits identify_from_blob — no lazy enqueue on cache hit" do
      user = make_user_with_provider!(Engram.Crypto.KeyProvider.Local)
      Application.put_env(:engram, :key_provider, Engram.Crypto.KeyProvider.AwsKms)

      # First call: miss → unwrap → enqueue.
      {:ok, dek} = Crypto.get_dek(user)
      assert_enqueued(worker: Engram.Workers.MigrateUserProvider, args: %{"user_id" => user.id})

      # Snapshot enqueue count, then make a second call — cache hit returns
      # immediately without calling identify_from_blob, so no second enqueue.
      first_count =
        all_enqueued(worker: Engram.Workers.MigrateUserProvider)
        |> Enum.count(&(&1.args["user_id"] == user.id))

      assert {:ok, ^dek} = Crypto.get_dek(user)

      second_count =
        all_enqueued(worker: Engram.Workers.MigrateUserProvider)
        |> Enum.count(&(&1.args["user_id"] == user.id))

      assert first_count == second_count
    end
  end

  describe "sha256_hex/1" do
    test "matches the known SHA-256 vector for \"abc\", lowercase hex" do
      # FIPS 180-2 test vector — pins both the digest and the hex casing so a
      # helper regression (e.g. accidental uppercase) can't silently break
      # every stored token/key fingerprint lookup.
      assert Crypto.sha256_hex("abc") ==
               "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    end

    test "hashes the empty binary" do
      assert Crypto.sha256_hex("") ==
               "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    end
  end

  describe "transient_dek_error?/1" do
    test "true for a load or a wrap that a retry can clear" do
      for reason <- [
            :dek_load_timeout,
            :dek_load_contended,
            :kms_throttled,
            {:kms_decrypt_failed, :network_error},
            {:kms_encrypt_failed, :throttled},
            {:kms_encrypt_failed, :network_error}
          ] do
        assert Crypto.transient_dek_error?(reason), inspect(reason)
      end
    end

    test "false for a refusal, a bad key or blob, and anything unknown" do
      for reason <- [
            :no_dek,
            :kms_access_denied,
            :kms_key_not_found,
            :invalid_wrapping,
            :malformed_wrapped_blob,
            :unrecognised_blob,
            :dek_load_crashed,
            {:kms_decrypt_failed, {:aws, "DisabledException", "m"}},
            {:kms_decrypt_failed, {:aws, "Unknown", "unrecognised_error_shape"}},
            {:kms_encrypt_failed, :access_denied},
            {:kms_encrypt_failed, :key_not_found},
            {:kms_encrypt_failed, {:aws, "DisabledException", "m"}},
            :something_new
          ] do
        refute Crypto.transient_dek_error?(reason), inspect(reason)
      end
    end
  end

  describe "format_dek_error/1" do
    test "surfaces known atom reasons by name" do
      assert Crypto.format_dek_error(:no_dek) == "no_dek"
      assert Crypto.format_dek_error(:unrecognised_blob) == "unrecognised_blob"
    end

    # The whole point of the helper: a nested provider error can carry a raw
    # SDK term with request context in it, and inspect/1-ing that into a log
    # line or a raised message is how that context leaks.
    test "collapses nested provider errors instead of inspecting them" do
      assert Crypto.format_dek_error({:kms_decrypt_failed, %{secret: "sk-live-abc123"}}) ==
               "dek_unwrap_failed"

      refute Crypto.format_dek_error({:kms_decrypt_failed, %{secret: "sk-live-abc123"}}) =~
               "sk-live"
    end
  end

  defp hold_claim(user_id) do
    pid = spawn_holder(user_id)
    assert_receive {:holding, ^pid}
    pid
  end

  defp spawn_holder(user_id) do
    test = self()

    spawn(fn ->
      {:claimed, _} = DekCache.claim_or_await(user_id)
      send(test, {:holding, self()})
      Process.sleep(:infinity)
    end)
  end

  defp waiting?(user_id), do: waiter_count(user_id) > 0

  defp waiter_count(user_id),
    do: :sys.get_state(DekCache).waiters |> Map.get(user_id, []) |> length()

  defp queue_len do
    {:message_queue_len, n} = Process.info(Process.whereis(DekCache), :message_queue_len)
    n
  end

  defp await(fun, tries \\ 500) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition never held")

      true ->
        Process.sleep(1)
        await(fun, tries - 1)
    end
  end
end
