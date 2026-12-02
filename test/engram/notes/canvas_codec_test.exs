defmodule Engram.Notes.CanvasCodecTest do
  @moduledoc """
  The backend port of the plugin's `src/crdt/canvas-codec.ts`. The fixture
  `test/fixtures/canvas/ts_seeded.json` is produced by the REAL yjs codec
  (plugin `scripts/canvas-cross-codec.ts gen`); this file writes
  `elixir_seeded.json` back, which that script's `check` mode decodes in yjs.
  """
  use ExUnit.Case, async: true

  alias Engram.Notes.{CanvasCodec, CrdtBridge}

  @ts_fixture "test/fixtures/canvas/ts_seeded.json"
  @ex_fixture "test/fixtures/canvas/elixir_seeded.json"

  @canvas ~s({"nodes":[{"id":"n1","type":"text","text":"hello","x":0,"y":0,"width":100,"height":60},) <>
            ~s({"id":"n2","type":"text","text":"world","x":200,"y":0,"width":100,"height":60}],) <>
            ~s("edges":[{"id":"e1","fromNode":"n1","fromSide":"right","toNode":"n2","toSide":"left"}]})

  defp seeded(json) do
    doc = CrdtBridge.new_doc()
    :ok = CanvasCodec.seed_into(doc, json)
    doc
  end

  defp parsed(doc), do: doc |> CanvasCodec.project() |> Jason.decode!()

  defp ids(doc, key), do: doc |> parsed() |> Map.fetch!(key) |> Enum.map(& &1["id"])

  defp updates(doc, fun) do
    {:ok, sub} = Yex.Doc.monitor_update(doc)
    fun.()
    Yex.Doc.demonitor_update(sub)

    receive_all(0)
  end

  defp receive_all(n) do
    receive do
      {:update_v1, _, _, _} -> receive_all(n + 1)
    after
      0 -> n
    end
  end

  describe "cross-codec (yjs <-> Yex)" do
    test "every TS-seeded update decodes in Yex and projects the same canvas" do
      %{"cases" => cases} = @ts_fixture |> File.read!() |> Jason.decode!()
      assert length(cases) >= 10

      for %{"name" => name, "update_b64" => b64, "projected" => ts_projected} <- cases do
        {:ok, doc} = CrdtBridge.doc_from_state(Base.decode64!(b64))
        ours = CanvasCodec.project(doc)

        # A TS node holding Infinity cannot be read on the BEAM: it projects by
        # id alone (its fields stay in the doc). Reading it must not raise.
        case name do
          "huge_int" -> assert Jason.decode!(ours)["nodes"] == [%{"id" => "h"}]
          _ -> assert js(Jason.decode!(ours)) == js(Jason.decode!(ts_projected)), "case #{name}"
        end

        # Top-level shape: meta keys first, then nodes, then edges (as projectCanvas).
        assert ours |> Jason.decode!(objects: :ordered_objects) |> top_keys() |> Enum.take(-2) ==
                 ["nodes", "edges"]
      end
    end

    test "re-seeding a TS doc with its own projection mints no op" do
      %{"cases" => cases} = @ts_fixture |> File.read!() |> Jason.decode!()

      for %{"name" => name, "update_b64" => b64, "projected" => ts_projected} <- cases do
        {:ok, doc} = CrdtBridge.doc_from_state(Base.decode64!(b64))
        # Duplicate ids: the order array holds the id twice and the projection
        # once, so the re-seed rewrites the order once. yjs does the same.
        expected = if name == "duplicate_ids", do: 1, else: 0

        assert updates(doc, fn -> :ok = CanvasCodec.seed_into(doc, ts_projected) end) == expected,
               name
      end
    end

    # Every case seeds in Yex (a number past i64 used to raise). The fixture
    # for the plugin's `scripts/canvas-cross-codec.ts check` is rewritten only
    # with CANVAS_FIXTURE_WRITE=1 (client ids are random, so bytes differ per
    # run); that Elixir -> yjs direction is checked by the plugin script on
    # demand.
    # An entry the BEAM cannot read (a yjs Infinity) is never overwritten from
    # its own projection: writing back the id-only stub or the null would wipe
    # the real value on every device.
    for {name, key} <- [{"huge_int", "nodes"}, {"huge_meta", "canvas_meta"}] do
      test "an unreadable #{key} entry survives its projection written back (#{name})" do
        %{"cases" => cases} = @ts_fixture |> File.read!() |> Jason.decode!()
        %{"update_b64" => b64} = Enum.find(cases, &(&1["name"] == unquote(name)))
        {:ok, doc} = CrdtBridge.doc_from_state(Base.decode64!(b64))
        {:ok, before} = Yex.encode_state_as_update(doc)

        projected = CanvasCodec.project(doc)
        assert updates(doc, fn -> :ok = CanvasCodec.seed_into(doc, projected) end) == 0
        assert {:ok, ^before} = Yex.encode_state_as_update(doc)
      end
    end

    test "unreadable entries are counted" do
      %{"cases" => cases} = @ts_fixture |> File.read!() |> Jason.decode!()
      %{"update_b64" => b64} = Enum.find(cases, &(&1["name"] == "huge_meta"))
      {:ok, doc} = CrdtBridge.doc_from_state(Base.decode64!(b64))
      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :notes, :canvas_unreadable]])

      assert %{"m" => nil, "keep" => "yes"} = Jason.decode!(CanvasCodec.project(doc))
      assert_received {[:engram, :notes, :canvas_unreadable], ^ref, %{count: 1}, _}
    end

    test "Elixir seeds every TS case (fixture for the yjs check script)" do
      %{"cases" => cases} = @ts_fixture |> File.read!() |> Jason.decode!()

      out =
        for %{"name" => name, "inputs" => inputs} <- cases do
          doc = CrdtBridge.new_doc()
          Enum.each(inputs, &(:ok = CanvasCodec.seed_into(doc, &1)))
          {:ok, update} = Yex.encode_state_as_update(doc)

          %{
            "name" => name,
            "update_b64" => Base.encode64(update),
            "projected" => CanvasCodec.project(doc)
          }
        end

      if System.get_env("CANVAS_FIXTURE_WRITE") == "1" do
        File.write!(
          @ex_fixture,
          Jason.encode!(%{generator: "yex", cases: out}, pretty: true) <> "\n"
        )
      end

      for {%{"projected" => ours}, %{"projected" => ts}} <- Enum.zip(out, cases),
          do: assert(js(Jason.decode!(ours)) == js(Jason.decode!(ts)))
    end
  end

  describe "seed_into/2 and project/1 (port of canvas-codec.test.ts)" do
    test "round-trips the canvas data, order preserved" do
      doc = seeded(@canvas)
      assert parsed(doc) == Jason.decode!(@canvas)
      assert ids(doc, "nodes") == ["n1", "n2"]
      assert ids(doc, "edges") == ["e1"]
    end

    test "project is idempotent and tab-indented like JSON.stringify(_, null, \"\\t\")" do
      once = @canvas |> seeded() |> CanvasCodec.project()
      assert once |> seeded() |> CanvasCodec.project() == once
      assert once =~ ~r/\A\{\n\t"nodes": \[\n\t\t\{\n\t\t\t"height": 60,/
    end

    test "integral numbers project as integers, fractions keep their value" do
      doc = seeded(~s({"nodes":[{"id":"a","x":-120.5,"y":40}],"edges":[]}))
      assert [%{"x" => -120.5, "y" => 40}] = parsed(doc)["nodes"]
      refute CanvasCodec.project(doc) =~ "40.0"
    end

    test "an integer literal past the double range projects as null, never raises" do
      json = ~s({"nodes":[{"id":"h","big":1#{String.duplicate("0", 400)}}],"edges":[]})
      doc = seeded(json)
      assert [%{"id" => "h", "big" => nil}] = parsed(doc)["nodes"]
      assert {:ok, %{nodes: [%{"big" => nil}]}} = CanvasCodec.parse(json)
    end

    test "concurrent per-element edits both survive" do
      a = seeded(@canvas)
      {:ok, s} = Yex.encode_state_as_update(a)
      {:ok, b} = CrdtBridge.doc_from_state(s)

      moved =
        String.replace(
          @canvas,
          ~s("text":"hello","x":0,"y":0),
          ~s("text":"hello","x":999,"y":999)
        )

      :ok = CanvasCodec.seed_into(a, moved)

      recolored =
        @canvas
        |> String.replace(
          ~s("text":"world","x":200,"y":0,"width":100,"height":60}),
          ~s("text":"world","x":200,"y":0,"width":100,"height":60,"color":"4"},{"id":"n3","x":4})
        )

      :ok = CanvasCodec.seed_into(b, recolored)

      {:ok, ua} = Yex.encode_state_as_update(a)
      {:ok, ub} = Yex.encode_state_as_update(b)
      :ok = Yex.apply_update(a, ub)
      :ok = Yex.apply_update(b, ua)

      by_id = a |> parsed() |> Map.fetch!("nodes") |> Map.new(&{&1["id"], &1})
      assert by_id["n1"]["x"] == 999
      assert by_id["n2"]["color"] == "4"
      assert by_id["n3"]
      assert CanvasCodec.project(a) == CanvasCodec.project(b)
    end

    test "removing a node deletes it from the map and order" do
      doc = seeded(@canvas)
      :ok = CanvasCodec.seed_into(doc, ~s({"nodes":[{"id":"n1"}],"edges":[]}))
      assert ids(doc, "nodes") == ["n1"]
      assert ids(doc, "edges") == []
    end

    test "unknown top-level keys survive via canvas_meta" do
      json = ~s({"nodes":[],"edges":[],"someFutureKey":{"a":1}})
      assert json |> seeded() |> parsed() == Jason.decode!(json)
    end

    test "empty canvases: {} and empty arrays are valid and project the skeleton" do
      for json <- ["{}", ~s({"nodes":[],"edges":[]})] do
        doc = seeded(json)
        assert CanvasCodec.empty?(doc)
        assert CanvasCodec.project(doc) == "{\n\t\"nodes\": [],\n\t\"edges\": []\n}"
      end
    end

    test "CRLF whitespace parses like LF; string values keep their CRs" do
      json =
        ~s({"nodes": [{"id": "c", "text": "a\\r\\nb"}],"edges": []})
        |> String.replace(",", ",\r\n")

      doc = seeded(json)

      assert [%{"text" => "a\r\nb"}] = parsed(doc)["nodes"]
    end

    test "not a mergeable canvas: :error and the doc untouched" do
      doc = seeded(@canvas)
      before = CanvasCodec.project(doc)

      for bad <- [
            "{not json",
            "",
            "[]",
            ~s({"nodes":"nope"}),
            ~s({"nodes":[{"type":"text"}],"edges":[]}),
            ~s({"nodes":[{"id":7}],"edges":[]}),
            ~s({"nodes":[],"edges":[null]})
          ] do
        assert CanvasCodec.seed_into(doc, bad) == :error, bad
      end

      assert CanvasCodec.project(doc) == before
    end

    test "re-ingesting the same node with different key order ships no op" do
      doc = seeded(~s({"nodes":[{"id":"n1","type":"text","text":"hi","x":0}],"edges":[]}))
      same = ~s({"nodes":[{"x":0,"text":"hi","type":"text","id":"n1"}],"edges":[]})
      assert updates(doc, fn -> :ok = CanvasCodec.seed_into(doc, same) end) == 0
    end

    test "duplicate ids: last element wins, projected once" do
      doc = seeded(~s({"nodes":[{"id":"d","v":1},{"id":"d","v":2}],"edges":[]}))
      assert [%{"id" => "d", "v" => 2}] = parsed(doc)["nodes"]
    end
  end

  describe "heal_text_seeded/1" do
    defp text_seeded(json) do
      doc = CrdtBridge.new_doc()
      Yex.Text.insert(Yex.Doc.get_text(doc, CrdtBridge.text_name()), 0, json)
      doc
    end

    defp body(doc), do: CrdtBridge.body_of(doc)

    test "a bad-shape room (JSON in Y.Text, empty maps) is healed in one update" do
      doc = text_seeded(@canvas)
      assert updates(doc, fn -> assert CanvasCodec.heal_text_seeded(doc) == :healed end) == 1
      assert parsed(doc) == Jason.decode!(@canvas)
      assert body(doc) == ""
    end

    test "idempotent: a second heal is a no-op" do
      doc = text_seeded(@canvas)
      :healed = CanvasCodec.heal_text_seeded(doc)
      assert updates(doc, fn -> assert CanvasCodec.heal_text_seeded(doc) == :noop end) == 0
    end

    test "never deletes or overwrites a node a device already added" do
      doc = text_seeded(@canvas)

      :ok =
        CanvasCodec.seed_into(
          doc,
          ~s({"nodes":[{"id":"n1","text":"mine"},{"id":"u1"}],"edges":[]})
        )

      :healed = CanvasCodec.heal_text_seeded(doc)

      by_id = doc |> parsed() |> Map.fetch!("nodes") |> Map.new(&{&1["id"], &1})
      assert Map.keys(by_id) |> Enum.sort() == ["n1", "n2", "u1"]
      assert by_id["n1"]["text"] == "mine"
    end

    test "a device edit on the 'empty' board unions with the server JSON" do
      server = text_seeded(@canvas)
      {:ok, s} = Yex.encode_state_as_update(server)
      {:ok, device} = CrdtBridge.doc_from_state(s)

      # The device saw an empty board and added one node; concurrently the server healed.
      :ok = CanvasCodec.seed_into(device, ~s({"nodes":[{"id":"u1","text":"new"}],"edges":[]}))
      :healed = CanvasCodec.heal_text_seeded(server)

      {:ok, ud} = Yex.encode_state_as_update(device)
      {:ok, us} = Yex.encode_state_as_update(server)
      :ok = Yex.apply_update(server, ud)
      :ok = Yex.apply_update(device, us)

      assert ids(server, "nodes") |> Enum.sort() == ["n1", "n2", "u1"]
      assert ids(server, "edges") == ["e1"]
      assert CanvasCodec.project(server) == CanvasCodec.project(device)
    end

    test "unparseable text is left alone (no data loss)" do
      doc = text_seeded("{broken")
      assert CanvasCodec.heal_text_seeded(doc) == :unparseable
      assert body(doc) == "{broken"
    end

    test "a structural doc with no text needs no heal" do
      doc = seeded(@canvas)
      assert CanvasCodec.heal_text_seeded(doc) == :noop
    end
  end

  # Numbers as a JS double holds them, so 2^60 printed by JS (shortest digits)
  # and by Elixir (exact digits) compare equal.
  defp js(v) when is_number(v), do: v * 1.0
  defp js(v) when is_map(v), do: Map.new(v, fn {k, x} -> {k, js(x)} end)
  defp js(v) when is_list(v), do: Enum.map(v, &js/1)
  defp js(v), do: v

  defp top_keys(%Jason.OrderedObject{values: kv}), do: Enum.map(kv, &elem(&1, 0))
end
