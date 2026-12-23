defmodule Engram.Search.VectorOutage do
  @moduledoc """
  What a keyword or hybrid search does when the vector store is down while
  kwsearch, a separate server, still answers: it goes on with the keyword
  hits instead of failing.

  `outage?/1` decides which vector-store errors qualify. `new/0` is one
  search's memory of having seen one, carried in its search opts as
  `:vector_outage`: the first request that fails with an outage marks it,
  and the same search's later vector-store requests (its widened round, the
  vectors for MMR, the payload text of old rows) are skipped, so a store
  that hangs costs those requests one timeout together, not one each.

  A vector-only or similar-notes search carries no mark: it has no keyword
  hits to answer with, so it fails.
  """

  alias Engram.Vector.Qdrant

  @type t :: :atomics.atomics_ref()

  @spec new() :: t()
  def new, do: :atomics.new(1, [])

  @doc """
  True for an error that says the vector store is down, restarting or too
  slow: no connection, a client timeout, a 5xx, or its own search timeout
  (408). False for a refused request (any other 4xx) and `:search_busy`:
  those are the request's fault, or our own load shedding, which must stay
  visible as a retryable refusal.
  """
  @spec outage?(term()) :: boolean()
  def outage?({408, _body}), do: true
  def outage?(reason), do: Qdrant.transient_error?(reason)

  @doc "Remember that this search saw the outage. A no-op without a mark to set."
  @spec mark(keyword()) :: :ok
  def mark(search_opts) do
    case search_opts[:vector_outage] do
      nil -> :ok
      ref -> :atomics.put(ref, 1, 1)
    end
  end

  @spec marked?(keyword()) :: boolean()
  def marked?(search_opts) do
    case search_opts[:vector_outage] do
      nil -> false
      ref -> :atomics.get(ref, 1) == 1
    end
  end
end
