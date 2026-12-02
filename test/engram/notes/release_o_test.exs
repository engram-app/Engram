defmodule Engram.Notes.ReleaseOTest do
  # Release O stops every read and write of the notes link-key columns
  # release P drops, and reads by name alone once names are the only address
  # (`Location.names_only?/0`), keeping release N's reads otherwise.
  use Engram.DataCase, async: false

  alias Engram.{
    Fixtures,
    KeylessNotes,
    Links,
    Notes,
    QueryPlan,
    QueryRecorder,
    Repo,
    ServiceConfig
  }

  alias Engram.Notes.Location

  setup do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp put(u, v, path) do
    {:ok, n} = Notes.upsert_note(u, v, %{"path" => path, "content" => "# x"}, actor: "api")
    n
  end

  defp notes_sql(fun) do
    {_, queries} = QueryRecorder.record(fun)
    QueryPlan.reading(queries, "notes")
  end

  defp names_only! do
    :ok = KeylessNotes.install_shape!()
    :ok = Fixtures.name_live_index!()
    :ok = ServiceConfig.put_override(:path_write_gate, true)
    assert Location.names_only?()
  end

  describe "link_keys_stamp" do
    # A release that still reads the link keys (N, after a rollback) trusts
    # them only while the stamp is current; O writes no keys, so it must
    # leave the stamp NULL. Then N's `stale` part (`*_link_keys_stale`
    # predicates, here verbatim) fetches the row and decrypts it.
    test "a keyed note O writes is stale to N's resolver", %{user: u, vault: v} do
      n = put(u, v, "A/Hub.md")

      %{rows: [[stamp, hmac_stale, ids_stale]]} =
        Repo.query!(
          "SELECT link_keys_stamp, " <>
            "link_keys_stamp IS DISTINCT FROM (path_nonce || $2::bytea), " <>
            "link_keys_v IS DISTINCT FROM $3 FROM notes WHERE id = $1",
          [Ecto.UUID.dump!(n.id), Links.link_keys_version(), Links.link_keys_code()]
        )

      assert stamp == nil
      assert hmac_stale
      assert ids_stale
    end
  end

  describe "link resolution decrypts" do
    defp decrypts(fun) do
      ref = make_ref()
      me = self()

      :telemetry.attach(
        "release-o-#{inspect(ref)}",
        [:engram, :links, :resolve],
        fn _, m, meta, _ -> send(me, {ref, m.decrypts, meta.hub}) end,
        nil
      )

      try do
        fun.()
      after
        :telemetry.detach("release-o-#{inspect(ref)}")
      end

      receive do
        {^ref, n, hub} -> {n, hub}
      after
        0 -> flunk("no [:engram, :links, :resolve] event")
      end
    end

    defp dangling(u, v, target) do
      {:ok, fk} = Engram.Crypto.dek_filter_key(u)
      hmac = Engram.Crypto.hmac_field(fk, Links.basename_key(target))
      Links.dangling_basenames(u, v, [%{target: target}], [hmac])
    end

    test "one decrypt per live note of the target's basename", %{user: u, vault: v} do
      for dir <- ["A", "B", "C"], do: put(u, v, "#{dir}/Hub.md")
      _ = put(u, v, "A/Other.md")

      assert {3, false} = decrypts(fn -> assert dangling(u, v, "Hub") == [] end)
    end

    test "past 50 the batch is a hub", %{user: u, vault: v} do
      _ = Fixtures.insert_notes!(u, v, for(i <- 1..51, do: %{path: "d#{i}/Hub.md"}))
      assert {51, true} = decrypts(fn -> dangling(u, v, "Hub") end)
    end
  end

  describe "lookups" do
    # Index absent (the test default: `notes_name_live` is not built): N's
    # lookup, by stored path key.
    test "names not the only address: release N's stored-key lookup", %{user: u, vault: v} do
      _ = put(u, v, "A/x.md")
      refute Location.names_only?()
      sql = notes_sql(fn -> assert Notes.note_exists?(u, v, "A/x.md") end)
      assert Enum.any?(sql, &(&1 =~ ~r/"path_(id|hmac)" = (ANY\()?\$/)), Enum.join(sql, "\n\n")
    end

    test "names the only address: by name, no stored path key", %{user: u, vault: v} do
      names_only!()
      _ = put(u, v, "A/x.md")
      sql = notes_sql(fn -> assert Notes.note_exists?(u, v, "A/x.md") end)
      all = Enum.join(sql, "\n\n")
      assert Enum.any?(sql, &(&1 =~ ~r/m\.name_key = \$/)), all
      refute Enum.any?(sql, &(&1 =~ ~r/"path_(id|hmac)" = (ANY\()?\$/)), all
      refute Enum.any?(sql, &(&1 =~ "RECURSIVE")), all
    end
  end
end
