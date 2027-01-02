defmodule Engram.RlsMigratorRepo do
  @moduledoc """
  A repo for boot-step tests: `Engram.Repo`, except that each checkout runs as
  `engram_app` (no SUPERUSER, no BYPASSRLS, no tenant set), so a read of a
  FORCE RLS table sees no rows, as prod's migrator does (the RDS master owns
  the tables but is not a superuser). The suite's own login is a superuser
  and would see every row.

  `own_notes!/0` makes it the full restricted self-host: a login that OWNS
  `notes` (so its DDL works) and is still filtered by FORCE RLS.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Ecto.Adapters.SQL.Sandbox

  alias Engram.Repo

  def checkout(fun, opts) do
    Repo.checkout(
      fn ->
        Repo.query!("SET SESSION AUTHORIZATION #{Process.get(__MODULE__, "engram_app")}")

        try do
          fun.()
        after
          Repo.query!("RESET SESSION AUTHORIZATION")
        end
      end,
      opts
    )
  end

  @doc """
  Hands `notes` and its key function to a fresh role with no SUPERUSER and
  no BYPASSRLS, which this process's checkouts then run as. Undone on exit.
  The role carries the database's name: roles are per cluster, and test
  partitions share one.
  """
  def own_notes! do
    [[role, owner]] =
      unboxed([
        "SELECT 'rls_owner_' || current_database(), pg_get_userbyid(relowner)::text " <>
          "FROM pg_class WHERE oid = 'public.notes'::regclass"
      ])

    unboxed(["DROP ROLE IF EXISTS #{role}", "CREATE ROLE #{role}"] ++ owned_by(role))

    unboxed([
      "GRANT USAGE, CREATE ON SCHEMA public TO #{role}",
      "GRANT ALL ON data_migrations TO #{role}"
    ])

    on_exit(fn ->
      unboxed(
        owned_by(owner) ++
          [
            "REVOKE ALL ON data_migrations FROM #{role}",
            "REVOKE ALL ON SCHEMA public FROM #{role}",
            "DROP ROLE #{role}"
          ]
      )
    end)

    Process.put(__MODULE__, role)
    :ok
  end

  defp owned_by(role) do
    [
      "ALTER TABLE public.notes OWNER TO #{role}",
      "ALTER FUNCTION public.notes_derive_core_keys() OWNER TO #{role}"
    ]
  end

  # The last statement's rows.
  defp unboxed(sqls) do
    Sandbox.unboxed_run(Repo, fn -> Enum.map(sqls, &Repo.query!(&1).rows) end) |> List.last()
  end

  defdelegate transaction(fun, opts), to: Repo
  defdelegate query!(sql), to: Repo
  defdelegate query!(sql, params, opts), to: Repo
  defdelegate query(sql, params, opts), to: Repo
end
