defmodule Engram.Http.Retry do
  @moduledoc "`Req` `:retry` functions shared by the clients a user's search waits on."

  @doc """
  Retry at once a connection that failed before any response: refused, or a
  pooled one the other side closed as we sent on it. A new connection succeeds,
  or reaches another server behind a load balancer. Never a timeout (the server
  may be working, a retry doubles the wait) and never a response. Pair it with
  `max_retries: 1`, on requests that are safe to send twice.
  """
  @spec lost_connection(Req.Request.t(), Req.Response.t() | Exception.t()) :: false | {:delay, 0}
  def lost_connection(_request, %Req.TransportError{reason: reason})
      when reason in [:closed, :econnrefused],
      do: {:delay, 0}

  def lost_connection(_request, _response_or_exception), do: false
end
