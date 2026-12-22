defmodule Engram.ProdShapeTest do
  @moduledoc "The default test DB matches prod's schema shape (#3048)."
  use Engram.DataCase, async: true

  alias Engram.Notes.PathWrites

  test "PUBLIC holds nothing on schema public" do
    assert [[false, false]] =
             Repo.query!(
               "SELECT has_schema_privilege('public', 'public', 'USAGE'), " <>
                 "has_schema_privilege('public', 'public', 'CREATE')"
             ).rows
  end

  test "release P's and R5's drops have run" do
    assert [[0, nil]] =
             Repo.query!(
               "SELECT (SELECT count(*) FROM information_schema.columns " <>
                 "WHERE table_schema = 'public' AND table_name = 'notes' " <>
                 "AND column_name IN ('path_ci_hmac', 'path_ci_id', 'path_length', 'path_len')), " <>
                 "to_regclass('public.chunks')::text"
             ).rows

    assert PathWrites.contracted?()
  end
end
