defmodule Engram.PromEx.IndexingLangDetectTest do
  @moduledoc """
  `[:engram, :indexing, :lang_detect]` fires once per note language
  detection at index time, tagged with the stemmer code or "raw", so the
  real language mix of indexed notes is visible. Search queries do not emit.
  """
  # Not async: telemetry handlers are global and the event carries no note id.
  use Engram.DataCase, async: false

  import Mox

  alias Engram.Crypto
  alias Engram.Indexing
  alias Engram.KeywordIndex.LangDetect
  alias Engram.Notes
  alias Engram.PromEx.Indexing, as: IndexingPlugin
  alias Engram.ServiceConfig
  alias Engram.Test.PromExMetrics

  @event [:engram, :indexing, :lang_detect]

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

    Bypass.stub(bypass, :any, :any, fn conn ->
      {:ok, _body, conn} = Plug.Conn.read_body(conn, length: 10_000_000)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    test_pid = self()
    id = "lang-detect-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      @event,
      fn _e, m, meta, _ -> send(test_pid, {:lang, meta.lang, m.count}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    %{user: user, vault: vault}
  end

  defp index(ctx, path, content) do
    {:ok, note} =
      Notes.upsert_note(
        ctx.user,
        ctx.vault,
        %{"path" => path, "content" => content, "mtime" => 1_000.0},
        actor: "api"
      )

    {:ok, note} = Crypto.maybe_decrypt_note_fields(note, ctx.user)
    {:ok, prepared} = Indexing.prepare_index(note, ctx.vault, ctx.user)
    {:ok, _} = Indexing.commit_index(prepared)
    note
  end

  defp drain do
    receive do
      {:lang, lang, count} -> [{lang, count} | drain()]
    after
      0 -> []
    end
  end

  test "an indexed note counts its stemmer language once", ctx do
    index(ctx, "Deploy.md", "# Deploy\n\nThe deployment process was tested today and it worked.")
    assert drain() == [{"en", 1}]

    index(
      ctx,
      "Bereit.md",
      "# Plan\n\nDie Bereitstellung wurde heute getestet und nichts ist kaputt."
    )

    assert drain() == [{"de", 1}]
  end

  test "a note with no detectable language counts as raw", ctx do
    index(ctx, "Tokyo.md", "# 東京\n\n東京都の天気は晴れです。")
    assert drain() == [{"raw", 1}]
  end

  test "search query detection does not count" do
    LangDetect.detect("the deployment process was tested today")
    assert drain() == []
  end

  test "the counter is registered with the lang tag" do
    metric =
      [otp_app: :engram]
      |> then(&PromExMetrics.of(IndexingPlugin, &1))
      |> Map.fetch!(:metrics)
      |> Enum.find(&(&1.event_name == @event))

    assert metric.name == [:engram, :prom_ex, :indexing, :lang_detect, :total]
    assert metric.tags == [:lang]
  end
end
