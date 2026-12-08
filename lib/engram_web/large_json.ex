defmodule EngramWeb.LargeJson do
  @moduledoc """
  `Phoenix.Controller.json/2` for replies that may carry note text, with
  its large strings pre-encoded in Rust (`Engram.JsonStrings`), and the
  request process collected right after a reply that carried a lot of it.

  Bandit runs a request inside its keepalive connection process. Every
  binary the request built (the row Postgres sent, the decrypted text, the
  escaped JSON) stays referenced there until that process collects: on its
  5th next request (`gc_every_n_keepalive_requests`) or after 15 s idle
  (hibernation). A 4 MB `get_notes` reply left several times its size
  pinned that long, and replies on different connections stacked. Once the
  reply is sent nothing refers to them, so one collection frees them all
  (`docs/context/process-binary-residency.md`). Bytes still queued in the
  socket stay referenced by the port and free themselves once written.

  The collection is a full sweep of the request process: about 0.2 ms of
  scheduler time on a request-sized heap. Every web note read and most MCP
  replies carry a string of `Engram.JsonStrings.min_bytes/0` or more, so
  collecting after each of them would cost that on nearly every request to
  free a few KB. Only a reply whose pre-encoded strings add up to
  `collect_bytes/0` collects; anything under it pins at most a few hundred
  KB per connection until the process collects on its own.
  """

  @collect_bytes 64 * 1024

  @doc false
  def collect_bytes, do: @collect_bytes

  @spec send(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def send(conn, term) do
    {prepared, bytes} = Engram.JsonStrings.prepare_sized(term)
    conn = Phoenix.Controller.json(conn, prepared)
    if bytes >= @collect_bytes, do: :erlang.garbage_collect()
    conn
  end
end
