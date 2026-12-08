defmodule EngramWeb.LargeJson do
  @moduledoc """
  `Phoenix.Controller.json/2` for replies that may carry note text, with
  its large strings pre-encoded in Rust (`Engram.JsonStrings`), and the
  request process collected right after a reply that carried one.

  Bandit runs a request inside its keepalive connection process. Every
  binary the request built (the row Postgres sent, the decrypted text, the
  escaped JSON) stays referenced there until that process collects: on its
  5th next request (`gc_every_n_keepalive_requests`) or after 15 s idle
  (hibernation). A 4 MB `get_notes` reply left several times its size
  pinned that long, and replies on different connections stacked. Once the
  reply is sent nothing refers to them, so one collection frees them all
  (`docs/context/process-binary-residency.md`). Bytes still queued in the
  socket stay referenced by the port and free themselves once written.

  A small reply (no string of `Engram.JsonStrings.min_bytes/0` or more)
  is sent as is: it pinned little and a collection would cost more.
  """

  @spec send(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def send(conn, term) do
    {prepared, large?} = Engram.JsonStrings.prepare_flagged(term)
    conn = Phoenix.Controller.json(conn, prepared)
    if large?, do: :erlang.garbage_collect()
    conn
  end
end
