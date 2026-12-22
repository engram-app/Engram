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

    due = DateTime.add(DateTime.utc_now(), -120, :second)

    Repo.insert!(
      Oban.Job.new(%{}, worker: "X", queue: :indexing)
      |> Ecto.Changeset.change(state: "available", scheduled_at: due)
    )

    :ok = Indexing.execute_queue_age()
    assert_received {@event, ^ref, %{oldest_age_s: age}, _} when age >= 120
  end
end
