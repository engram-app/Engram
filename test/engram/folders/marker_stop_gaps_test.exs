defmodule Engram.Folders.MarkerStopGapsTest do
  # With markers stopped (S6 step 4) an empty folder is only its `folders` row:
  # the "target taken" gate and the restore count must read it.
  use Engram.DataCase, async: false

  alias Engram.{Folders, Notes, Vaults}

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    Engram.ServiceConfig.put_override(:folder_marker_stop, true)
    {:ok, vault, _} = Vaults.register_vault(user, "Gaps", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp note!(u, v, path),
    do: {:ok, _} = Notes.upsert_note(u, v, %{"path" => path, "content" => "x"}, actor: "api")

  defp mark!(u, v, names), do: {:ok, _} = Folders.create_markers(u, v, names)

  test "an empty folder onto an empty folder is a conflict", %{user: u, vault: v} do
    mark!(u, v, ["A", "B"])

    assert {:error, :conflict} = Folders.rename(u, v, "A", "B")
    assert Engram.Fixtures.explicit_folders(u, v) == ["A", "B"]
  end

  test "a folder with a note onto an empty folder is a conflict", %{user: u, vault: v} do
    mark!(u, v, ["B"])
    note!(u, v, "A/n.md")

    assert {:error, :conflict} = Folders.rename(u, v, "A", "B")
    assert {:ok, _} = Notes.get_note(u, v, "A/n.md")
  end

  # Unchanged from the marker days: a folder that only holds subfolders never
  # had a marker, so a move onto it merges.
  test "a target that is only a path to deeper notes still merges", %{user: u, vault: v} do
    note!(u, v, "A/n.md")
    note!(u, v, "B/s/m.md")

    assert {:ok, %{notes: 1}} = Folders.rename(u, v, "A", "B")
    assert {:ok, _} = Notes.get_note(u, v, "B/n.md")
  end

  test "a case-only rename of an empty folder is not its own conflict", %{user: u, vault: v} do
    mark!(u, v, ["a"])

    assert {:ok, _} = Folders.rename(u, v, "a", "A")
    assert Engram.Fixtures.explicit_folders(u, v) == ["A"]
  end

  test "a restored empty folder is counted", %{user: u, vault: v} do
    mark!(u, v, ["E"])
    op = Ecto.UUID.generate()
    {:ok, _} = Folders.delete(u, v, "E", recursive: true, op_id: op)

    assert {:ok, %{folders: 1}} = Folders.restore_op(u, v, op)
    assert Engram.Fixtures.explicit_folders(u, v) == ["E"]
    assert {:ok, %{folders: 0}} = Folders.restore_op(u, v, op)
  end

  test "a restored folder that had an old marker is counted", %{user: u, vault: v} do
    Engram.ServiceConfig.put_override(:folder_marker_stop, false)
    mark!(u, v, ["M"])
    Engram.ServiceConfig.put_override(:folder_marker_stop, true)
    op = Ecto.UUID.generate()
    {:ok, _} = Folders.delete(u, v, "M", recursive: true, op_id: op)

    assert {:ok, %{folders: 1}} = Folders.restore_op(u, v, op)
    assert Engram.Fixtures.explicit_folders(u, v) == ["M"]
  end

  test "a batch move onto an empty folder is a conflict and moves nothing",
       %{user: u, vault: v} do
    {:ok, %{folders: [%{id: a}]}} = Folders.create_markers(u, v, ["A"])
    mark!(u, v, ["T/A"])

    assert {:error, {:conflict, ^a}} = Folders.batch_move(u, v, [a], {:path, "T"})
    assert Engram.Fixtures.explicit_folders(u, v) == ["A", "T/A"]
  end
end
