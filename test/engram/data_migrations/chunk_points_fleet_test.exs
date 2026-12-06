defmodule Engram.DataMigrations.ChunkPointsFleetTest do
  # The fleet path prod takes (docs/context/fleet-path-only-data-migration-bugs.md):
  # `chunk_points_backfill` on `Engram.Repo.Maintenance` as `engram_maintenance`,
  # on real rows of two tenants. `MaintenancePoolRegistryTest` runs this pass
  # too, but its fixtures have no `chunks` rows, so there it writes nothing.
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Backfill.IdWindows
  alias Engram.Crypto
  alias Engram.DataMigrations.ChunkPoints
  alias Engram.Notes
  alias Engram.Notes.Chunk
  alias Engram.Notes.ChunkPoint
  alias Engram.Repo

  # Committed: the pool is a second connection and cannot see sandbox rows.
  setup do
    IdWindows.reset_walk(ChunkPoints.name())

    made =
      Sandbox.unboxed_run(Repo, fn ->
        for i <- 1..2 do
          {:ok, user} = Crypto.ensure_user_dek(insert(:user))
          insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
          {:ok, vault, _} = Engram.Vaults.register_vault(user, "CP#{i}", Ecto.UUID.generate())

          {:ok, note} =
            Notes.upsert_note(user, vault, %{"path" => "cp#{i}.md", "content" => "x"},
              actor: "api"
            )

          # Position 0 has no twin; position 1's twin disagrees and stays as is.
          c0 = chunk!(note, 0)
          c1 = chunk!(note, 1)

          Repo.insert!(
            %ChunkPoint{
              point_id: c1.qdrant_point_id,
              note_id: note.id,
              user_id: note.user_id,
              position: 1,
              char_start: c1.char_start,
              char_end: c1.char_end,
              token_count: 1,
              slice_sum: 42
            },
            skip_tenant_check: true
          )

          {user, note, [c0, c1]}
        end
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        for {user, _, _} <- made do
          Repo.query!("DELETE FROM oban_jobs WHERE args->>'user_id' = $1", [user.id])

          Repo.delete_all(from(v in Engram.Vaults.Vault, where: v.user_id == ^user.id),
            skip_tenant_check: true
          )

          Repo.delete!(user, skip_tenant_check: true)
        end
      end)
    end)

    Engram.Test.MaintenancePool.start!()
    %{made: made}
  end

  defp chunk!(note, position) do
    Repo.insert!(
      %Chunk{
        note_id: note.id,
        user_id: note.user_id,
        vault_id: note.vault_id,
        position: position,
        char_start: position * 10,
        char_end: position * 10 + 9,
        token_count: 7 + position,
        qdrant_point_id: Ecto.UUID.generate(),
        context_hmac: "hmac-#{position}"
      },
      skip_tenant_check: true
    )
  end

  defp points(note) do
    Sandbox.unboxed_run(Repo, fn ->
      from(p in ChunkPoint, where: p.note_id == ^note.id, order_by: p.position)
      |> Repo.all(skip_tenant_check: true)
    end)
  end

  test "the fleet pass inserts missing twins of both tenants, then closes", %{made: made} do
    test_pid = self()
    handler = {__MODULE__, make_ref()}

    # Proves the writes ran on the fleet pool, not the per-user fallback.
    :telemetry.attach(
      handler,
      [:engram, :repo, :query],
      fn _, _, %{repo: repo, query: sql}, _ ->
        if repo == Engram.Repo.Maintenance and sql =~ ~r/^INSERT INTO "chunk_points"/,
          do: send(test_pid, :fleet_write)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:more, found} = ChunkPoints.run_pass()
    assert_received :fleet_write
    assert found[:rows] >= 2

    for {_user, note, chunks} <- made do
      points = points(note)
      assert length(points) == 2

      for {p, c} <- Enum.zip(points, chunks) do
        assert p.point_id == c.qdrant_point_id
        assert p.user_id == c.user_id
      end

      [p0, p1] = points
      assert {p0.context_hmac, p0.token_count} == {nil, hd(chunks).token_count}
      # The pre-existing twin is untouched.
      assert {p1.token_count, p1.slice_sum} == {1, 42}
    end

    assert :done = drain()
  end

  defp drain(n \\ 0) do
    case ChunkPoints.run_pass() do
      :done -> :done
      {:more, _} when n < 5 -> drain(n + 1)
      other -> other
    end
  end
end
