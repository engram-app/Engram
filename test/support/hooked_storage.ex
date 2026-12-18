defmodule Engram.Test.HookedStorage do
  @moduledoc """
  `Engram.Storage.InMemory` with per-call hooks, for tests that need a
  storage call to fail or to run a side effect at an exact point (a staging
  delete that fails, a rotation landing right after the seal job assembled
  its object). Every callback delegates to `InMemory`; `hook/2` registers a
  function for one `{name, arity}` that receives the call's arguments and
  returns either `:pass` (run the real call) or the answer to give instead.

  Hooks live in the application env, so they also fire in processes the
  code under test starts. Only for `async: false` tests; `install/0` sets
  it as the adapter and restores the previous one on exit.
  """

  @behaviour Engram.Storage

  alias Engram.Storage.InMemory

  @key :hooked_storage_hooks

  @doc "Makes this the storage adapter for the calling test (restored on exit)."
  def install do
    prev = Application.get_env(:engram, :storage)
    Application.put_env(:engram, :storage, __MODULE__)
    Application.put_env(:engram, @key, %{})

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:engram, :storage, prev)
      Application.delete_env(:engram, @key)
    end)

    :ok
  end

  @doc "Registers `fun` (arguments as a list -> `:pass` or an answer) for `name/arity`."
  def hook(name_arity, fun) when is_function(fun, 1) do
    Application.put_env(:engram, @key, Map.put(hooks(), name_arity, fun))
  end

  @doc "Removes the hook of `name/arity`."
  def unhook(name_arity), do: Application.put_env(:engram, @key, Map.delete(hooks(), name_arity))

  defp hooks, do: Application.get_env(:engram, @key, %{})

  for {name, arity} <- Engram.Storage.behaviour_info(:callbacks) do
    args = Macro.generate_arguments(arity, __MODULE__)

    @impl true
    def unquote(name)(unquote_splicing(args)) do
      case Map.get(hooks(), {unquote(name), unquote(arity)}) do
        nil ->
          apply(InMemory, unquote(name), unquote(args))

        fun ->
          case fun.(unquote(args)) do
            :pass -> apply(InMemory, unquote(name), unquote(args))
            answer -> answer
          end
      end
    end
  end
end
