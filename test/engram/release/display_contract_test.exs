defmodule Engram.Release.DisplayContractTest do
  @moduledoc """
  SQL phase 2 T4d (`Engram.Release.DisplayContract`): the boot step that drops
  `chunk_points.display_ct`, and every check that makes it refuse.

  The step commits DDL, so it runs outside the sandbox: each test puts the
  column back first (the migration's own `down`) and drops it on exit, which
  is how the migrated test database starts.
  """
  use Engram.DataCase, async: false

  import Engram.RealConnections, only: [hold: 1, release: 1]
  import Engram.ServiceFlagsHelpers, only: [start_flags: 1, use_source: 1]
  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.DataMigrations
  alias Engram.LegacyDisplay
  alias Engram.Release.{BootStep, DisplayContract}

  @ledger "display_contract"

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  setup do
    started_dropped? = not column?()

    unboxed(fn ->
      Enum.each(LegacyDisplay.restore_statements(), &Repo.query!/1)
      Repo.query!("DELETE FROM data_migrations WHERE name = $1", [@ledger])
    end)

    DataMigrations.reset_cache()

    on_exit(fn ->
      unboxed(fn ->
        Repo.query!("ALTER TABLE chunk_points DROP COLUMN IF EXISTS display_ct")
        :ok = DataMigrations.mark_done(@ledger, 1)
      end)

      DataMigrations.reset_cache()
    end)

    %{started_dropped?: started_dropped?}
  end

  defp run do
    [{@ledger, result}] = unboxed(fn -> BootStep.run_all(Repo, [DisplayContract.step()]) end)
    result
  end

  defp column? do
    unboxed(fn ->
      Repo.query!(
        "SELECT 1 FROM pg_attribute WHERE attrelid = 'chunk_points'::regclass " <>
          "AND attname = 'display_ct' AND NOT attisdropped"
      ).num_rows == 1
    end)
  end

  defp index? do
    unboxed(fn ->
      Repo.query!("SELECT to_regclass('public.chunk_points_with_display_index') IS NOT NULL").rows
    end) == [[true]]
  end

  # A committed row that holds a sealed copy, with `sum` as its checksum.
  defp sealed_row!(sum) do
    {user, point} =
      unboxed(fn ->
        {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
        vault = insert(:vault, user: user)

        {:ok, note} =
          Engram.Notes.upsert_note(user, vault, %{"path" => "a.md", "content" => "x"},
            actor: "api"
          )

        point = Ecto.UUID.generate()

        Repo.query!(
          "INSERT INTO chunk_points (point_id, note_id, user_id, position, display_ct, slice_sum) " <>
            "VALUES ($1, $2, $3, 0, 'sealed', $4)",
          [Ecto.UUID.dump!(point), Ecto.UUID.dump!(note.id), Ecto.UUID.dump!(user.id), sum]
        )

        {user, point}
      end)

    on_exit(fn -> Engram.CheckpointInterleave.cleanup(user.id) end)
    point
  end

  test "the migrated database starts without the column and its index", ctx do
    assert ctx.started_dropped?
    assert @ledger in Enum.map(Engram.Release.boot_steps(), & &1.name)
  end

  test "drops the column and its index, keeps the rows, and runs once" do
    point = sealed_row!(7)
    assert {column?(), index?()} == {true, true}

    assert run() == :done
    assert {column?(), index?()} == {false, false}

    assert unboxed(fn ->
             Repo.query!("SELECT slice_sum FROM chunk_points WHERE point_id = $1", [
               Ecto.UUID.dump!(point)
             ]).rows
           end) == [[7]]

    assert run() == :skipped
  end

  test "refuses while a row holds a copy and no checksum, then drops once it is gone" do
    point = sealed_row!(nil)

    log = capture_log(fn -> assert run() == :deferred end)
    assert log =~ "display_contract deferred"
    assert {column?(), index?()} == {true, true}

    unboxed(fn ->
      Repo.query!("UPDATE chunk_points SET slice_sum = 7 WHERE point_id = $1", [
        Ecto.UUID.dump!(point)
      ])
    end)

    assert run() == :done
    refute column?()
  end

  # FORCE RLS hides every row from a migrator that is no superuser and has no
  # maintenance credential: the check would read none and pass.
  test "refuses when the check cannot see every tenant" do
    _ = sealed_row!(nil)

    result =
      unboxed(fn ->
        Repo.checkout(fn ->
          Repo.query!("SET ROLE engram_app")

          try do
            session = %{repo: Repo, deadline: System.monotonic_time(:millisecond) + 10_000}
            DisplayContract.step().apply.(session)
          after
            Repo.query!("RESET ROLE")
          end
        end)
      end)

    assert result == {:defer, :rls_filters_migrator}
    assert column?()
  end

  test "a boot with the column already gone closes the ledger" do
    unboxed(fn -> Repo.query!("ALTER TABLE chunk_points DROP COLUMN display_ct") end)
    assert run() == :done
  end

  # ACCESS EXCLUSIVE queues every read behind its wait: 1 s, three tries.
  test "a busy chunk_points defers the drop within the short lock wait" do
    blocker = hold(fn -> Repo.query!("LOCK TABLE chunk_points IN ACCESS SHARE MODE") end)
    {us, result} = :timer.tc(fn -> run() end)
    release(blocker)

    assert result == :deferred
    assert column?()
    assert div(us, 1000) < 8_000, "waited #{div(us, 1000)} ms for the lock"
  end

  test "the kill switch (flag display_contract=false) stops the step" do
    _ = start_flags(%{"display_contract" => false})
    assert run() == :disabled
    assert column?()
  end

  test "an unreadable flags source stops the drop" do
    path = Path.join(System.tmp_dir!(), "disp_flags_#{System.unique_integer([:positive])}.json")
    File.write!(path, "not json")
    on_exit(fn -> File.rm(path) end)
    use_source({:file, path})

    assert run() == :disabled
    assert column?()
  end
end
