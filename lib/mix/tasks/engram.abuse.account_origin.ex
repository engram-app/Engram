defmodule Mix.Tasks.Engram.Abuse.AccountOrigin do
  @shortdoc "Per-account daily user-agent breakdown (pricing v2 §E)"
  @moduledoc """
  Prints a daily breakdown of MCP tool calls and reply bytes by client class
  for a single user over the last N days. Backs the §E ops review workflow
  when an account fires the OriginAbuseSweep or egress_heavy_account alert.

      mix engram.abuse.account_origin --user=<user uuid> --days=7

  Output format: one row per (day, fingerprint_class) tuple, sorted by
  day desc then count desc. `bytes` is as written (after compression),
  `body_bytes` uncompressed. Pipe through `column -t` for tabular display.
  """

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    {opts, _, _} =
      OptionParser.parse(args, strict: [user: :string, days: :integer])

    user_id = opts[:user] || raise "--user=<id> required"
    days = opts[:days] || 7

    Mix.Task.run("app.start")

    rows = Engram.Abuse.OriginStats.summary(user_id, days)

    if rows == [] do
      Mix.shell().info("no data for user_id=#{user_id} over last #{days} day(s)")
    else
      Mix.shell().info("day\tclass\tcount\tbytes\tbody_bytes")

      Enum.each(rows, fn r ->
        Mix.shell().info("#{r.day}\t#{r.class}\t#{r.count}\t#{r.bytes}\t#{r.body_bytes}")
      end)
    end
  end
end
