defmodule Engram.CacheEvictionTriggersTest do
  # NOTIFY is delivered on COMMIT only, and the SQL sandbox never commits, so
  # these tests write for real via unboxed_run and delete the user (cascade) in
  # an `after`, keeping the shared DB clean.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Repo

  @channels ~w(users_changed subscriptions_changed api_keys_changed api_key_vaults_changed vaults_changed note_counts_changed oauth_refresh_tokens_changed)

  setup do
    {:ok, pid} = Postgrex.Notifications.start_link(Repo.config())
    for ch <- @channels, do: {:ok, _} = Postgrex.Notifications.listen(pid, ch)
    :ok
  end

  defp sql(query, params), do: Repo.query!(query, params)

  defp uuid(bin), do: Ecto.UUID.load!(bin)

  defp with_user(fun) do
    Sandbox.unboxed_run(Repo, fn ->
      n = System.unique_integer([:positive])

      %{rows: [[id]]} =
        sql(
          "INSERT INTO users (email, created_at, updated_at) VALUES ($1, now(), now()) RETURNING id",
          ["trig_#{n}@example.com"]
        )

      try do
        fun.(uuid(id))
      after
        sql("DELETE FROM users WHERE id = $1", [Ecto.UUID.dump!(uuid(id))])
      end
    end)
  end

  defp insert_vault(user_id) do
    %{rows: [[id]]} =
      sql(
        """
        INSERT INTO vaults (user_id, created_at, updated_at, name_ciphertext, name_nonce, name_hmac, slug)
        VALUES ($1, now(), now(), '\\x00', '\\x00', '\\x00', $2) RETURNING id
        """,
        [Ecto.UUID.dump!(user_id), "v#{System.unique_integer([:positive])}"]
      )

    uuid(id)
  end

  defp insert_api_key(user_id, hash) do
    %{rows: [[id]]} =
      sql(
        "INSERT INTO api_keys (user_id, key_hash, created_at) VALUES ($1, $2, now()) RETURNING id",
        [Ecto.UUID.dump!(user_id), hash]
      )

    uuid(id)
  end

  defp flush do
    receive do
      {:notification, _, _, _, _} -> flush()
    after
      300 -> :ok
    end
  end

  # The `:oauth_grant` cache (an access token's `gid` resolved server-side)
  # must drop a family the moment it is revoked, or a revoked grant keeps
  # working on other nodes for the TTL.
  test "oauth_refresh_tokens: rotation is silent; revoke and delete notify the family id" do
    with_user(fn user_id ->
      family = Ecto.UUID.generate()

      %{rows: [[id]]} =
        sql(
          """
          INSERT INTO oauth_refresh_tokens
            (token_hash, family_id, client_id, user_id, expires_at, inserted_at)
          VALUES ($1, $2, $3, $4, now() + interval '1 day', now()) RETURNING id
          """,
          [
            "h#{System.unique_integer([:positive])}",
            Ecto.UUID.dump!(family),
            Ecto.UUID.dump!(Ecto.UUID.generate()),
            Ecto.UUID.dump!(user_id)
          ]
        )

      refute_receive {:notification, _, _, "oauth_refresh_tokens_changed", _}, 300

      sql(
        "UPDATE oauth_refresh_tokens SET consumed_at = now(), last_used_at = now() WHERE id = $1",
        [id]
      )

      refute_receive {:notification, _, _, "oauth_refresh_tokens_changed", _}, 300

      sql("UPDATE oauth_refresh_tokens SET revoked_at = now() WHERE id = $1", [id])
      assert_receive {:notification, _, _, "oauth_refresh_tokens_changed", ^family}, 1_000

      sql("UPDATE oauth_refresh_tokens SET default_access = 'read' WHERE id = $1", [id])
      assert_receive {:notification, _, _, "oauth_refresh_tokens_changed", ^family}, 1_000

      sql("DELETE FROM oauth_refresh_tokens WHERE id = $1", [id])
      assert_receive {:notification, _, _, "oauth_refresh_tokens_changed", ^family}, 1_000
    end)
  end

  test "vaults: change_seq/updated_at-only update is silent; rename and insert/delete notify the user id" do
    with_user(fn user_id ->
      vault_id = insert_vault(user_id)
      assert_receive {:notification, _, _, "vaults_changed", ^user_id}, 1_000
      flush()

      sql(
        "UPDATE vaults SET change_seq = change_seq + 1, updated_at = now() WHERE id = $1",
        [Ecto.UUID.dump!(vault_id)]
      )

      refute_receive {:notification, _, _, "vaults_changed", _}, 300

      sql("UPDATE vaults SET slug = 'renamed' WHERE id = $1", [Ecto.UUID.dump!(vault_id)])
      assert_receive {:notification, _, _, "vaults_changed", ^user_id}, 1_000

      flush()
      sql("DELETE FROM vaults WHERE id = $1", [Ecto.UUID.dump!(vault_id)])
      assert_receive {:notification, _, _, "vaults_changed", ^user_id}, 1_000
    end)
  end

  # The seq bump (every note write) runs this WHEN clause, so it compares the
  # columns directly instead of building two jsonb documents per bump. A
  # column list goes stale silently when a column is added: every column but
  # the two seq-bump ones must be in it, or that column's changes never evict.
  test "vaults: the UPDATE trigger names every column but change_seq/updated_at, no jsonb" do
    Sandbox.unboxed_run(Repo, fn ->
      %{rows: [[defn]]} =
        sql(
          """
          SELECT pg_get_triggerdef(t.oid) FROM pg_trigger t
          WHERE t.tgrelid = 'vaults'::regclass AND t.tgname = 'vaults_cache_notify_1'
          """,
          []
        )

      %{rows: cols} =
        sql(
          "SELECT column_name FROM information_schema.columns WHERE table_name = 'vaults'",
          []
        )

      refute defn =~ "to_jsonb"

      for [col] <- cols, col not in ~w(change_seq updated_at) do
        assert defn =~ ~r/old\.#{col}\b/, "vaults.#{col} is not in the trigger's WHEN clause"
      end

      refute defn =~ "old.change_seq"
    end)
  end

  # Authentication stamps last_used (hourly per key); the stamp must not
  # evict, and the check is a row compare, not two jsonb documents.
  test "api_keys: the UPDATE trigger names every column but last_used, no jsonb" do
    Sandbox.unboxed_run(Repo, fn ->
      %{rows: [[defn]]} =
        sql(
          """
          SELECT pg_get_triggerdef(t.oid) FROM pg_trigger t
          WHERE t.tgrelid = 'api_keys'::regclass AND t.tgname = 'api_keys_cache_notify_1'
          """,
          []
        )

      %{rows: cols} =
        sql(
          "SELECT column_name FROM information_schema.columns WHERE table_name = 'api_keys'",
          []
        )

      refute defn =~ "to_jsonb"

      for [col] <- cols, col != "last_used" do
        assert defn =~ ~r/old\.#{col}\b/, "api_keys.#{col} is not in the trigger's WHEN clause"
      end

      refute defn =~ "old.last_used"
    end)
  end

  # A live note names its vault's root row (`notes_live_folder_ref_check`).
  defp insert_note(user_id, vault_id) do
    Engram.FolderRows.insert_placeholder_root!(vault_id, &sql/2)

    %{rows: [[id]]} =
      sql(
        """
        INSERT INTO notes (user_id, vault_id, folder_ref_id, path_hmac, mtime_at, created_at,
                           updated_at, seq, folder_ciphertext, folder_nonce, folder_hmac,
                           title_ciphertext, tags_ciphertext)
        VALUES ($1, $2, $2, $3, to_timestamp(1), now(), now(), 1, '\\x00', '\\x00', '\\x00',
                '\\x00', '\\x00')
        RETURNING id
        """,
        [Ecto.UUID.dump!(user_id), Ecto.UUID.dump!(vault_id), :crypto.strong_rand_bytes(32)]
      )

    id
  end

  test "notes: insert, soft delete and kind/vault/path_hmac changes notify note_counts_changed; a content write is silent" do
    with_user(fn user_id ->
      vault_id = insert_vault(user_id)
      note_id = insert_note(user_id, vault_id)
      assert_receive {:notification, _, _, "note_counts_changed", ^user_id}, 1_000
      flush()

      sql(
        "UPDATE notes SET version = version + 1, seq = seq + 1, mtime_at = now() WHERE id = $1",
        [
          note_id
        ]
      )

      refute_receive {:notification, _, _, "note_counts_changed", _}, 300

      other_vault = insert_vault(user_id)
      Engram.FolderRows.insert_placeholder_root!(other_vault, &sql/2)
      other_vault = Ecto.UUID.dump!(other_vault)
      flush()

      for {set, params} <- [
            {"path_hmac = $2", [:crypto.strong_rand_bytes(32)]},
            {"vault_id = $2, folder_ref_id = $2", [other_vault]},
            {"kind = 'folder', path_hmac = NULL, " <>
               "title_ciphertext = NULL, tags_ciphertext = NULL", []},
            {"deleted_at = now()", []}
          ] do
        sql("UPDATE notes SET #{set} WHERE id = $1", [note_id | params])
        assert_receive {:notification, _, _, "note_counts_changed", ^user_id}, 1_000
        flush()
      end

      sql("DELETE FROM notes WHERE id = $1", [note_id])
      assert_receive {:notification, _, _, "note_counts_changed", ^user_id}, 1_000
    end)
  end

  test "attachments: insert and soft delete notify note_counts_changed" do
    with_user(fn user_id ->
      vault_id = insert_vault(user_id)

      %{rows: [[id]]} =
        sql(
          """
          INSERT INTO attachments (user_id, vault_id, path_hmac, mime_type, size_bytes, created_at,
                                   updated_at, seq, path_ciphertext, path_nonce)
          VALUES ($1, $2, $3, 'image/png', 1, now(), now(), 1, '\\x00', '\\x00') RETURNING id
          """,
          [Ecto.UUID.dump!(user_id), Ecto.UUID.dump!(vault_id), :crypto.strong_rand_bytes(32)]
        )

      assert_receive {:notification, _, _, "note_counts_changed", ^user_id}, 1_000
      flush()
      sql("UPDATE attachments SET deleted_at = now() WHERE id = $1", [id])
      assert_receive {:notification, _, _, "note_counts_changed", ^user_id}, 1_000
      # attachments.user_id does not cascade: with_user's cleanup needs it gone.
      sql("DELETE FROM attachments WHERE id = $1", [id])
    end)
  end

  test "users: UPDATE notifies the user id" do
    with_user(fn user_id ->
      flush()
      sql("UPDATE users SET suspended_at = now() WHERE id = $1", [Ecto.UUID.dump!(user_id)])
      assert_receive {:notification, _, _, "users_changed", ^user_id}, 1_000
    end)
  end

  test "subscriptions: INSERT notifies the user id" do
    with_user(fn user_id ->
      sql(
        """
        INSERT INTO subscriptions (user_id, paddle_customer_id, tier, created_at, updated_at)
        VALUES ($1, 'ctm_trig', 'starter', now(), now())
        """,
        [Ecto.UUID.dump!(user_id)]
      )

      assert_receive {:notification, _, _, "subscriptions_changed", ^user_id}, 1_000
    end)
  end

  test "api_keys: DELETE notifies the key_hash; last_used-only update is silent" do
    with_user(fn user_id ->
      hash = "trighash#{System.unique_integer([:positive])}"
      key_id = insert_api_key(user_id, hash)
      flush()

      sql("UPDATE api_keys SET last_used = now() WHERE id = $1", [Ecto.UUID.dump!(key_id)])
      refute_receive {:notification, _, _, "api_keys_changed", _}, 300

      sql("DELETE FROM api_keys WHERE id = $1", [Ecto.UUID.dump!(key_id)])
      assert_receive {:notification, _, _, "api_keys_changed", ^hash}, 1_000
    end)
  end

  test "api_key_vaults: INSERT notifies the api_key_id" do
    with_user(fn user_id ->
      vault_id = insert_vault(user_id)
      key_id = insert_api_key(user_id, "trighash#{System.unique_integer([:positive])}")
      flush()

      sql("INSERT INTO api_key_vaults (api_key_id, vault_id) VALUES ($1, $2)", [
        Ecto.UUID.dump!(key_id),
        Ecto.UUID.dump!(vault_id)
      ])

      assert_receive {:notification, _, _, "api_key_vaults_changed", ^key_id}, 1_000
    end)
  end
end
