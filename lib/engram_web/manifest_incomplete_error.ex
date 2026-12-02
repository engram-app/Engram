defmodule EngramWeb.ManifestIncompleteError do
  @moduledoc """
  `/sync/manifest` refused: a live note has no path to serve it at (after
  release P's drop, a note with no name stamp). Served without it, the
  manifest would read to the plugin as a remote delete; 503, so the client
  retries.
  """
  defexception message: "sync manifest: a live note has no path", plug_status: 503
end
