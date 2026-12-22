defmodule Engram.Notes.WriteMetricTest do
  use Engram.DataCase, async: false

  alias Engram.Notes
  alias Engram.Notes.WriteMetric

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    ref = :telemetry_test.attach_event_handlers(self(), [WriteMetric.event()])
    on_exit(fn -> :telemetry.detach(ref) end)
    %{user: user, vault: insert(:vault, user: user), ref: ref}
  end

  test "an edit is counted under its actor, an api key under \"api\"", ctx do
    %{user: user, vault: vault, ref: ref} = ctx
    attrs = %{"path" => "a.md", "content" => "one"}
    {:ok, _} = Notes.upsert_note(user, vault, attrs, actor: "mcp")
    refute_received {[:engram, :notes, :write], ^ref, _, _}
    {:ok, _} = Notes.upsert_note(user, vault, %{attrs | "content" => "two"}, actor: "api:7")

    assert_received {[:engram, :notes, :write], ^ref, %{count: 1}, %{cause: "api"}}
  end

  test "causes are a closed set", %{ref: ref} do
    :ok = WriteMetric.count("surprise")
    assert_received {[:engram, :notes, :write], ^ref, _, %{cause: "other"}}
  end
end
