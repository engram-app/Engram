defmodule Engram.Folders.FolderListingTest do
  # Pure: rows built and encrypted here, no database.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Folders.{Rows, WalkSql}
  alias Engram.Notes

  @dek :crypto.strong_rand_bytes(32)

  defp row(name, parent, opts \\ []) do
    id = Ecto.UUID.generate()
    version = Crypto.row_version_aad_bound()
    {ct, nonce} = Envelope.encrypt(name, @dek, Crypto.row_aad(:folders, :name, id, version))

    Map.merge(
      %{
        id: id,
        parent_id: parent && parent.id,
        dek_version: version,
        ct: ct,
        nonce: nonce,
        live: true,
        explicit: false
      },
      Map.new(opts)
    )
  end

  defp raw(rows, refs), do: refs ++ Enum.map(rows, &%{folder_row: &1})

  test "one listing gives the tree, the counts and the explicit folders" do
    a = row("A", nil)
    b = row("Ünï 日本", a, explicit: true)
    c = row("C", b)
    empty = row("Empty", nil, explicit: true)
    rows = [c, b, empty, a]

    listing =
      rows |> raw([%{ref: c.id, count: 3}, %{folder: "", count: 2}]) |> Notes.folder_listing(@dek)

    assert Map.new(listing.tree, &{&1.id, {&1.parent_id, &1.name, &1.path}}) == %{
             a.id => {nil, "A", "A"},
             b.id => {a.id, "Ünï 日本", "A/Ünï 日本"},
             c.id => {b.id, "C", "A/Ünï 日本/C"},
             empty.id => {nil, "Empty", "Empty"}
           }

    order = Enum.map(listing.tree, & &1.id)
    assert Enum.find_index(order, &(&1 == a.id)) < Enum.find_index(order, &(&1 == b.id))

    assert listing.counts == [
             %{folder: "", count: 2},
             %{folder: "A/Ünï 日本", count: 0},
             %{folder: "A/Ünï 日本/C", count: 3},
             %{folder: "Empty", count: 0}
           ]

    assert Enum.sort_by(listing.explicit, & &1.folder) == [
             %{id: b.id, folder: "A/Ünï 日本"},
             %{id: empty.id, folder: "Empty"}
           ]

    # The separate explicit read answers the same.
    assert Enum.sort(
             Notes.decrypt_explicit_folder_rows({:folders, {[b.id, empty.id], rows}}, @dek)
           ) ==
             Enum.sort(listing.explicit)
  end

  # A live folder under a dead one: its notes keep being counted, as before,
  # but the tree cannot place it.
  test "a dead ancestor: counted by its path, absent from the tree" do
    dead = row("Dead", nil, live: false)
    kid = row("Kid", dead, explicit: true)

    log =
      capture_log(fn ->
        listing = [kid, dead] |> raw([%{ref: kid.id, count: 1}]) |> Notes.folder_listing(@dek)
        assert listing.tree == []
        assert listing.explicit == []
        assert listing.counts == [%{folder: "Dead/Kid", count: 1}]
      end)

    assert log =~ "explicit folders"
  end

  test "a name that will not open leaves out its subtree and is reported once" do
    bad = row("Bad", nil, ct: :crypto.strong_rand_bytes(30))
    kids = for i <- 1..3, do: row("k#{i}", bad)
    good = row("Good", nil)

    log =
      capture_log(fn ->
        listing =
          [good, bad | kids]
          |> raw(for r <- [good | kids], do: %{ref: r.id, count: 1})
          |> Notes.folder_listing(@dek)

        assert Enum.map(listing.tree, & &1.path) == ["Good"]
        assert listing.counts == [%{folder: "Good", count: 1}]
      end)

    assert length(Regex.scan(~r/folder row did not decrypt/, log)) == 1
  end

  describe "Rows.chain_paths/3" do
    test "shared chains, whatever order the ids come in" do
      a = row("a", nil)
      b = row("b", a)
      c = row("c", b)
      expected = %{a.id => "a", b.id => "a/b", c.id => "a/b/c"}

      for ids <- [[a.id, b.id, c.id], [c.id, b.id, a.id], [b.id, c.id, a.id]],
          do: assert(Rows.chain_paths(@dek, [a, b, c], ids) == expected)
    end

    test "a moved folder marks everything below it, and nothing above" do
      a = row("a", nil)
      b = row("b", a, cascaded: false)
      c = row("c", b)

      assert Rows.chain_info(@dek, [a, b, c], [c.id, a.id, b.id]) ==
               %{a.id => {"a", false}, b.id => {"a/b", true}, c.id => {"a/b/c", true}}
    end

    test "a cycle and a missing parent are absent" do
      x = row("x", nil)
      y = row("y", x)
      loop = [%{x | parent_id: y.id}, y]
      orphan = row("o", %{id: Ecto.UUID.generate()})

      assert Rows.chain_paths(@dek, [orphan | loop], [x.id, y.id, orphan.id]) == %{}
    end

    test "the depth cap does not depend on the order of the ids" do
      rows =
        Enum.reduce(0..(WalkSql.max_depth() + 2), [], fn
          i, [] -> [row("#{i}", nil)]
          i, [parent | _] = acc -> [row("#{i}", parent) | acc]
        end)

      ids = Enum.map(rows, & &1.id)
      down = Rows.chain_paths(@dek, rows, ids)

      assert down == Rows.chain_paths(@dek, rows, Enum.reverse(ids))
      assert map_size(down) == WalkSql.max_depth() + 1
    end
  end
end
