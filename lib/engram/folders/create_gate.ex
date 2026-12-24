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
  gives, so every client already backs off on it. `fun` did not run. Each
  refusal counts as purpose `:folder_create_gate`, result `:deny`, in the rate
  limiter metric (admitted calls are counted by the budget itself).

  Never call it inside a transaction: the wait would hold the connection it
  exists to save. If the gate process is down, creates are refused until it
  is back.

  Test seam: `ServiceConfig.put_override(:folder_create_gate, gate: pid, ...)`.
  """

  alias Engram.ConcurrencyGate

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc "Start the gate from `config :engram, :folder_create_gate`; `opts` win."
  def start_link(opts \\ []) do
    config = Keyword.merge(Application.fetch_env!(:engram, :folder_create_gate), opts)

    ConcurrencyGate.start_per_user(config, __MODULE__)
  end

  @doc "Run one folder-create call of `user_id` in a slot (see the moduledoc)."
  @spec run(term(), (-> result)) :: result | ConcurrencyGate.refusal()
        when result: var
  def run(user_id, fun),
    do: ConcurrencyGate.run_or_refuse(:folder_create_gate, __MODULE__, user_id, fun)
end
