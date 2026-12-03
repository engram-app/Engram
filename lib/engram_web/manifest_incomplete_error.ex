defmodule EngramWeb.ManifestIncompleteError do
  @moduledoc """
  `/sync/manifest` refused after release P's drop: a live note has no path
  to serve it at (no name stamp), or two notes share one derived path (a
  stored path left from before the drop may be stale, so it is never
  served). Served anyway, the plugin would trash a file; 503,
  so the client retries.
  """
  defexception message: "sync manifest: a live note has no path", plug_status: 503
end
