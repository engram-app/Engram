defmodule Engram.Logger.ShipFilterTest do
  # async: false: installs a :logger handler and lowers the global level.
  use ExUnit.Case, async: false

  alias Engram.Logger.{Category, Metadata, ShipFilter}

  require Logger

  # A handler that formats nothing itself: it reports every event that reaches
  # it. Handler filters run BEFORE a handler's log/2 (and so before its
  # formatter), so an event that never arrives here was never formatted.
  defmodule ProbeHandler do
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:formatted, event})
  end

  @handler :ship_filter_probe

  setup do
    previous = Logger.level()
    Logger.configure(level: :debug)
    :ok = :logger.add_handler(@handler, ProbeHandler, %{config: %{pid: self()}})
    :ok = ShipFilter.install(@handler)

    on_exit(fn ->
      _ = :logger.remove_handler(@handler)
      Logger.configure(level: previous)
    end)
  end

  defp logged(level, message, meta) do
    Logger.log(level, message, meta)

    receive do
      {:formatted, %{msg: {:string, ^message}}} -> true
    after
      200 -> false
    end
  end

  describe "a line Fluent Bit ships to Loki is still formatted" do
    test "warning and above, with or without a category" do
      assert logged(:warning, "w http", Metadata.with_category(:warning, :http, status: 404))
      assert logged(:error, "e bare", [])
    end

    test "info in an info-shipping category" do
      for category <- [:billing, :crypto, :lifecycle, :oban, :boot] do
        assert logged(:info, "info #{category}", Metadata.with_category(:info, category)),
               "#{category} info must ship"
      end
    end

    # Fluent Bit's category rule (`$metadata['category'] ^(billing|...)$`) has
    # no severity guard, so a :notice line in those categories ships too.
    test "notice in an info-shipping category" do
      for category <- [:billing, :crypto, :lifecycle, :oban, :boot] do
        assert logged(:notice, "notice #{category}", Metadata.with_category(:notice, category)),
               "#{category} notice must ship"
      end
    end

    test "info forced by the per-entry override" do
      meta = :info |> Metadata.with_category(:http, status: 428) |> Metadata.ship_to_loki()
      assert logged(:info, "forced http", meta)
    end

    test "debug, which only reaches a handler through DebugToggle in prod" do
      assert logged(:debug, "toggled debug", [])
    end
  end

  describe "a line that never ships is never formatted" do
    test "the successful-request firehose (info :http)" do
      refute logged(:info, "GET 200 in 3ms", Metadata.with_category(:info, :http, status: 200))
    end

    test "info lines from other non-shipping categories and uncategorized library info" do
      refute logged(:info, "sync emit", Metadata.with_category(:info, :sync))
      refute logged(:info, "client reemit", Metadata.with_category(:info, :client))
      refute logged(:info, "JOINED crdt:x", [])
      refute logged(:notice, "migration notice", [])
    end

    test "the boolean alone is not the override (Fluent Bit reads the string)" do
      refute logged(:info, "bool only", Metadata.with_category(:info, :http) ++ [loki_ship: true])
    end
  end

  test "ships?/2 is the rule with_category/3 stamps as loki_ship" do
    for level <- [:debug, :info, :notice, :warning, :error],
        category <- Category.all() do
      meta = Metadata.with_category(level, category)

      assert Category.ships?(level, Map.new(meta)) == meta[:loki_ship], "#{level} #{category}"
    end
  end

  test "maybe_install/1 leaves every line in place unless :drop_unshipped_logs is set" do
    :ok = :logger.remove_handler_filter(@handler, :engram_ship_filter)
    previous = Application.get_env(:engram, :drop_unshipped_logs)
    on_exit(fn -> Application.put_env(:engram, :drop_unshipped_logs, previous) end)

    Application.put_env(:engram, :drop_unshipped_logs, false)
    assert :ok = ShipFilter.maybe_install(@handler)
    assert logged(:info, "kept when off", Metadata.with_category(:info, :http))

    Application.put_env(:engram, :drop_unshipped_logs, true)
    assert :ok = ShipFilter.maybe_install(@handler)
    refute logged(:info, "dropped when on", Metadata.with_category(:info, :http))
  end

  test "install/1 is idempotent" do
    assert :ok = ShipFilter.install(@handler)
    assert :ok = ShipFilter.install(@handler)
    refute logged(:info, "after reinstall", Metadata.with_category(:info, :http))
  end
end
