defmodule EngramWeb.SmallMessageSerializer do
  @moduledoc """
  `EngramWeb.MeteredSerializer` for the sockets that need no token: a message
  over `max_bytes/0` is refused before anything decodes it. Clients send
  nothing there but joins and heartbeats.

  The size checked is the whole message's; the transport's `max_frame_size`
  is a limit per frame. `V1` is the same check on Phoenix's V1 serializer.
  """

  @behaviour Phoenix.Socket.Serializer

  alias EngramWeb.MeteredSerializer

  @max_bytes 64_000

  @doc "Most bytes of one message, and of one frame."
  def max_bytes, do: @max_bytes

  @impl true
  def decode!(raw, opts), do: raw |> check!() |> MeteredSerializer.decode!(opts)

  @impl true
  defdelegate encode!(msg), to: MeteredSerializer

  @impl true
  def fastlane!(msg), do: MeteredSerializer.fastlane!(msg, __MODULE__)

  @doc false
  def check!(raw) do
    if IO.iodata_length(raw) > @max_bytes, do: raise(ArgumentError, "message too large")
    raw
  end

  defmodule V1 do
    @moduledoc false
    @behaviour Phoenix.Socket.Serializer

    alias EngramWeb.SmallMessageSerializer
    alias Phoenix.Socket.V1.JSONSerializer

    @impl true
    def decode!(raw, opts),
      do: raw |> SmallMessageSerializer.check!() |> JSONSerializer.decode!(opts)

    @impl true
    defdelegate encode!(msg), to: JSONSerializer

    @impl true
    defdelegate fastlane!(msg), to: JSONSerializer
  end
end
