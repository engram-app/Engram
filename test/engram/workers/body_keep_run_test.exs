defmodule Engram.Workers.BodyKeepRunTest do
  @moduledoc """
  The flag-run copy of old stored bodies into version history (#3035): what is
  not proven equal gets a copy that reads back, a dry run and a second run
  write nothing, and a note without a copy is always counted.

  async: false: it walks every tenant's notes, and the flags source and the
  pressure reading are node-wide.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Engram.{Crypto, Notes, Repo, ServiceConfig}
  alias Engram.Crypto.HMAC
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.{CrdtRegistry, Revision, Revisions}
  alias Engram.Test.FakePressure
  alias Engram.Workers.BodyKeepRun, as: Run
  alias Engram.Workers.FinalizeRevision

  @event [:engram, :notes, :body_keep]
  @copy_event [:engram, :notes, :drifted_body]
  @shown "---\nkept: 1\n---\nhello\n"
  @old "---\nkept: 1\nlost: SECRET\n---\nhello\n"

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Keep", Ecto.UUID.generate())

    level = Logger.level()
    Logger.configure(level: :info)
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, @event, &__MODULE__.forward/4, self())

    on_exit(fn ->
      Logger.configure(level: level)
      :telemetry.detach(handler)
      FakePressure.reset()
      Application.delete_env(:engram, :drifted_body_copy_fun)
    end)

    %{user: user, vault: vault}
  end

  def forward(_event, counts, _meta, pid), do: send(pid, {:keep, counts})

  defp mode(value), do: ServiceConfig.put_override(:body_keep, value)

  # A whole run in `mode`, its result and log.
  defp run!(mode, opts \\ []) do
    mode("off")
    capture_log(fn -> assert :ok = Run.run() end)
    mode(mode)
    log = capture_log(fn -> assert :ok = Run.run(opts) end)
    row = Cursor.get("body_keep")
    assert row["state"] == "done"
    {row["snapshot"], log}
  end

  defp make(user, vault, path, shown, old \\ nil) do
    {:ok, n} = Notes.upsert_note(user, vault, %{"path" => path, "content" => shown}, actor: "api")
    on_exit(fn -> CrdtRegistry.terminate_room(n.id) end)
    CrdtRegistry.terminate_room(n.id)
    if old, do: old_body!(user, n.id, old)
    n.id
  end

  # The stored body alone, as an old release left it.
  defp old_body!(user, id, text) do
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: text}, user, id)

    Engram.Fixtures.write_note_body!(id,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce
    )
  end

  defp raw(user, id) do
    {:ok, raw} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(id) end)
    raw
  end

  defp copies(user, id) do
    {:ok, revs} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(from(r in Revision, where: r.note_id == ^id and r.origin == "drift"))
      end)

    revs
  end

  defp texts(user, id) do
    for copy <- copies(user, id) do
      {:ok, text} = Revisions.decrypt_pending(copy, user)
      text
    end
  end

  test "off by default: no walk, no row, no metric", %{user: u, vault: v} do
    id = make(u, v, "Secret/a.md", @shown, @old)
    assert capture_log(fn -> assert :ok = perform_job(Run, %{}) end) == ""
    assert Cursor.get("body_keep") == nil
    assert copies(u, id) == []
    refute_received {:keep, _}
  end

  test "a dry run counts and writes nothing", %{user: u, vault: v} do
    id = make(u, v, "Secret/a.md", @shown, @old)
    make(u, v, "Secret/same.md", @shown)
    {counts, log} = run!("dry_run")

    assert %{"met" => 2, "equal" => 1, "would_save" => 1, "saved" => 0, "not_saved" => 0} = counts
    assert counts["why"] == %{"differs" => 1}
    assert copies(u, id) == []
    assert_received {:keep, %{completed: 1, dry_run: 1, would_save: 1}}
    for word <- ["SECRET", "Secret", "hello", id], do: refute(log =~ word)
  end

  test "every body not proven equal gets a copy that reads back", %{user: u, vault: v} do
    board = ~s({"nodes":[{"id":"n","type":"text","text":"t"}],"edges":[]})

    olds = %{
      make(u, v, "a.md", @shown) => {@old, "differs"},
      # Formatting only, by the audit's word: still copied.
      make(u, v, "b.md", @shown) => {"---\nkept:   1\n---\nhello\n", "differs"},
      make(u, v, "c.canvas", board) => {~s({ "nodes": [], "edges": [], "x": 1 }), "differs"},
      make(u, v, "d.txt", "plain") => {"plain", "other_file"},
      make(u, v, "e.md", @shown) => {@old, "no_state"},
      make(u, v, "f.md", @shown) => {@old, "underivable"},
      make(u, v, "trashed.md", @shown) => {@old, "differs"}
    }

    for {id, {old, why}} <- olds do
      old_body!(u, id, old)

      case why do
        "no_state" ->
          Engram.Fixtures.write_note_body!(id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)

        "underivable" ->
          Engram.Fixtures.write_note_body!(id,
            crdt_state_ciphertext: :crypto.strong_rand_bytes(64)
          )

        _ ->
          :ok
      end
    end

    :ok = Notes.delete_note(u, v, "trashed.md")
    same = make(u, v, "same.md", @shown)
    empty = make(u, v, "empty.md", "")
    before = for {id, _} <- olds, do: raw(u, id)

    {counts, _log} = run!("on")

    assert %{"met" => 9, "saved" => 7, "equal" => 1, "empty" => 1, "not_saved" => 0} = counts

    assert counts["why"] ==
             %{"differs" => 4, "other_file" => 1, "no_state" => 1, "underivable" => 1}

    for {id, {old, _}} <- olds, do: assert({id, texts(u, id)} == {id, [old]})
    assert copies(u, same) ++ copies(u, empty) == []
    # No note is touched.
    assert before == for({id, _} <- olds, do: raw(u, id))
  end

  test "a second run copies nothing, from the row or from storage", %{user: u, vault: v} do
    id = make(u, v, "a.md", @shown, @old)
    {%{"saved" => 1}, _} = run!("on")
    {%{"saved" => 0, "already_saved" => 1, "not_saved" => 0}, _} = run!("on")

    [copy] = copies(u, id)
    assert :ok = FinalizeRevision.finalize_one(copy.id, u)
    [%{pending_ciphertext: nil, storage_key: key}] = copies(u, id)

    {%{"already_saved" => 1, "would_save" => 0, "not_saved" => 0}, _} = run!("dry_run")

    # A copy whose blob is gone is no copy.
    :ok = Engram.Storage.adapter().delete(key)
    {counts, _} = run!("on")
    assert %{"already_saved" => 0, "saved" => 0, "not_saved" => 1} = counts
    assert counts["not_saved_why"] == %{"unverified" => 1}
  end

  test "a note at the cap keeps its copies and is counted, dry run too", %{user: u, vault: v} do
    id = make(u, v, "Secret/a.md", @shown)

    for n <- 1..Revisions.max_drift_copies() do
      old_body!(u, id, "old #{n}\n")
      {%{"saved" => 1}, _} = run!("on")
    end

    kept = copies(u, id)
    old_body!(u, id, @old)

    for mode <- ["dry_run", "on"] do
      {counts, log} = run!(mode)
      assert %{"saved" => 0, "would_save" => 0, "not_saved" => 1} = counts
      assert counts["not_saved_why"] == %{"full" => 1}
      assert log =~ "body keep not saved"
      assert log =~ HMAC.hash_id(id)
      for word <- ["SECRET", "Secret", id], do: refute(log =~ word)
    end

    assert Enum.sort_by(copies(u, id), & &1.id) == Enum.sort_by(kept, & &1.id)
  end

  test "a body that does not decrypt, and a failed copy, count as not saved",
       %{user: u, vault: v} do
    bad = make(u, v, "bad.md", @shown)
    Engram.Fixtures.write_note_body!(bad, content_ciphertext: :crypto.strong_rand_bytes(64))
    make(u, v, "a.md", @shown, @old)
    Application.put_env(:engram, :drifted_body_copy_fun, fn _note, _hash -> :failed end)

    {counts, _} = run!("on")
    assert %{"met" => 2, "saved" => 0, "not_saved" => 2} = counts
    assert counts["not_saved_why"] == %{"unreadable" => 1, "failed" => 1}
  end

  test "a copy that holds another text does not count", %{user: u, vault: v} do
    id = make(u, v, "a.md", @shown, @old)

    Application.put_env(:engram, :drifted_body_copy_fun, fn note, hash ->
      {:ok, enc} = Crypto.encrypt_note_fields(%{content: "other"}, u, id)

      Revisions.keep_drifted(
        %{note | content_ciphertext: enc.content_ciphertext, content_nonce: enc.content_nonce},
        hash
      )
    end)

    {counts, _} = run!("on")
    assert %{"saved" => 0, "not_saved" => 1} = counts
    assert counts["not_saved_why"] == %{"unverified" => 1}
  end

  test "a body replaced after it was compared is compared again", %{user: u, vault: v} do
    id = make(u, v, "a.md", @shown, @old)
    newer = String.replace(@old, "SECRET", "NEWER")
    handler = {__MODULE__, :derive, make_ref()}

    # Fires while the note is being compared, once.
    :ok =
      :telemetry.attach(
        handler,
        [:engram, :nif, :call, :stop],
        fn _, _, meta, _ ->
          if meta.nif == :crdt_text and Process.put(:replaced, true) == nil,
            do: old_body!(u, id, newer)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    {%{"saved" => 1, "not_saved" => 0}, _} = run!("on")
    assert texts(u, id) == [newer]
  end

  test "hops resume, a killed hop copies nothing twice", %{user: u, vault: v} do
    ids = for n <- 1..3, do: make(u, v, "#{n}.md", @shown, @old)
    parent = self()
    :ok = :telemetry.attach({__MODULE__, parent}, @copy_event, &__MODULE__.copied/4, parent)
    on_exit(fn -> :telemetry.detach({__MODULE__, parent}) end)
    mode("on")
    one = [batch: 1, pause_ms: 0, hop_ms: -1]

    assert {:snooze, _} = Run.run(one)
    after_one = Cursor.get("body_keep")
    assert after_one["snapshot"]["met"] == 1
    assert {:snooze, _} = Run.run(one)
    # The second hop died before it stored its counts.
    :ok = Cursor.put("body_keep", after_one)
    assert :ok = Run.run(pause_ms: 0)

    assert %{"met" => 3, "saved" => 2, "already_saved" => 1} =
             Cursor.get("body_keep")["snapshot"]

    for id <- ids, do: assert(texts(u, id) == [@old])
    for _ <- 1..3, do: assert_received({:copied, "kept"})
    refute_received {:copied, _}

    # Done: a tick only repeats the result.
    assert :ok = Run.run()
    refute_received {:copied, _}
  end

  def copied(_event, _counts, meta, pid), do: send(pid, {:copied, meta.result})

  test "waits while the database is under pressure, and stops on off", %{user: u, vault: v} do
    id = make(u, v, "a.md", @shown, @old)
    mode("on")
    FakePressure.set(%{xact_s: 10_000})
    log = capture_log(fn -> assert {:snooze, _} = Run.run(hold_ms: 1, hop_ms: 20) end)
    assert log =~ "body keep holding"
    assert copies(u, id) == []

    mode("off")
    assert :ok = Run.run()
    assert Cursor.get("body_keep") == nil
  end
end
