defmodule Engram.Notes.NameReadsFlagTest do
  # The `name_reads` kill switch (`Engram.Notes.Location.on?/0`, release M's
  # read switch) is a flags-file key: prod and staging flip it by a reviewed
  # infra flags PR, never an rpc (the rule for prod kill switches).
  # async: false: the flags live in node-wide `:persistent_term`.
  use Engram.DataCase, async: false

  import Engram.ServiceFlagsHelpers, only: [start_flags: 1, write_flags: 2]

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

  test "a flags source with name_reads false turns the read switch off", %{user: u, note: n} do
    start_flags(%{"name_reads" => false})
    refute Location.on?()

    # Shown at its stored path, as release L shows it: no derived read.
    assert {"A/B/x.md", %{derived: 0, names_off: 1}} = read(u, n.id)
  end

  test "without it the read switch is on", %{user: u, note: n} do
    start_flags(%{})
    assert Location.on?()
    assert {"A/B/x.md", %{derived: 1, names_off: 0}} = read(u, n.id)
  end

  # name_reads=false is release L's read behaviour for a keyed note: the
  # same path, and none of the reads release M added (each one chain
  # statement), so the query count is L's: M's count minus its chain reads.
  describe "name_reads=false serves a keyed note as release L does" do
    setup %{user: u} do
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

    test "same paths, L's chain reads only, M's queries minus its own",
         %{user: u, vault: v, keyed: n} do
      path = start_flags(%{})
      {_, on} = Engram.QueryRecorder.record(calls(u, v, n))
      assert chain_reads(on) > 0

      write_flags(path, %{"name_reads" => false})
      refute Location.on?()
      {{:ok, "P/Q/y.md"}, off} = Engram.QueryRecorder.record(calls(u, v, n))

      # The chain reads left are release L's own: in a vault with no moved
      # folder they read nothing (`moved_only`, the moved-folder probe).
      moved_only = Enum.filter(off, &(&1.sql =~ ~s("folder_up")))
      assert Enum.all?(moved_only, &(&1.sql =~ "NOT m.notes_cascaded")), inspect(moved_only)
      assert length(off) == length(on) - (chain_reads(on) - chain_reads(off))
    end
  end
end
