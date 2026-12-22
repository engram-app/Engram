defmodule Engram.PromEx.IndexingQueueAgeTest do
  use Engram.DataCase, async: false

  alias Engram.PromEx.Indexing

  @event [:engram, :indexing, :queue_age]

  setup do
    ref = :telemetry_test.attach_event_handlers(self(), [@event])
    on_exit(fn -> :telemetry.detach(ref) end)
    %{ref: ref}
  end

  test "reports the oldest due :indexing job's wait, and 0 when none waits", %{ref: ref} do
    :ok = Indexing.execute_queue_age()
    assert_received {@event, ^ref, %{oldest_age_s: 0}, _}

    # The older job is the less urgent one: every priority has to be read.
    insert_due!(0, 60)
    insert_due!(9, 600)

    :ok = Indexing.execute_queue_age()
    assert_received {@event, ^ref, %{oldest_age_s: age}, _} when age >= 600
  end

  defp insert_due!(priority, seconds_ago) do
    due = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)

    Repo.insert!(
      Oban.Job.new(%{}, worker: "X", queue: :indexing, priority: priority)
      |> Ecto.Changeset.change(state: "available", scheduled_at: due)
    )
  end
end
