defmodule Engram.RuntimeConfigWiringTest do
  # The RuntimeConfig tests cover the decisions; this proves runtime.exs calls
  # them, so deleting the wiring fails a test. Mutates the OS env: not async.
  use ExUnit.Case, async: false

  setup do
    for var <- [
          "ENGRAM_SAAS_ONLY",
          "DEK_ROTATION_ENABLED",
          "QDRANT_API_KEY",
          "QDRANT_API_KEY_POINTS",
          "QDRANT_API_KEY_MANAGE"
        ] do
      prev = System.get_env(var)

      on_exit(fn ->
        if prev, do: System.put_env(var, prev), else: System.delete_env(var)
      end)
    end

    :ok
  end

  defp runtime, do: Config.Reader.read!("config/runtime.exs", env: :test, target: :host)

  defp http_options,
    do: get_in(runtime(), [:engram, EngramWeb.Endpoint, :http, :http_options])

  test "runtime.exs turns origin compression off for a SaaS release" do
    System.put_env("ENGRAM_SAAS_ONLY", "true")
    assert http_options()[:compress] == false
  end

  test "runtime.exs leaves compression on for self-host" do
    System.delete_env("ENGRAM_SAAS_ONLY")
    assert http_options()[:compress] != false
  end

  test "runtime.exs allows a DEK rotation only for DEK_ROTATION_ENABLED=true" do
    System.put_env("DEK_ROTATION_ENABLED", "true")
    assert get_in(runtime(), [:engram, :dek_rotation_enabled]) == true

    System.put_env("DEK_ROTATION_ENABLED", "TRUE")
    refute get_in(runtime(), [:engram, :dek_rotation_enabled])

    System.delete_env("DEK_ROTATION_ENABLED")
    refute get_in(runtime(), [:engram, :dek_rotation_enabled])
  end

  test "runtime.exs reads the Qdrant keys per kind of call, and a blank one is unset" do
    System.put_env("QDRANT_API_KEY", "shared")
    System.put_env("QDRANT_API_KEY_POINTS", "points")
    System.put_env("QDRANT_API_KEY_MANAGE", "manage")
    engram = runtime()[:engram]
    assert engram[:qdrant_api_key] == "shared"
    assert engram[:qdrant_api_key_points] == "points"
    assert engram[:qdrant_api_key_manage] == "manage"

    System.put_env("QDRANT_API_KEY", "")
    System.put_env("QDRANT_API_KEY_POINTS", "")
    System.delete_env("QDRANT_API_KEY_MANAGE")
    engram = runtime()[:engram]
    refute Keyword.has_key?(engram, :qdrant_api_key)
    refute Keyword.has_key?(engram, :qdrant_api_key_points)
    refute Keyword.has_key?(engram, :qdrant_api_key_manage)
  end
end
