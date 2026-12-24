defmodule Engram.Folders.MovedReadsBudgetTest do
  # S5 readers (Engram#2523), re-review of #2610: with NO folder moved without
  # a cascade (every vault until the writer ships) the shown-path checks must
  # cost nothing. These counts are #2606's (8e37db921), measured on its lib:
  # the moved-vault probe rides an existing read instead of adding one.
  # async: false: another test emptying a node cache mid-count would show
  # up as a statement.
  use Engram.DataCase, async: false

  alias Engram.{Crypto, Folders, Notes, QueryRecorder}

  # Release P (`path_contracted`, prod): a live note stores no path, so these
  # counts are no longer "nothing". Per operation, each a real statement:
  #   * same 3 -> 5: the note's folder chain, twice (its shown path for the
  #     compare, then the path of the row handed back);
  #   * relocate 45 -> 51: that chain in the claim, in the write (twice, as
  #     above) and in the after-transaction index settle, plus the folder walk
  #     of the target path in the claim and in the write;
  #   * resurrect 27 -> 30: "is the target path held" is the moved probe, the
  #     by-path probe, the folder walk and the name read instead of the one
  #     `notes_path_live` statement;
  #   * restore 54 -> 62: each of its two "which paths are held" reads
  #     (`Notes.ids_at/3`: the plan, the index claim) is a walk and a name read
  #     in one tenant transaction and the moved probe in another (7 with their
  #     enters and exits) instead of one stored-key statement (3).
  @same 5
  # +7 for the relocate's after-transaction settle (#2622): one roomless index
  # fold reading the committed row. Constant per relocate.
  # S6 step 3's one hash per path (`PathHmacs.put/2`) costs +1 per newly
  # created folder LEVEL while the write stop is inert; with it on (as here)
  # a new row has no hash, so no statement.
  @relocate 51
  # +1 for the resurrect race fix (#2609): the moved-folder bit read with the
  # row can be a stale `false`, so it is re-read under the vault seq lock.
  # That one statement (`moved_or_keyed/4`) also probes `notes_path_live` for
  # a live note keyed at the target, so a taken path is refused before the
  # write.
  # The same: +1 per new folder level only while the stop is inert.
  # +1 each for the revival's `note_attrs` replace (#3067): one DELETE per
  # revived batch (a resurrect, a restore chunk), not per note, so an old
  # value the trash kept cannot outlive new frontmatter.
  @resurrect 30
  # +1: the trash window's switch date (`Engram.Trash.switch_at/0`), one
  # primary-key read per restore, not per note.
  @restore 63

  setup {Engram.Fixtures, :cached_write_gates}

  setup do
    # Fresh node caches (as query_budget_test.exs), so the warm-up refills
    # every entry and none expires before the measured call.
    Engram.DataCase.clear_request_caches()
    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp put!(user, vault, path) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => path}, actor: "api")

    note
  end

  defp assert_statements(budget, fun) do
    {_, queries} = QueryRecorder.record(fun)
    me = self()
    sent = for %{pid: ^me} = q <- queries, q.sql not in ["begin", "commit"], do: q
    assert length(sent) == budget, "#{length(sent)} statements\n" <> QueryRecorder.format(sent)
  end

  # Node caches (the names ledger, plans) are warmed by one identical call
  # first, so a cold or expired entry never shows up as a statement.
  test "a CRDT create of a known note at its own path", %{user: u, vault: v} do
    w = put!(u, v, "A/w.md")
    {:ok, _} = Notes.genesis_crdt_note(u, v, w.id, "A/w.md")
    n = put!(u, v, "A/x.md")
    assert_statements(@same, fn -> {:ok, _} = Notes.genesis_crdt_note(u, v, n.id, "A/x.md") end)
  end

  test "a CRDT relocate", %{user: u, vault: v} do
    w = put!(u, v, "A/w.md")
    {:ok, _} = Notes.genesis_crdt_note(u, v, w.id, "W/w.md")
    n = put!(u, v, "A/y.md")

    assert_statements(@relocate, fn ->
      {:ok, _} = Notes.genesis_crdt_note(u, v, n.id, "B/y.md")
    end)
  end

  test "a CRDT resurrect at another path", %{user: u, vault: v} do
    w = put!(u, v, "A/w.md")
    :deleted = Notes.delete_note_reporting(u, v, "A/w.md")
    {:ok, _} = Notes.genesis_crdt_note(u, v, w.id, "W/w.md")
    n = put!(u, v, "A/z.md")
    :deleted = Notes.delete_note_reporting(u, v, "A/z.md")

    assert_statements(@resurrect, fn ->
      {:ok, _} = Notes.genesis_crdt_note(u, v, n.id, "C/z.md")
    end)
  end

  test "an undo of a three-note delete", %{user: u, vault: v} do
    _ = Folders.restore_op(u, v, delete_three!(u, v, "W"))
    op = delete_three!(u, v, "D")
    assert_statements(@restore, fn -> Folders.restore_op(u, v, op) end)
  end

  defp delete_three!(u, v, folder) do
    op = Ecto.UUID.generate()

    for name <- ["a", "b", "c"], p = "#{folder}/#{name}.md" do
      put!(u, v, p)
      :deleted = Notes.delete_note_reporting(u, v, p, op_id: op)
    end

    op
  end
end
