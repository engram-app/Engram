defmodule Engram.RuntimeConfigWiringTest do
  # The RuntimeConfig tests cover the decisions; this proves runtime.exs calls
  # them, so deleting the wiring fails a test. Mutates the OS env: not async.
  use ExUnit.Case, async: false

  setup do
    for var <- ["ENGRAM_SAAS_ONLY", "DEK_ROTATION_ENABLED"] do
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
end
