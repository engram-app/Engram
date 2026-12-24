defmodule Engram.QdrantIntegration do
  @moduledoc """
  What the real-Qdrant tests share: the server, prod's limits on a test collection, and its
  drop when the test exits.

  `on_exit` runs in its own process, which does not see the test's
  per-process `:qdrant_url` override. Once a Bypass suite has deleted the
  global `:qdrant_url`, a bare `Qdrant.delete_collection/1` there goes to the
  compiled localhost:6333 default, fails, and the collection stays on CI's
  2 GB tmpfs Qdrant until it SIGBUSes. So the URL is captured now and
  re-installed inside the callback, and a failed drop fails the test.
  """

  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant
  alias Engram.Vector.QdrantLayout

  @doc "The real server these tests run against."
  @spec url() :: String.t()
  def url do
    System.get_env("QDRANT_URL") ||
      Application.get_env(:engram, :qdrant_url, "http://localhost:6333")
  end

  @doc """
  Turns on strict mode for `col` with prod's limits. `desired_strict/1` alone
  does nothing on a fresh collection: it holds no `enabled`, and without that
  the server stores the limits and checks none of them.
  """
  @spec prod_limits(String.t()) :: :ok
  def prod_limits(col) do
    strict =
      :cloud
      |> QdrantLayout.desired_strict()
      |> Map.merge(QdrantLayout.unindexed_refused(:cloud))
      # Prod has this one (read 2026-12-23), but not from us.
      |> Map.put("unindexed_filtering_update", false)
      |> Map.put("enabled", true)

    {:ok, %{status: 200}} =
      Req.patch("#{Qdrant.base_url()}/collections/#{col}", json: %{strict_mode_config: strict})

    :ok
  end

  @spec drop_on_exit(String.t(), (-> any())) :: :ok
  def drop_on_exit(col, after_drop \\ fn -> :ok end) do
    url = ServiceConfig.get(:qdrant_url)

    ExUnit.Callbacks.on_exit(fn ->
      ServiceConfig.put_override(:qdrant_url, url)
      :ok = Qdrant.delete_collection(col)
      after_drop.()
    end)
  end
end
