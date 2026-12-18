defmodule Engram.JobsOptionsTest do
  @moduledoc """
  `Engram.Jobs` is the one home of job options. Two guards:

    * every unique check carries `queue`, whatever `fields:` a policy narrows
      to. Oban's check is `WHERE state IN (..) AND <one predicate per field>`
      and `(state, queue, ...)` is the only btree it can use; without `queue`
      it seq-scans oban_jobs (prod 2026-11-03: 3.8 s, planner cost 11,016 vs
      904 with the queue).
    * no `unique:` value is written inline anywhere in lib/ but `Engram.Jobs`.
  """
  use Engram.DataCase, async: true

  alias Engram.Billing.Workers.OverrideExpirySweep
  alias Engram.Jobs

  test "a check narrowed to [:worker] is scoped to the job's queue" do
    # Same worker and args parked on another queue: not a duplicate once the
    # check carries `queue`. Without it, the real insert below conflicts.
    {:ok, _elsewhere} = Oban.insert(OverrideExpirySweep.new(%{}, queue: :events))

    {:ok, job} = Oban.insert(OverrideExpirySweep.new(%{}))
    refute job.conflict?

    # Dedup on the job's own queue is unchanged.
    {:ok, again} = Oban.insert(OverrideExpirySweep.new(%{}))
    assert again.conflict?
    assert again.id == job.id
  end

  test "every policy with narrowed fields includes :queue, once" do
    for key <- Jobs.unique_keys() -- Jobs.cross_queue_keys(),
        fields = Jobs.unique(key)[:fields] do
      assert Enum.count(fields, &(&1 == :queue)) == 1, inspect(key)
    end
  end

  # The one exception (spec 2026-12-16 section 6): attachment verifies dedupe
  # across `attachment_verify` and `attachment_verify_v3`. Any new
  # cross-queue policy must be added here on purpose, with its reason in
  # `Engram.Jobs`.
  test "only the attachment verify dedupes across queues, on worker and args" do
    assert Jobs.cross_queue_keys() == [Engram.Workers.VerifyAttachment]
    assert Jobs.unique(Engram.Workers.VerifyAttachment)[:fields] == [:worker, :args]
    refute Keyword.has_key?(Jobs.unique(Engram.Workers.VerifyAttachment), :cross_queue)
  end

  # A row for a deleted worker is dead config (R3b removed `RepathNoteIndex`
  # and its row together).
  test "every policy names a worker that exists" do
    workers =
      for key <- Jobs.unique_keys(),
          worker = if(is_tuple(key), do: elem(key, 0), else: key),
          String.starts_with?(to_string(worker), "Elixir."),
          do: worker

    assert workers != []
    assert Enum.reject(workers, &Code.ensure_loaded?/1) == []
  end

  test "overrides merge, :none never dedups, an unknown key raises" do
    assert Jobs.unique({Engram.Workers.EmbedNote, :debounced}, period: 90)[:period] == 90
    assert Jobs.unique(:none) == false
    assert_raise KeyError, fn -> Jobs.unique(:no_such_policy) end
  end

  # Inline `unique: [..]`, `unique: false`, `unique: @attr`, `unique: var`,
  # with the value on the same line or the next, and `:unique` handed to
  # Keyword.put/merge. A call to `Engram.Jobs.unique/2` is the only accepted
  # value. Matched over the whole file (comment lines dropped), not per line.
  @inline ~r/(?<![`\w])unique:\s*(?!Engram\.Jobs\.unique\(|Jobs\.unique\()\S|Keyword\.(put|merge|put_new)\([^)]*:unique\b/

  test "no unique: option is written outside Engram.Jobs" do
    # lib/mix is out: `engram.index_audit` reports a Postgres index's
    # `unique:` flag, not a job option.
    offenders =
      for path <- Path.wildcard("lib/engram{,_web}/**/*.ex"),
          path != "lib/engram/jobs.ex",
          code = code_without_comments(path),
          match <- Regex.scan(@inline, code),
          do: "#{path}: #{match |> hd() |> String.trim()}"

    assert offenders == [],
           "put the policy in Engram.Jobs' @unique and call Engram.Jobs.unique/2:\n" <>
             Enum.join(offenders, "\n")
  end

  test "the guard sees a value on the next line and Keyword.put" do
    assert Regex.match?(@inline, "new(args,\n  unique:\n    [period: 1])")
    assert Regex.match?(@inline, "Keyword.put(opts, :unique, [period: 1])")
    refute Regex.match?(@inline, "unique: Engram.Jobs.unique(__MODULE__)")
  end

  defp code_without_comments(path) do
    path
    |> File.read!()
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "#"))
    |> Enum.join("\n")
  end
end
