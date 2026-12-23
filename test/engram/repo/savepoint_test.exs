defmodule Engram.Repo.SavepointTest do
  use Engram.DataCase, async: true

  defp setting, do: Repo.query!("SELECT current_setting('engram.sp', true)").rows

  defp put(v), do: Repo.query!("SELECT set_config('engram.sp', $1, true)", [v])

  test "a failed statement rolls back only the block and the transaction goes on" do
    Repo.transaction(fn ->
      put("before")

      assert_raise Postgrex.Error, fn ->
        Repo.savepoint(fn ->
          put("inside")
          Repo.query!("SELECT 1/0")
        end)
      end

      assert setting() == [["before"]]
      assert Repo.savepoint(fn -> put("kept") && :result end) == :result
      assert setting() == [["kept"]]
    end)
  end

  # Without the RELEASE after ROLLBACK TO, the failed inner savepoint stays
  # open under the same name and the outer block rolls back only to it.
  test "an outer block that fails after an inner one rolls back all of its own work" do
    Repo.transaction(fn ->
      put("before")

      assert_raise RuntimeError, fn ->
        Repo.savepoint(fn ->
          put("outer")

          assert_raise Postgrex.Error, fn ->
            Repo.savepoint(fn -> Repo.query!("SELECT 1/0") end)
          end

          raise "outer"
        end)
      end

      assert setting() == [["before"]]
    end)
  end
end
