defmodule Engram.Notes.FolderMarkerRaceTest do
  # Concurrent `POST /folders` of the SAME folder once 500'd: the loser's insert
  # hit a unique index, which aborted the whole tenant transaction. Parallel
  # creates must all succeed and converge on one folder.
  #
  # As documented in `ensure_user_dek_race_test`, ExUnit's shared sandbox
  # serializes these tasks through a single connection, so this does NOT trigger
  # the SQL-level race in isolation, only the invariant.
  use Engram.DataCase, async: false

  alias Engram.Notes

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  test "parallel creates of the same folder all succeed, one folder",
       %{user: user, vault: vault} do
    parent = self()

    results =
      1..4
      |> Task.async_stream(
        fn _ ->
          # Allow the spawned task to use the parent's sandbox connection.
          Ecto.Adapters.SQL.Sandbox.allow(Engram.Repo, parent, self())
          Notes.create_folder_marker(user, vault, "Shared")
        end,
        max_concurrency: 4,
        ordered: false,
        timeout: 5_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.all?(results, &match?({:ok, %{id: _, folder: "Shared"}}, &1)),
           "every concurrent create must succeed (no 500/abort), got: #{inspect(results)}"

    ids = results |> Enum.map(fn {:ok, m} -> m.id end) |> Enum.uniq()

    assert length(ids) == 1,
           "expected the concurrent creates to converge on one folder, got: #{inspect(ids)}"
  end

  test "create_folder_marker is idempotent across sequential calls",
       %{user: user, vault: vault} do
    {:ok, m1} = Notes.create_folder_marker(user, vault, "Foo")
    {:ok, m2} = Notes.create_folder_marker(user, vault, "Foo")
    assert m1.id == m2.id
  end
end
