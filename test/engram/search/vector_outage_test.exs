defmodule Engram.Search.VectorOutageTest do
  use ExUnit.Case, async: true

  alias Engram.Search.VectorOutage

  test "an outage: no connection, a client timeout, a 5xx, the store's own timeout" do
    for reason <- [
          %Req.TransportError{reason: :econnrefused},
          %Req.TransportError{reason: :timeout},
          {500, %{}},
          {503, "restarting"},
          {408, %{}}
        ],
        do: assert(VectorOutage.outage?(reason), inspect(reason))
  end

  test "not an outage: load shedding, a refused request, an unreadable answer" do
    for reason <- [:search_busy, {400, %{}}, {404, %{}}, {429, %{}}, {200, "oops"}, :boom],
        do: refute(VectorOutage.outage?(reason), inspect(reason))
  end

  test "a mark lasts for the search that carries it; without one nothing is marked" do
    opts = [vector_outage: VectorOutage.new()]
    refute VectorOutage.marked?(opts)
    assert :ok = VectorOutage.mark(opts)
    assert VectorOutage.marked?(opts)

    refute VectorOutage.marked?(vector_outage: VectorOutage.new())
    assert :ok = VectorOutage.mark([])
    refute VectorOutage.marked?([])
  end
end
