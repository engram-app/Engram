defmodule Engram.Embedders.UsageLabels do
  @moduledoc """
  The closed-enum labels an embed call's token telemetry carries:

    * `tier`: `:free | :paid`, the owner's plan class.
    * `trigger`: `:edit | :settle | :max_wait | :rebuild | :upgrade | :retry |
      :reconcile`, why the indexing pass ran. `settle` and `max_wait` are the
      deferred dense pass of a typed edit (`Engram.Workers.EmbedNoteDense`).
      A priority-9 job reports why it ran: `first_sync` (first sync or bulk
      create), `budget_wake`, `restore`, `dek_guard`, `retry_429` (a 429 park's
      retry) or, with no other reason, `reconcile` (the real sweep).
    * `actor`: `:mcp | :plugin | :web | :rest | :system`, who wrote the note
      (`actor_for/1`); `:system` for work no write started (a sweep, a wake).
    * `merged`: whether the pass sent a merged chunk group (a note over its
      per-note point cap, `Engram.Indexing.cap_chunks/3`). Per pass: a merged
      note's request may also carry a plain chunk.

  `Engram.Indexing` scopes them around a pass; the Voyage adapter reads them
  where the billed tokens are known. They ride the process, not the embedder
  options, because `Engram.Embedder.embed_texts/2` is optional and a custom
  embedder must not see keys it never asked for. Outside a pass (search
  queries) both read `:none`. Never per-tenant: no user or note ids here.
  """

  @tiers [:free, :paid]
  @priority_9_reasons [:first_sync, :budget_wake, :restore, :dek_guard, :retry_429]
  @triggers [:edit, :settle, :max_wait, :rebuild, :upgrade, :retry, :reconcile] ++
              @priority_9_reasons
  @actors [:mcp, :plugin, :web, :rest, :system]
  @key {__MODULE__, :labels}

  @type t :: %{
          tier: :free | :paid | :none,
          trigger: atom(),
          actor: atom(),
          merged: boolean() | :none
        }

  @doc "The reasons a priority-9 job can carry, besides the sweep's `:reconcile`."
  @spec priority_9_reasons() :: [atom()]
  def priority_9_reasons, do: @priority_9_reasons

  @doc """
  Runs `fun` with `tier` and `trigger` (and `actor:`, default `:system`)
  labelled; anything outside the enums reads `:none`. `merged` starts false.
  """
  @spec with_labels(term(), term(), keyword(), (-> result)) :: result when result: var
  def with_labels(tier, trigger, extra \\ [], fun) do
    prev =
      Process.put(@key, %{
        tier: pick(tier, @tiers),
        trigger: pick(trigger, @triggers),
        actor: pick(Keyword.get(extra, :actor, :system), @actors),
        merged: false
      })

    try do
      fun.()
    after
      if prev, do: Process.put(@key, prev), else: Process.delete(@key)
    end
  end

  @doc "Marks the running pass as sending a merged chunk group. No-op outside a pass."
  @spec set_merged(boolean()) :: :ok
  def set_merged(merged?) when is_boolean(merged?) do
    case Process.get(@key) do
      nil -> :ok
      labels -> Process.put(@key, %{labels | merged: merged?}) && :ok
    end
  end

  @spec current() :: t()
  def current,
    do: Process.get(@key, %{tier: :none, trigger: :none, actor: :none, merged: :none})

  @doc """
  The actor label of a note write, from its history actor (`Notes.upsert_note/4`'s
  `actor:`) and the `surface:` of a `"sync"` write. A CRDT channel write has no
  surface and is the plugin's or the web editor's own; REST callers are `:rest`.
  """
  @spec actor_for(keyword()) :: :mcp | :plugin | :web | :rest | :system
  def actor_for(opts) do
    case {Keyword.get(opts, :actor), Keyword.get(opts, :surface)} do
      {"mcp", _} -> :mcp
      {"api" <> _, _} -> :rest
      {"sync", "web"} -> :web
      {"sync", _} -> :plugin
      _ -> :system
    end
  end

  @doc "A job-args string back to an actor atom; unknown or absent is `:system`."
  @spec parse_actor(term()) :: atom()
  def parse_actor(value) when is_binary(value),
    do: Enum.find(@actors, :system, &(Atom.to_string(&1) == value))

  def parse_actor(_), do: :system

  defp pick(value, allowed), do: if(value in allowed, do: value, else: :none)
end
