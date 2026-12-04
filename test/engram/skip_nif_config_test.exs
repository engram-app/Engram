defmodule Engram.SkipNifConfigTest do
  # ENGRAM_SKIP_NIF=1 lets a language server compile the Elixir code without
  # the Rust release build of Engram.Native. Every normal build (unset, or any
  # other value) must still compile the NIF.
  use ExUnit.Case, async: false

  @var "ENGRAM_SKIP_NIF"

  setup do
    previous = System.get_env(@var)

    on_exit(fn ->
      if previous, do: System.put_env(@var, previous), else: System.delete_env(@var)
    end)
  end

  defp skip?(env) do
    "config/config.exs"
    |> Config.Reader.read!(env: env, target: :host)
    |> get_in([:engram, Engram.Native, :skip_compilation?])
  end

  for env <- [:dev, :test] do
    test "ENGRAM_SKIP_NIF=1 skips the NIF build in #{env}" do
      System.put_env(@var, "1")
      assert skip?(unquote(env)) == true
    end

    test "the NIF still builds in #{env} when ENGRAM_SKIP_NIF is unset or not 1" do
      System.delete_env(@var)
      refute skip?(unquote(env))

      System.put_env(@var, "0")
      refute skip?(unquote(env))
    end
  end
end
