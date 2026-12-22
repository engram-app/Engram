defmodule Engram.Workers.BodyDriftAuditRunTest do
  @moduledoc """
  The flag-run full body audit (Engram#3035): off does nothing, on runs once
  fleet-wide, off mid-run stops between pages, and a restart resumes with no
  note counted twice.

  async: false: the audit reads every tenant's notes, and the flags source and
  the pressure reading are node-wide.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Engram.ServiceFlagsHelpers
  import ExUnit.CaptureLog

  alias Engram.Crypto
  alias Engram.Maintenance.Cursor
  alias Engram.Notes
  alias Engram.Notes.CrdtRegistry
  alias Engram.ServiceConfig
  alias Engram.Test.FakePressure
  alias Engram.Workers.BodyDriftAuditRun, as: Run

  @cursor "body_drift_audit"
  @event [:engram, :notes, :body_audit]
  @derive_event [:engram, :nif, :call, :stop]
  # One note per hop: `stop?` is asked after each page.
  @one_page [batch: 1, pause_ms: 0, hop_ms: -1]

  setup do
    user = insert(:user)
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "AuditRun", Ecto.UUID.generate())

    ids =
      for i <- 1..3 do
        {:ok, note} =
          Notes.upsert_note(user, vault, %{path: "Secret/#{i}.md", content: "private #{i}\n"},
            actor: "api"
          )

        on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
        CrdtRegistry.terminate_room(note.id)
        note.id
      end

    # The run's lines are :info; the test env logs warnings only.
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, @event, &__MODULE__.forward/4, self())

    on_exit(fn ->
      :telemetry.detach(handler)
      FakePressure.reset()
    end)

    %{user: user, vault: vault, ids: Enum.sort(ids)}
  end

  def forward(_event, counts, _meta, pid), do: send(pid, {:audit, counts})

  def forward_leftovers(_event, counts, _meta, pid), do: send(pid, {:leftovers, counts})

  defp flag(value), do: ServiceConfig.put_override(:body_drift_audit, value)
  defp state, do: (Cursor.get(@cursor) || %{})["state"]

  # Runs `fun` in the scanning process on every derived note.
  defp on_derive(fun) do
    handler = {__MODULE__, :derive, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        @derive_event,
        fn _event, _measurements, meta, _config -> if meta.nif == :crdt_text, do: fun.() end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    handler
  end

  test "flag off: no scan, no row, no metric" do
    log = capture_log(fn -> assert :ok = perform_job(Run, %{}) end)

    refute log =~ "body drift audit"
    assert Cursor.get(@cursor) == nil
    refute_received {:audit, _}
  end

  test "flag on: one run, counts only, then ticks only repeat the result", %{ids: ids} do
    flag(true)
    log = capture_log(fn -> assert :ok = perform_job(Run, %{}) end)

    assert log =~ "body drift audit started"
    assert log =~ "body drift audit done"
    refute log =~ "private"
    refute log =~ "Secret"
    for id <- ids, do: refute(log =~ id)

    assert_received {:audit, %{completed: 0, compared: 0}}

    assert_received {:audit,
                     %{
                       completed: 1,
                       compared: 3,
                       matched: 3,
                       mismatched: 0,
                       unexplained: 0,
                       errors: 0,
                       null_state_with_content: 0
                     } = result}

    assert state() == "done"

    # Another node's tick, or the next hour's.
    parent = self()
    on_derive(fn -> send(parent, :scanned) end)
    log = capture_log(fn -> assert :ok = perform_job(Run, %{}) end)
    refute log =~ "body drift audit"
    assert_received {:audit, ^result}
    refute_received :scanned
  end

  test "drift and unreadable notes reach the metrics", %{user: user, ids: [drifted, bad, _]} do
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: "SECRET drift\n"}, user, drifted)

    Engram.Fixtures.write_note_body!(drifted,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce
    )

    Engram.Fixtures.write_note_body!(bad,
      crdt_state_ciphertext: :crypto.strong_rand_bytes(48),
      crdt_state_nonce: :crypto.strong_rand_bytes(12)
    )

    flag(true)
    parent = self()
    handler = {__MODULE__, :reason, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:engram, :notes, :body_audit_reason],
        fn _event, %{count: n}, tags, _ -> if n > 0, do: send(parent, {:reason, n, tags}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    # Over hops, so the labels cross the stored JSON too.
    assert {:snooze, _} = Run.run(@one_page)
    assert {:snooze, _} = Run.run(@one_page)
    log = capture_log(fn -> assert :ok = Run.run() end)

    refute log =~ "SECRET"
    assert log =~ "text.text_on_both_sides.since_2026_12=1"
    assert log =~ ~r/[^_]at_risk=1/
    assert log =~ "trashed_properties_unshown=0"

    assert_received {:audit, %{completed: 1, compared: 2, matched: 1, unexplained: 1, errors: 1}}

    assert Cursor.get(@cursor)["snapshot"]["at_risk"] == 1
    assert Run.measurements() -- Enum.uniq(Run.measurements()) == []
    for key <- [:at_risk, :trashed_properties_unshown], do: assert(key in Run.measurements())

    tags = %{scope: :live, kind: :text, reason: :text_on_both_sides, age: :since_2026_12}
    assert_received {:reason, 1, ^tags}

    assert %{
             "classes" => %{"unexplained" => 1},
             "reasons" => %{"text.text_on_both_sides.since_2026_12" => 1},
             "errors" => %{"decrypt" => 1}
           } = Cursor.get(@cursor)["snapshot"]
  end

  test "every live note is accounted for next to the live total",
       %{user: user, vault: vault, ids: [no_state, _, _]} do
    {:ok, other} =
      Notes.upsert_note(user, vault, %{path: "Secret/data.txt", content: "raw\n"}, actor: "api")

    on_exit(fn -> CrdtRegistry.terminate_room(other.id) end)

    Engram.Fixtures.write_note_body!(no_state, crdt_state_ciphertext: nil, crdt_state_nonce: nil)

    flag(true)
    # Over a hop, so the new counts cross the stored JSON too.
    assert {:snooze, _} = Run.run(@one_page)
    assert_received {:audit, %{completed: 0, live: 0, scanned: 1}}
    log = capture_log(fn -> assert :ok = Run.run() end)

    assert log =~ "live=4"
    assert_received {:audit, %{completed: 1} = r}
    assert %{live: 4, scanned: 4, compared: 2, not_projectable: 1} = r
    assert r.null_state_with_content == 1

    assert r.scanned ==
             r.compared + r.tail + r.tail_only + r.not_projectable + r.empty +
               r.null_state_with_content + r.errors
  end

  test "trashed notes resume over hops and reach the done line and the metrics apart",
       %{user: user, vault: vault, ids: [only, _, _]} do
    for i <- 1..2, do: :ok = Notes.delete_note(user, vault, "Secret/#{i}.md")

    trashed =
      Repo.all(from(n in Engram.Notes.Note, where: not is_nil(n.deleted_at), select: n.id),
        skip_tenant_check: true
      )

    assert only in trashed
    Engram.Fixtures.write_note_body!(only, crdt_state_ciphertext: nil, crdt_state_nonce: nil)

    flag(true)
    # One note a hop: both groups and the coverage cross the stored JSON.
    assert {:snooze, _} = Run.run([settle_s: 0] ++ @one_page)
    assert_received {:audit, %{completed: 0, met: 0, unmet: 0}}
    assert_received {:audit, %{completed: 0, met: 1, unmet: 2, trashed_total: 0}}
    assert {:snooze, _} = Run.run(@one_page)
    assert_received {:audit, %{completed: 0, met: 2, unmet: 1}}
    log = capture_log(fn -> assert :ok = Run.run() end)

    assert log =~ "trashed_scanned=2"
    assert log =~ "trashed_total=2"
    assert_received {:audit, %{completed: 1} = r}
    assert %{live: 1, scanned: 1, null_state_with_content: 0, errors: 0} = r
    assert %{total: 3, total_end: 3, met: 3, unmet: 0, gone: 0} = r

    assert %{
             trashed_total: 2,
             trashed_scanned: 2,
             trashed_null_state_with_content: 1,
             trashed_errors: 0
           } = r
  end

  # `BodyRead` reads the state alone, tail or not, so both of these would
  # change or lose text once `content_ct` goes: neither may read as a pass.
  test "drift under a tail and a board only in the stored body reach the metrics",
       %{user: user, vault: vault, ids: [tailed, _, _]} do
    seal = fn id, text ->
      {:ok, enc} = Crypto.encrypt_note_fields(%{content: text}, user, id)

      Engram.Fixtures.write_note_body!(id,
        content_ciphertext: enc.content_ciphertext,
        content_nonce: enc.content_nonce
      )
    end

    seal.(tailed, "SECRET drift\n")

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.insert!(%Engram.Notes.CrdtUpdateLog{
          note_id: tailed,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: :crypto.strong_rand_bytes(32),
          update_nonce: :crypto.strong_rand_bytes(12),
          inserted_at: DateTime.utc_now()
        })
      end)

    {:ok, board} =
      Notes.upsert_note(
        user,
        vault,
        %{path: "Secret/b.canvas", content: ~s({"nodes":[],"edges":[]})},
        actor: "api"
      )

    on_exit(fn -> CrdtRegistry.terminate_room(board.id) end)
    CrdtRegistry.terminate_room(board.id)

    seal.(
      board.id,
      ~s({"nodes":[{"id":"a","type":"text","text":"x","x":0,"y":0}],"edges":[]})
    )

    flag(true)
    # Over a hop, so both counts cross the stored JSON.
    assert {:snooze, _} = Run.run(@one_page)
    log = capture_log(fn -> assert :ok = Run.run() end)

    assert log =~ "tail_unexplained=1"
    assert log =~ "canvas_blank_with_body=1"
    assert log =~ "canvas_board_only_in_body=1"
    assert log =~ "canvas_board_beside_keys=0"

    assert_received {:audit,
                     %{
                       completed: 1,
                       unexplained: 0,
                       tail: 1,
                       tail_unexplained: 1,
                       canvas_blank_with_body: 1
                     }}
  end

  test "flag off and the hop's end both stop inside a page, losing no note" do
    flag(true)
    # The default page holds all three notes.
    assert {:snooze, _} = Run.run(hop_ms: -1)
    assert %{"scanned" => 1} = Cursor.get(@cursor)["snapshot"]
    assert :ok = Run.run()
    assert_received {:audit, %{completed: 1, compared: 3, live: 3}}

    flag(false)
    assert :ok = Run.run()
    flag(true)
    on_derive(fn -> flag(false) end)
    log = capture_log(fn -> assert :ok = Run.run() end)
    assert log =~ "body drift audit stopped"
    assert log =~ "scanned=1"
    assert Cursor.get(@cursor) == nil
  end

  test "flag off after a finished run says it re-armed and withdraws the result" do
    flag(true)
    assert :ok = Run.run()
    assert_received {:audit, %{completed: 1}}

    flag(false)
    assert capture_log(fn -> assert :ok = Run.run() end) =~ "body drift audit re-armed"
    assert_received {:audit, %{completed: 0, compared: 3}}
    refute_received {:audit, %{completed: 1}}
  end

  # An older build's row has no count for this build's newer gates.
  test "a result without this build's gates is dropped, and the audit runs again" do
    flag(true)
    capture_log(fn -> assert :ok = Run.run() end)
    row = Cursor.get(@cursor)

    for lacks <- ["frontmatter_lost_comment", "trashed", "met_total"],
        {state, line} <- [{"done", "re-armed"}, {"running", "result=older_build"}] do
      old = Map.update!(row, "snapshot", &Map.delete(&1, lacks))
      :ok = Cursor.put(@cursor, %{old | "state" => state})
      log = capture_log(fn -> assert :ok = Run.run() end)

      assert log =~ line
      assert log =~ "body drift audit started"
      assert %{"state" => "done", "run_id" => id, "snapshot" => snapshot} = Cursor.get(@cursor)
      assert id != row["run_id"]
      assert %{"scanned" => 3, "frontmatter_lost_comment" => 0, "trashed" => %{}} = snapshot
    end
  end

  # The row release 0.121.0 left in prod: a done run with `unexplained` notes.
  test "the first prod run's row is dropped and a new run starts on the same tick" do
    flag(true)

    old = %{
      "run_id" => Ecto.UUID.generate(),
      "started_at" => System.system_time(:second) - 3600,
      "state" => "done",
      "snapshot" => %{
        "scanned" => 9,
        "compared" => 8,
        "matched" => 5,
        "mismatched" => 3,
        "unexplained" => 2,
        "tail_only" => 0,
        "null_state_with_content" => 0,
        "not_projectable" => 1,
        "empty" => 0,
        "live" => 9,
        "canvas_blank_with_body" => 0,
        "tail" => %{"matched" => 0, "mismatched" => 0, "unexplained" => 0},
        "classes" => %{"unexplained" => 2, "canvas_blank" => 1},
        "errors" => %{},
        "last_id" => Ecto.UUID.generate()
      }
    }

    :ok = Cursor.put(@cursor, old)
    log = capture_log(fn -> assert :ok = Run.run() end)

    assert log =~ "body drift audit re-armed"
    assert log =~ "body drift audit started"
    assert_received {:audit, %{completed: 0, unexplained: 2}}

    assert %{
             "state" => "done",
             "run_id" => id,
             "snapshot" => %{"scanned" => 3, "unexplained" => 0}
           } =
             Cursor.get(@cursor)

    assert id != old["run_id"]
  end

  test "an older build's result is withdrawn with the flag off too" do
    flag(true)
    capture_log(fn -> assert :ok = Run.run() end)
    old = Cursor.get(@cursor)

    :ok =
      Cursor.put(
        @cursor,
        Map.update!(old, "snapshot", &Map.delete(&1, "frontmatter_lost_comment"))
      )

    assert_received {:audit, %{completed: 1}}
    flag(false)
    capture_log(fn -> assert :ok = Run.run() end)

    assert_received {:audit, %{completed: 0}}
    assert Cursor.get(@cursor) == nil
  end

  describe "the leftovers switch" do
    setup do
      handler = {__MODULE__, :leftovers, make_ref()}
      event = [:engram, :notes, :body_audit_leftovers]
      :ok = :telemetry.attach(handler, event, &__MODULE__.forward_leftovers/4, self())
      on_exit(fn -> :telemetry.detach(handler) end)
    end

    defp leftovers(value), do: ServiceConfig.put_override(:body_audit_leftovers, value)

    test "off: a run has no trace of the count, and its saved result outlives a deploy" do
      flag(true)
      log = capture_log(fn -> assert :ok = Run.run() end)
      refute log =~ "leftover"
      refute_received {:leftovers, _}

      # The next tick, on this build, of a row without the count: main's.
      row = Cursor.get(@cursor)
      refute is_map_key(row["snapshot"], "leftovers")
      parent = self()
      on_derive(fn -> send(parent, :scanned) end)
      refute capture_log(fn -> assert :ok = Run.run() end) =~ "body drift audit"
      assert Cursor.get(@cursor) == row
      refute_received :scanned
    end

    test "off: a run half way goes on where it was" do
      flag(true)
      capture_log(fn -> assert {:snooze, _} = Run.run(@one_page) end)
      %{"run_id" => id, "snapshot" => %{"met" => 1}} = Cursor.get(@cursor)

      capture_log(fn -> assert :ok = Run.run() end)
      assert %{"run_id" => ^id, "state" => "done", "snapshot" => all} = Cursor.get(@cursor)
      assert %{"met" => 3, "scanned" => 3} = all
    end

    test "turned on: a saved result or a run half way starts over, counting" do
      for {opts, line} <- [{[], "re-armed"}, {@one_page, "result=leftovers_on"}] do
        flag(true)
        leftovers(false)
        capture_log(fn -> Run.run(opts) end)
        %{"run_id" => old} = Cursor.get(@cursor)
        refute_received {:leftovers, _}

        leftovers(true)
        log = capture_log(fn -> assert :ok = Run.run() end)
        assert log =~ line
        assert log =~ "leftover_any_notes=0"
        assert %{"run_id" => new, "state" => "done", "snapshot" => snapshot} = Cursor.get(@cursor)
        assert new != old
        assert %{"scanned" => 3, "leftovers" => %{}} = snapshot
        assert_received {:leftovers, %{completed: 0}}
        assert_received {:leftovers, %{completed: 1, leftover_any_notes: 0}}

        # Once: the next tick only repeats it.
        capture_log(fn -> assert :ok = Run.run() end)
        assert %{"run_id" => ^new} = Cursor.get(@cursor)
        assert_received {:leftovers, %{completed: 1}}

        flag(false)
        capture_log(fn -> assert :ok = Run.run() end)
        assert_received {:leftovers, %{completed: 0}}
      end
    end

    test "turned off: the count goes, the audit's result or progress stays" do
      for opts <- [[], @one_page] do
        flag(true)
        leftovers(true)
        capture_log(fn -> Run.run(opts) end)
        row = Cursor.get(@cursor)
        assert is_map_key(row["snapshot"], "leftovers")
        flush()

        leftovers(false)
        log = capture_log(fn -> assert :ok = Run.run() end)
        refute log =~ "leftover"
        refute log =~ "audit started"
        refute_received {:leftovers, _}

        now = Cursor.get(@cursor)
        assert now["run_id"] == row["run_id"]
        refute is_map_key(now["snapshot"], "leftovers")
        assert now["snapshot"]["met"] == 3
        if opts == [], do: assert(now["snapshot"] == Map.delete(row["snapshot"], "leftovers"))

        flag(false)
        capture_log(fn -> assert :ok = Run.run() end)
      end
    end

    defp flush do
      receive do
        _ -> flush()
      after
        0 -> :ok
      end
    end
  end

  test "a second node cannot queue a second run, even while the first executes" do
    assert {:ok, %{conflict?: false, id: id}} = Oban.insert(Run.new(%{}))
    assert {:ok, %{conflict?: true, id: ^id}} = Oban.insert(Run.new(%{}))

    Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [state: "executing"])
    assert {:ok, %{conflict?: true, id: ^id}} = Oban.insert(Run.new(%{}))
  end

  test "flag off mid-run stops before the next page and re-arms" do
    flag(true)
    on_derive(fn -> flag(false) end)

    log = capture_log(fn -> assert :ok = Run.run(batch: 1, pause_ms: 0) end)

    assert log =~ "body drift audit stopped"
    refute log =~ "body drift audit done"
    assert_received {:audit, %{completed: 0, compared: 1}}
    refute_received {:audit, %{completed: 1}}
    assert Cursor.get(@cursor) == nil
  end

  test "flag off between hops drops the progress, and the next flip starts over" do
    flag(true)
    assert {:snooze, _} = Run.run(@one_page)
    assert state() == "running"

    flag(false)
    assert capture_log(fn -> assert :ok = Run.run() end) =~ "body drift audit stopped"
    assert Cursor.get(@cursor) == nil

    flag(true)
    assert :ok = Run.run()
    assert_received {:audit, %{completed: 1, compared: 3}}
  end

  test "off then on after a finished run starts a fresh full run with its own id" do
    flag(true)
    assert :ok = Run.run()
    first = Cursor.get(@cursor)

    flag(false)
    assert :ok = Run.run()
    assert Cursor.get(@cursor) == nil

    flag(true)
    parent = self()
    on_derive(fn -> send(parent, :scanned) end)
    # Over a hop, so the id is seen to survive a resume.
    assert {:snooze, _} = Run.run(@one_page)
    %{"run_id" => id, "started_at" => at} = Cursor.get(@cursor)
    log = capture_log(fn -> assert :ok = Run.run() end)

    second = Cursor.get(@cursor)
    assert %{"state" => "done", "run_id" => ^id, "started_at" => ^at} = second
    assert id != first["run_id"]
    assert second["snapshot"]["compared"] == 3
    for _ <- 1..3, do: assert_received(:scanned)

    assert log =~ "run_id=#{id}"
    assert log =~ "started_at=#{at |> DateTime.from_unix!() |> DateTime.to_iso8601()}"
    refute log =~ first["run_id"]
    assert_received {:audit, %{completed: 1, compared: 3, started_at_unix: ^at}}
  end

  test "a hop killed half way resumes from the last snapshot, counting each note once",
       %{ids: [first | _]} do
    flag(true)
    assert {:snooze, _} = Run.run(@one_page)
    assert Cursor.get(@cursor)["snapshot"]["last_id"] == first

    # The node dies while the second hop scans.
    handler = on_derive(fn -> Process.exit(self(), :kill) end)
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", [parent])
        Run.run(batch: 1, pause_ms: 0)
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    :telemetry.detach(handler)

    assert %{"state" => "running", "snapshot" => %{"compared" => 1, "last_id" => ^first}} =
             Cursor.get(@cursor)

    log = capture_log(fn -> assert :ok = Run.run() end)
    refute log =~ "body drift audit started"
    assert log =~ "body drift audit done"
    assert_received {:audit, %{completed: 1, compared: 3, matched: 3}}
  end

  # What prod does: hundreds of unexplained notes, several reasons and both ages,
  # with a stored snapshot between the hops and a node that dies half way.
  test "the counts per reason add up over many hops and a killed one, live and trashed apart",
       %{user: user, vault: vault} do
    cards = fn ids ->
      ~s({"nodes":[#{Enum.map_join(ids, ",", &~s({"id":"n#{&1}","type":"text","text":"t"}))}],"edges":[]})
    end

    drifts = [
      {"text.text_on_both_sides", "md", "a\n", "b\n"},
      {"text.text_only_in_body", "md", "a\n", "a\nb\n"},
      {"canvas.board_only_in_body", "canvas", ~s({"k":1,"nodes":[],"edges":[]}), cards.([1])},
      {"canvas.cards_only_in_body", "canvas", cards.([1]), cards.([1, 2])}
    ]

    # Mixed on purpose, so every stretch of the walk holds several labels, live
    # and trashed.
    notes =
      for round <- 1..4,
          {{reason, ext, state, body}, i} <- Enum.with_index(drifts, 1),
          round <= i,
          scope <- [:live, :trashed],
          scope == :live or i > 1 do
        path = "Secret/r#{round}-#{i}-#{scope}.#{ext}"
        {:ok, n} = Notes.upsert_note(user, vault, %{path: path, content: state}, actor: "api")
        on_exit(fn -> CrdtRegistry.terminate_room(n.id) end)
        CrdtRegistry.terminate_room(n.id)
        if scope == :trashed, do: :ok = Notes.delete_note(user, vault, path)
        {:ok, enc} = Crypto.encrypt_note_fields(%{content: body}, user, n.id)

        Engram.Fixtures.write_note_body!(n.id,
          content_ciphertext: enc.content_ciphertext,
          content_nonce: enc.content_nonce
        )

        age = if round == 1, do: "before_2026_12", else: "since_2026_12"
        {n.id, scope, "#{reason}.#{age}"}
      end

    old = for {id, _scope, label} <- notes, label =~ "before", do: id

    Repo.update_all(
      from(n in Engram.Notes.Note, where: n.id in ^old),
      [set: [created_at: ~U[2026-11-30 23:59:59.000000Z]]],
      skip_tenant_check: true
    )

    want = fn scope -> for({_, ^scope, label} <- notes, do: label) |> Enum.frequencies() end
    assert map_size(want.(:live)) == 7
    assert map_size(want.(:trashed)) == 6

    flag(true)
    hops = fn n -> for _ <- 1..n, do: assert({:snooze, _} = Run.run(@one_page)) end
    hops.(5)
    before = Cursor.get(@cursor)
    assert before["snapshot"]["unexplained"] > 0

    # The node dies after it has counted six more notes in memory, canvases too
    # (only the text notes pass this event).
    parent = self()

    handler =
      on_derive(fn ->
        seen = Process.get(:derived, 0) + 1
        Process.put(:derived, seen)

        if seen == 3 do
          send(parent, :died_scanning)
          Process.exit(self(), :kill)
        end
      end)

    capture_log(fn ->
      {pid, ref} =
        spawn_monitor(fn ->
          Process.put(:"$callers", [parent])
          Run.run(batch: 1, pause_ms: 0)
        end)

      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    end)

    :telemetry.detach(handler)
    assert_received :died_scanning
    assert Cursor.get(@cursor) == before

    hops.(8)
    reasons = {__MODULE__, :reasons, make_ref()}

    :ok =
      :telemetry.attach(
        reasons,
        [:engram, :notes, :body_audit_reason],
        fn _event, %{count: n}, tags, _ -> if n > 0, do: send(parent, {:reason, n, tags}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(reasons) end)
    capture_log(fn -> assert :ok = Run.run() end)

    assert %{"state" => "done", "snapshot" => live} = Cursor.get(@cursor)
    trashed = live["trashed"]
    assert live["met"] == length(notes) + 3

    for {scope, tally} <- [live: live, trashed: trashed] do
      assert tally["reasons"] == want.(scope)
      assert tally["unexplained"] == tally["reasons"] |> Map.values() |> Enum.sum()
      assert tally["unexplained"] == Enum.count(notes, &(elem(&1, 1) == scope))
    end

    # The gauges of the last hop say the same.
    gauges = received_reasons()

    for scope <- [:live, :trashed] do
      assert want.(scope) ==
               for(
                 {n, %{scope: ^scope} = t} <- gauges,
                 into: %{},
                 do: {"#{t.kind}.#{t.reason}.#{t.age}", n}
               )
    end
  end

  defp received_reasons do
    receive do
      {:reason, n, tags} -> [{n, tags} | received_reasons()]
    after
      0 -> []
    end
  end

  test "database pressure holds the hop, and never past its time" do
    flag(true)
    FakePressure.set(%{queue_ms: 10_000})

    assert {:snooze, _} = Run.run(hop_ms: -1, hold_ms: 1)
    assert Cursor.get(@cursor)["snapshot"]["scanned"] == 0
  end

  test "a start count that gave up waiting for a quiet database is not a pass" do
    flag(true)
    FakePressure.set(%{xact_s: 400})
    capture_log(fn -> assert {:snooze, _} = Run.run(begin_wait_ms: 0, hop_ms: -1, hold_ms: 1) end)
    FakePressure.reset()

    # Across the stored JSON, to the ending the pass is read from.
    log = capture_log(fn -> assert :ok = Run.run() end)
    assert log =~ ~r/counted_under_pressure=1.* body drift audit done/
    assert_received {:audit, %{completed: 1, counted_under_pressure: 1, unmet: 0}}

    flag(false)
    assert :ok = Run.run()
    flag(true)
    assert :ok = Run.run()
    assert_received {:audit, %{completed: 1, counted_under_pressure: 0}}
  end

  # A node that just booted serves an empty flags map: reading it as "off"
  # would forget a run (or re-run a finished one) on every deploy.
  test "a node whose flags have not loaded touches nothing" do
    flag(true)
    assert {:snooze, _} = Run.run(@one_page)
    running = Cursor.get(@cursor)

    use_source({:file, "/nonexistent/service_flags.json"})
    flag(false)
    assert {:snooze, _} = Run.run()
    assert Cursor.get(@cursor) == running

    Cursor.put(@cursor, %{running | "state" => "done"})
    assert :ok = Run.run()
    assert state() == "done"
  end
end
