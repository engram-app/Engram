defmodule Engram.AppEnv do
  @moduledoc "Sets an `:engram` app env key for one test and restores it on exit."
  import ExUnit.Callbacks, only: [on_exit: 1]

  def put_app_env(key, value) do
    prev = Application.fetch_env(:engram, key)

    on_exit(fn ->
      case prev do
        {:ok, old} -> Application.put_env(:engram, key, old)
        :error -> Application.delete_env(:engram, key)
      end
    end)

    Application.put_env(:engram, key, value)
  end
end
