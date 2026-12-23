defmodule Engram.Notes.NameReadsFlagTest do
  # The `name_reads` kill switch (release M's read switch) is retired in
  # release P: a flags file still carrying it no longer turns names off.
  # Names off (`Engram.Notes.Location.on?/0`: the `note_name` ledger not
  # done) still reads as release L did.
  # async: false: the flags live in node-wide `:persistent_term`.
  use Engram.DataCase, async: false

  # Tagged: names off, which ends with release P's drop.
  setup {Engram.Fixtures, :shape_by_tag}

  import Engram.ServiceFlagsHelpers, only: [start_flags: 1]

  alias Engram.{Crypto, Notes, Repo}
  alias Engram.Notes.{Location, Note}

  setup do
    # The suite reads no runtime overrides (config/test.exs); prod does.
    Engram.ServiceConfig.put_override(:service_overrides_enabled, true)
    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "A/B/x.md", "content" => "x"}, actor: "api")

    me = self()
    handler = "name-reads-flag-#{System.unique_integer()}"

    :telemetry.attach(
      handler,
      [:engram, :location, :read],
      fn _, counts, _, _ -> send(me, {:location_read, counts}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    %{user: user, note: note}
  end

  defp read(user, id) do
    row =
      Repo.with_tenant!(user.id, fn ->
        Repo.one!(
          from(n in Note,
            where: n.id == ^id,
            select:
              map(
                n,
                ^[:id, :vault_id, :deleted_at, :path_ciphertext, :dek_version | Location.fields()]
              )
          )
        )
      end)

    path = Location.paths(user, [row])[id]
    assert_receive {:location_read, counts}
    {path, counts}
  end

  test "a flags source with name_reads false leaves names on", %{user: u, note: n} do
    start_flags(%{"name_reads" => false})
    assert Location.on?()
    assert {"A/B/x.md", %{derived: 1, names_off: 0}} = read(u, n.id)
  end

  @tag :mid_upgrade_shape
  test "names off reads the stored path", %{user: u, note: n} do
    Engram.Fixtures.names_off!()
    # Shown at its stored path, as release L shows it: no derived read.
    assert {"A/B/x.md", %{derived: 0, names_off: 1}} = read(u, n.id)
  end

  # Names off is release L's read behaviour for a keyed note: the
  # same path, and none of the reads release M added (each one chain
  # statement), so the query count is L's: M's count minus its chain reads.
  describe "names off serves a keyed note as release L does" do
    setup %{user: u} do
      # The `service_overrides` cache (TTL 200 ms in the suite, 15 s in prod)
      # reloads with one SELECT whenever it lapsed, so whether that SELECT
      # lands in a counted window depended on timing and seed. The counts
      # here are the names reads, not the override refresh: read none.
      Engram.ServiceConfig.put_override(:service_overrides_enabled, false)

      v = insert(:vault, user: u)

      {:ok, n} =
        Notes.upsert_note(u, v, %{"path" => "P/Q/y.md", "content" => "y"}, actor: "api")

      %{vault: v, keyed: n}
    end

    defp calls(u, v, n) do
      fn ->
        {:ok, %{path: "P/Q/y.md"}} = Notes.get_note_by_id(u, v, n.id)
        {:ok, %{changes: changes}} = Notes.list_changes_by_seq(u, v, 0)
        %{path: "P/Q/y.md"} = Enum.find(changes, &(&1.id == n.id))
        true = Notes.note_exists?(u, v, "P/Q/y.md")
        Notes.live_note_path(u, v, n.id)
      end
    end

    defp chain_reads(queries), do: Enum.count(queries, &(&1.sql =~ ~s("folder_up")))

    @tag :mid_upgrade_shape
    test "same paths, L's chain reads only, M's queries minus its own",
         %{user: u, vault: v, keyed: n} do
      {_, on} = Engram.QueryRecorder.record(calls(u, v, n))
      assert chain_reads(on) > 0

      Engram.Fixtures.names_off!()
      {{:ok, "P/Q/y.md"}, off} = Engram.QueryRecorder.record(calls(u, v, n))

      # The chain reads left are release L's own: in a vault with no moved
      # folder they read nothing (`moved_only`, the moved-folder probe).
      moved_only = Enum.filter(off, &(&1.sql =~ ~s("folder_up")))
      assert Enum.all?(moved_only, &(&1.sql =~ "NOT m.notes_cascaded")), inspect(moved_only)
      assert length(off) == length(on) - (chain_reads(on) - chain_reads(off))
    end
  end
end
