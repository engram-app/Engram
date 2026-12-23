defmodule Engram.Notes.LeftoverPropertiesTest do
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.Crypto
  alias Engram.Notes
  alias Engram.Notes.{BodyDriftAudit, CrdtBridge, CrdtRegistry, CrdtUpdateLog, LeftoverProperties}
  alias Engram.Oban.SafeEngine

  # A markdown doc showing `shown`, with `leftovers` stored but not in the order.
  defp doc(shown, leftovers, map \\ "frontmatter") do
    doc = CrdtBridge.new_doc()
    fm = Yex.Doc.get_map(doc, "frontmatter")
    for key <- shown, do: Yex.Map.set(fm, key, "1")

    if shown != [],
      do: Yex.Array.insert_list(Yex.Doc.get_array(doc, "frontmatter_order"), 0, shown)

    for key <- leftovers, do: Yex.Map.set(Yex.Doc.get_map(doc, map), key, "1")
    doc
  end

  def traceable(_event, _counts, _meta, _config), do: Process.flag(:sensitive, false)

  defp found(counts), do: Map.merge(%{reserved_name: 0, other: 0, raw_text: 0}, Map.new(counts))

  describe "find/1" do
    test "sorts by name: those the old regex skipped, and the others" do
      left = ["yes", "2024", "a: b", "#x", "status", "my key"]

      assert LeftoverProperties.find(doc(["title"], left)) == found(reserved_name: 4, other: 2)
      assert LeftoverProperties.find(doc([], ["yes"])) == found(reserved_name: 1)
    end

    test "names the older writer left bare, and a reader misread, are reserved" do
      left = ["... draft", "--- x", ".5", "\uFEFFtitle", "50%", "v1.0"]
      assert LeftoverProperties.find(doc(["title"], left)) == found(reserved_name: 4, other: 2)
    end

    test "a raw span alone is its own kind; with a value it is not counted twice" do
      assert LeftoverProperties.find(doc([], ["yes", "k"], "frontmatter_raw")) ==
               found(raw_text: 2)

      both = doc([], ["yes"])
      Yex.Map.set(Yex.Doc.get_map(both, "frontmatter_raw"), "yes", "yes: [")
      assert LeftoverProperties.find(both) == found(reserved_name: 1)
    end

    test "a healthy note has none, and neither does one after a user's own delete" do
      doc = doc(["title", "yes"], [])
      assert LeftoverProperties.find(doc) == found([])
      :ok = CrdtBridge.ingest_plaintext(doc, "---\ntitle: 1\n---\nbody\n")
      assert LeftoverProperties.find(doc) == found([])
      :ok = CrdtBridge.ingest_plaintext(doc, "body\n")
      assert LeftoverProperties.find(doc) == found([])
    end

    # Why no count may be called a loss.
    test "a delete racing an edit of the value leaves one, whatever the name" do
      for {key, kind} <- [{"status", :other}, {"yes", :reserved_name}] do
        {:ok, state} = Yex.encode_state_as_update(doc(["title", key], []))
        {:ok, a} = CrdtBridge.doc_from_state(state)
        {:ok, b} = CrdtBridge.doc_from_state(state)
        :ok = CrdtBridge.ingest_plaintext(a, "---\ntitle: 1\n---\n")
        Yex.Map.set(Yex.Doc.get_map(b, "frontmatter"), key, "2")
        {:ok, from_a} = Yex.encode_state_as_update(a)
        :ok = Yex.apply_update(b, from_a)

        assert LeftoverProperties.find(b) == found([{kind, 1}])
      end
    end
  end

  test "totals count a customer and a vault once, and survive JSON" do
    [u1, u2, v1, v2, v3] = for _ <- 1..5, do: Ecto.UUID.generate()

    tally =
      LeftoverProperties.new()
      |> LeftoverProperties.add(found(reserved_name: 2, other: 1), u1, v1)
      |> LeftoverProperties.add(found(reserved_name: 1), u1, v1)
      |> Jason.encode!()
      |> Jason.decode!()
      |> LeftoverProperties.add(found(reserved_name: 1), u1, v2)
      |> LeftoverProperties.add(found(other: 3, raw_text: 1), u2, v3)
      |> LeftoverProperties.add(found([]), u2, v3)
      |> LeftoverProperties.add(:unreadable, u2, v3)

    counts = LeftoverProperties.counts(tally)

    assert Map.new(counts) == %{
             leftover_reserved_name_notes: 3,
             leftover_reserved_name_properties: 4,
             leftover_reserved_name_users: 1,
             leftover_reserved_name_vaults: 2,
             leftover_other_notes: 2,
             leftover_other_properties: 4,
             leftover_other_users: 2,
             leftover_other_vaults: 2,
             leftover_raw_text_notes: 1,
             leftover_raw_text_properties: 1,
             leftover_raw_text_users: 1,
             leftover_raw_text_vaults: 1,
             leftover_any_notes: 4,
             leftover_any_properties: 9,
             leftover_any_users: 2,
             leftover_any_vaults: 3,
             leftover_unreadable: 1
           }

    refute Jason.encode!(tally) =~ u1
    assert Keyword.keys(counts) == LeftoverProperties.measurements()
  end

  describe "in the body audit" do
    setup do
      user = insert(:user)
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
      {:ok, user} = Crypto.ensure_user_dek(user)
      {:ok, vault, _} = Engram.Vaults.register_vault(user, "Lost", Ecto.UUID.generate())
      %{user: user, vault: vault}
    end

    defp note(user, vault, path) do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: path, content: "---\ntitle: t\n---\nb\n"},
          actor: "api"
        )

      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
      CrdtRegistry.terminate_room(note.id)
      note
    end

    # A tail row, as a client's edit is stored before a checkpoint.
    defp plant_tail!(user, vault, note_id, bytes) do
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(bytes, user, note_id)

      Engram.Repo.with_tenant!(user.id, fn ->
        Engram.Repo.insert!(%CrdtUpdateLog{
          note_id: note_id,
          vault_id: vault.id,
          user_id: user.id,
          update_ciphertext: ct,
          update_nonce: nonce,
          inserted_at: DateTime.utc_now()
        })
      end)
    end

    defp update(doc) do
      {:ok, update} = Yex.encode_state_as_update(doc)
      update
    end

    # The log at the level the audit runs with.
    defp info_log(fun) do
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)
      capture_log(fun)
    end

    defp plant_state!(user, note_id, doc) do
      {:ok, state} = Yex.encode_state_as_update(doc)
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, note_id)

      Engram.Fixtures.write_note_body!(note_id,
        crdt_state_ciphertext: ct,
        crdt_state_nonce: nonce
      )
    end

    test "planted leftovers are counted in the state and in the tail, names never logged",
         %{user: user, vault: vault} do
      note(user, vault, "fine.md")
      in_state = note(user, vault, "state.md")
      plant_state!(user, in_state.id, doc(["title"], ["2024", "secretkey"]))
      in_tail = note(user, vault, "tail.md")
      plant_tail!(user, vault, in_tail.id, update(doc([], ["yes"])))

      log =
        info_log(fn ->
          assert {:ok, %{scanned: 3, leftovers: leftovers}} =
                   BodyDriftAudit.run(user_id: user.id, leftovers: true)

          assert %{
                   leftover_reserved_name_notes: 2,
                   leftover_reserved_name_properties: 2,
                   leftover_reserved_name_users: 1,
                   leftover_reserved_name_vaults: 1,
                   leftover_other_notes: 1,
                   leftover_any_notes: 2,
                   leftover_unreadable: 0
                 } = leftovers
        end)

      assert log =~ "leftover_any_notes=2"
      refute log =~ "secretkey"
      refute log =~ in_state.id
    end

    test "a note with a tail row it cannot read is unreadable, not counted short, no raw id logged",
         %{user: user, vault: vault} do
      bad = note(user, vault, "bad.md")
      plant_state!(user, bad.id, doc(["title"], ["yes"]))
      plant_tail!(user, vault, bad.id, <<0xFF, 0xFF>>)
      # Encrypted for another note: it will not decrypt.
      sealed = note(user, vault, "sealed.md")
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update(doc([], ["k"])), user, bad.id)
      plant_tail!(user, vault, sealed.id, <<0, 0>>)

      Engram.Repo.with_tenant!(user.id, fn ->
        Engram.Repo.update_all(from(l in CrdtUpdateLog, where: l.note_id == ^sealed.id),
          set: [update_ciphertext: ct, update_nonce: nonce]
        )
      end)

      log =
        info_log(fn ->
          assert {:ok, %{scanned: 2, errors: errors, leftovers: leftovers}} =
                   BodyDriftAudit.run(user_id: user.id, leftovers: true)

          assert errors == %{}
          assert %{leftover_unreadable: 2, leftover_any_notes: 0} = leftovers
        end)

      for id <- [bad.id, sealed.id, vault.id], do: refute(log =~ id)
    end

    test "a value the stored body still shows is the audit's, never counted twice",
         %{user: user, vault: vault} do
      content = "---\ntitle: t\nsecretkey: s\n---\nb\n"

      {:ok, n} =
        Notes.upsert_note(user, vault, %{path: "both.md", content: content}, actor: "api")

      on_exit(fn -> CrdtRegistry.terminate_room(n.id) end)
      CrdtRegistry.terminate_room(n.id)
      plant_state!(user, n.id, doc(["title"], ["secretkey", "yes"]))

      log =
        info_log(fn ->
          assert {:ok, %{properties_unshown: 1, leftovers: leftovers}} =
                   BodyDriftAudit.run(user_id: user.id, leftovers: true)

          assert %{leftover_any_properties: 1, leftover_reserved_name_properties: 1} = leftovers
        end)

      refute log =~ "secretkey"
    end

    test "a crash while tallying holds no note text and no property name",
         %{user: user, vault: vault} do
      content = "---\nshownkey: s\nbodykey: s\n---\nbodytext\n"

      {:ok, n} =
        Notes.upsert_note(user, vault, %{path: "crash.md", content: content}, actor: "api")

      on_exit(fn -> CrdtRegistry.terminate_room(n.id) end)
      CrdtRegistry.terminate_room(n.id)
      state = doc(["shownkey"], ["bodykey", "leftkey", "yes"])
      Yex.Text.insert(Yex.Doc.get_text(state, "content"), 0, "statetext\n")
      plant_state!(user, n.id, state)

      # A saved tally without one of its counts: adding to it raises.
      broken = update_in(BodyDriftAudit.new(leftovers: true)["leftovers"], &Map.take(&1, ["any"]))
      opts = [user_id: user.id, settle_s: 0]

      {calls, {error, stack}} =
        tally_calls(fn ->
          capture_log(fn ->
            try do
              BodyDriftAudit.advance(broken, opts)
              flunk("the broken tally did not raise")
            rescue
              e in KeyError -> send(self(), {:crash, {e, __STACKTRACE__}})
            end
          end)

          assert_received {:crash, crash}
          crash
        end)

      job = %Oban.Job{
        attempt: 1,
        unsaved_error: %{kind: :error, reason: error, stacktrace: stack}
      }

      # As Oban formats it, before and after the sanitizer.
      %{error: raw} = Oban.Job.format_attempt(job)
      %{error: stored} = job |> SafeEngine.sanitize_job() |> Oban.Job.format_attempt()
      assert raw =~ "KeyError"
      assert stored =~ "KeyError"

      # The most any crash there can show: what the tally is handed, whole.
      assert [:leftovers, :record] = calls |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      whole = [limit: :infinity, printable_limit: :infinity, structs: false]
      handed = Enum.map(calls, fn {_fun, args} -> inspect(args, whole) end)

      for text <- [raw, stored | handed],
          secret <- ~w(shownkey bodykey leftkey bodytext statetext),
          do: refute(text =~ secret)
    end

    # What `record/3` and `leftovers/3` are called with while `fun` runs.
    defp tally_calls(fun) do
      parent = self()
      collector = spawn_link(fn -> collect(parent, []) end)
      mfas = for name <- [:record, :leftovers], do: {BodyDriftAudit, name, 3}
      for mfa <- mfas, do: 1 = :erlang.trace_pattern(mfa, true, [:local])
      :erlang.trace(self(), true, [:call, {:tracer, collector}])

      # Each decrypt marks the process `:sensitive`, which hides its calls from
      # a trace. The compare comes after the last one and before the tally.
      handler = {__MODULE__, make_ref()}
      event = [:engram, :nif, :call, :stop]
      :ok = :telemetry.attach(handler, event, &__MODULE__.traceable/4, nil)

      result =
        try do
          fun.()
        after
          :telemetry.detach(handler)
          :erlang.trace(self(), false, [:call])
          for mfa <- mfas, do: :erlang.trace_pattern(mfa, false, [:local])
        end

      ref = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, _, ^ref}
      send(collector, :done)
      assert_receive {:calls, calls}
      {calls, result}
    end

    defp collect(parent, calls) do
      receive do
        {:trace, _pid, :call, {_module, name, args}} -> collect(parent, [{name, args} | calls])
        :done -> send(parent, {:calls, calls})
      end
    end

    test "a tail of another vault logs hashed ids only", %{user: user, vault: vault} do
      {:ok, other, _} = Engram.Vaults.register_vault(user, "Other", Ecto.UUID.generate())
      n = note(user, vault, "foreign.md")
      plant_tail!(user, other, n.id, update(doc([], ["yes"])))

      log =
        info_log(fn ->
          assert {:ok, %{scanned: 1}} = BodyDriftAudit.run(user_id: user.id, leftovers: true)
        end)

      assert log =~ "ALL belong to another vault"
      for id <- [n.id, vault.id, other.id], do: refute(log =~ id)
    end

    test "a note in the trash is not counted", %{user: user, vault: vault} do
      trashed = note(user, vault, "trashed.md")
      plant_state!(user, trashed.id, doc(["title"], ["yes"]))
      :ok = Notes.delete_note(user, vault, "trashed.md")

      assert {:ok, %{trashed: %{scanned: 1}, leftovers: %{leftover_any_notes: 0}}} =
               BodyDriftAudit.run(user_id: user.id, leftovers: true)

      Engram.Repo.with_tenant!(user.id, fn ->
        Engram.Repo.update_all(from(n in Engram.Notes.Note, where: n.id == ^trashed.id),
          set: [deleted_at: nil]
        )
      end)

      # The leftover was there all along.
      assert {:ok, %{leftovers: %{leftover_any_notes: 1}}} =
               BodyDriftAudit.run(user_id: user.id, leftovers: true)
    end

    test "a hop resumes the count", %{user: user, vault: vault} do
      for path <- ["1.md", "2.md"] do
        n = note(user, vault, path)
        plant_state!(user, n.id, doc(["title"], ["yes"]))
      end

      opts = [user_id: user.id, batch: 1, pause_ms: 0]
      new = BodyDriftAudit.new(leftovers: true)
      assert {:stopped, half} = BodyDriftAudit.advance(new, [stop?: fn -> true end] ++ opts)
      assert half["leftovers"]["reserved_name"]["notes"] == 1

      assert {:walked, all} =
               half |> Jason.encode!() |> Jason.decode!() |> BodyDriftAudit.advance(opts)

      assert %{leftover_reserved_name_notes: 2, leftover_reserved_name_vaults: 1} =
               Map.new(LeftoverProperties.counts(all["leftovers"]))
    end

    # The foreign tail is only read, and warned about, by the count.
    test "without the option nothing is read or reported", %{user: user, vault: vault} do
      {:ok, other, _} = Engram.Vaults.register_vault(user, "Other", Ecto.UUID.generate())
      n = note(user, vault, "off.md")
      plant_state!(user, n.id, doc(["title"], ["yes"]))
      plant_tail!(user, other, n.id, update(doc([], ["yes"])))

      log =
        info_log(fn ->
          assert {:ok, result} = BodyDriftAudit.run(user_id: user.id)
          refute is_map_key(result, :leftovers)
        end)

      assert log =~ "body drift audit done"
      refute log =~ "leftover"
      refute log =~ "ALL belong to another vault"
      refute BodyDriftAudit.leftovers?(BodyDriftAudit.new())
    end
  end
end
