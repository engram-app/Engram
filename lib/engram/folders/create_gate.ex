defmodule Engram.Folders.CreateGate do
  @moduledoc """
  Bounds how many folder-create calls run at once on this node: at most
  `:per_user` per user and `:limit` in total (`config :engram,
  :folder_create_gate`).

  Why (#2161): every create that writes takes the vault's `change_seq` row
  lock in a pooled transaction, so creates of one vault run one at a time and
  each waiter holds a connection. The per-minute budget
  (`:folder_create_rate_limit`) does not bound that: 120 creates sent in the
  same second are all inside it, and a web node has 10 connections. Waiting
  here costs a process, not a connection.

  `run/2` holds a slot of the `Engram.ConcurrencyGate` server in the CALLING
  process while `fun` runs. A caller that gets no slot within
  `:acquire_timeout` ms, or finds the queue full, gets
  `{:error, {:rate_limited, retry_after_ms}}`, the error a spent budget
  gives, so every client already backs off on it. `fun` did not run.

  Never call it inside a transaction: the wait would hold the connection it
  exists to save. If the gate process is down, creates are refused until it
  is back.

  Test seam: `ServiceConfig.put_override(:folder_create_gate, gate: pid, ...)`.
  """

  alias Engram.ConcurrencyGate
  alias Engram.ServiceConfig

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc "Start the gate from `config :engram, :folder_create_gate`; `opts` win."
  def start_link(opts \\ []) do
    config = Keyword.merge(Application.fetch_env!(:engram, :folder_create_gate), opts)

    ConcurrencyGate.start_link(
      limit: Keyword.fetch!(config, :limit),
      per_key: Keyword.fetch!(config, :per_user),
      max_waiting: Keyword.fetch!(config, :max_waiting),
      max_waiting_per_key: Keyword.fetch!(config, :max_waiting_per_user),
      name: Keyword.get(config, :name, __MODULE__)
    )
  end

  @doc "Run one folder-create call of `user_id` in a slot (see the moduledoc)."
  @spec run(term(), (-> result)) :: result | {:error, {:rate_limited, pos_integer()}}
        when result: var
  def run(user_id, fun) do
    config =
      Keyword.merge(
        Application.fetch_env!(:engram, :folder_create_gate),
        ServiceConfig.get(:folder_create_gate, [])
      )

    gate = Keyword.get(config, :gate, __MODULE__)

    case ConcurrencyGate.acquire(gate, user_id, Keyword.fetch!(config, :acquire_timeout)) do
      :ok ->
        try do
          fun.()
        after
          ConcurrencyGate.release(gate)
        end

      :busy ->
        {:error, {:rate_limited, Keyword.fetch!(config, :retry_after_ms)}}
    end
  end
end
