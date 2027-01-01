defmodule Engram.Release.FloorTest do
  use ExUnit.Case, async: true

  alias Engram.Release.Floor

  test "the floor is priv/release_floor, a release-vX.Y.Z tag" do
    assert Floor.tag() == "priv/release_floor" |> File.read!() |> String.trim()
    assert Floor.tag() =~ ~r/\Arelease-v\d+\.\d+\.\d+\z/
    assert Floor.version() == Version.parse!(String.replace_prefix(Floor.tag(), "release-v", ""))
  end

  # Relative to the file, so raising the floor edits one place.
  test "at_least?/1 compares versions, not strings" do
    %Version{major: ma, minor: mi, patch: pa} = Floor.version()
    tag = fn ma, mi, pa -> "release-v#{ma}.#{mi}.#{pa}" end

    assert Floor.at_least?(Floor.tag())
    assert Floor.at_least?(tag.(ma, 0, 0))
    refute Floor.at_least?(tag.(ma, mi, pa + 1))
    # One more digit and a leading 1 (0.176 for 0.76): above as a version,
    # below as a string.
    refute Floor.at_least?(tag.(ma, mi + 10 ** length(Integer.digits(mi)), 0))
  end

  # R8: bodies are read from note_bodies from 0.76 on (Engram.Notes.NoteBody).
  test "the floor covers R8's requirement" do
    assert Floor.at_least?("release-v0.76.0")
  end

  # 0.87.0 dropped the legacy Qdrant payload indexes, `p` included. 0.82.0
  # to 0.86.0 filter note deletes and counts on `p`, which prod's strict mode
  # (unindexed_filtering_update=false) refuses until a ~1.35M point rebuild.
  test "the floor covers the Qdrant legacy index drop" do
    assert Floor.at_least?("release-v0.87.0")
  end

  # S5 (Engram#2523): the write stop (`Engram.Folders.WriteStop`) serves
  # folder moves with no floor check, so the floor must stay at or above the
  # moved-folder feed release (release A), and the tag must contain 2609
  # (`priv/release_floor_contains`).
  test "the floor covers the S5 moved-folder feed" do
    assert Floor.at_least?("release-v0.88.0")
  end

  # S6 (Engram#2523): root writes (`Engram.Folders.Rows`), the marker stop
  # (`Engram.Folders.MarkerStop`) and the attachment write stop
  # (`Engram.Attachments.WriteStop`) run with no floor check, so the floor
  # must stay at or above their readers' release (release D), and the tag
  # must contain 2641 (`priv/release_floor_contains`).
  test "the floor covers the S6 root-row, explicit-folder and attachment readers" do
    assert Floor.at_least?("release-v0.90.0")
  end

  # S6 step 4 (Engram#2523): release E stopped marker writes, and the tag must
  # contain 2649 (`priv/release_floor_contains`). Release J retires the folder
  # marker delete and the hash writes on the guarantee that no rollback target
  # inserts a marker again.
  test "the floor covers the S6 marker write stop" do
    assert Floor.at_least?("release-v0.91.0")
  end

  # S6 step 3, release K (Engram#2523): K drops `folders.full_path_hmac` and
  # `folders_full_path`. Release J (Engram#2707) stopped every read and write
  # of both; release I (0.95.0) still reads the column. J's tag lives only in
  # `priv/release_floor`; what proves that tag is J is its merge commit in
  # `priv/release_floor_contains` (checked against the tag by
  # `scripts/check_floor_tag_on_main.sh`). Red until that line is filled in.
  test "the floor is above release I and must contain J's merge commit" do
    assert Version.compare(Floor.version(), Version.parse!("0.95.0")) == :gt

    lines =
      for line <- File.read!("priv/release_floor_contains") |> String.split("\n"),
          not String.starts_with?(line, "#"),
          String.contains?(line, "Engram#2707"),
          do: line

    assert [line] = lines
    assert line =~ ~r/\A[0-9a-f]{40} /
  end

  # Release N (Engram#2732): live notes stop storing path_*
  # (`Engram.Notes.PathWrites`, no floor check), so the floor must stay at or
  # above the release that reads keyless rows (release M, Engram#2729), and
  # the tag must contain M's merge commit (`priv/release_floor_contains`).
  test "the floor covers release M's keyless note reads" do
    assert Floor.at_least?("release-v0.99.0")

    lines =
      for line <- File.read!("priv/release_floor_contains") |> String.split("\n"),
          not String.starts_with?(line, "#"),
          String.contains?(line, "Engram#2729"),
          do: line

    assert [line] = lines
    assert line =~ ~r/\A[0-9a-f]{40} /
  end

  # Release P (`Engram.Release.NotesPathContract`) drops notes.path_ci_hmac,
  # path_ci_id, path_length and path_len. Release N (0.100.0) reads all
  # four in every `Note` struct read and in link resolution, so a rollback
  # past the drop would fail every note read. Release O (0.101.0) stops
  # those reads; 0.101.1 adds the `name_key` gate and keyless batch reads.
  # The drop runs with no floor check, so the floor must stay at or above
  # 0.101.1 and contain all three merge commits (`priv/release_floor_contains`).
  test "the floor covers 0.101.1, which stops reading the notes path keys" do
    assert Floor.at_least?("release-v0.101.1")

    pinned =
      for line <- File.read!("priv/release_floor_contains") |> String.split("\n"),
          not String.starts_with?(line, "#"),
          do: line

    for pr <- ~w(Engram#2739 Engram#2741 Engram#2745) do
      assert [line] = Enum.filter(pinned, &String.contains?(&1, pr)), pr
      assert line =~ ~r/\A[0-9a-f]{40} /
    end
  end

  # Chunks retirement step 3: no release from this one on reads or writes
  # `chunks` (`Engram.Indexing.ChunkRows`). 0.106.0 and older read `chunks`
  # only, so a rollback below 0.107.0 would miss every note re-indexed
  # since; 0.107.0 and later read `chunk_points` once the copy is done or
  # the write-stop latch is set (both on SaaS). The floor is 0.107.1, not
  # 0.107.0: 0.107.0's budget sweep plans quadratic on prod for big tenants
  # (Engram#2826), so it is not a safe rollback target. The floor tag must
  # contain 2806 and 2826 (`priv/release_floor_contains`).
  test "the floor covers 0.107.1, which reads chunk_points only and sweeps linearly" do
    assert Floor.at_least?("release-v0.107.0")
    assert Floor.at_least?("release-v0.107.1")

    pinned = File.read!("priv/release_floor_contains") |> String.split("\n")

    for {pr, sha} <- [
          {"Engram#2806", "6ab9415c7009a402d62625ba53179c7f2801900f"},
          {"Engram#2826", "a9573a4c06bb40b7cfb687cb71bc08ab79c05be4"}
        ] do
      assert [line] = Enum.filter(pinned, &String.contains?(&1, pr)), pr
      assert String.starts_with?(line, sha <> " "), pr
    end
  end

  # R5 (`Engram.Release.ChunksContract`) drops the `chunks` table. 0.107.1 to
  # 0.110.0 still delete a note's `chunks` rows on re-index, trash strip,
  # CleanupVault and hard delete, so a rollback to one of them fails those
  # paths once the table is gone. R4 (0.111.0, Engram#2824) is the first
  # release that neither reads nor writes `chunks` on SaaS; the drop runs
  # with no floor check. The floor tag must contain R4's merge commit
  # (`priv/release_floor_contains`).
  test "the floor covers R4, which neither reads nor writes chunks" do
    assert Floor.at_least?("release-v0.111.0")

    pinned = File.read!("priv/release_floor_contains") |> String.split("\n")

    assert [line] = Enum.filter(pinned, &String.contains?(&1, "Engram#2824"))
    assert String.starts_with?(line, "64a477f2c9fa6088b709fe9e34dad448ff3a3fda ")
  end

  # SQL phase 2, T3 (Engram#3049): the floor is the T2 release that ran in
  # prod. 0.119.0 was tagged but its e2e gate refused the deploy, so it is
  # 0.119.1. The tag must contain what T3 needs on every rollback target
  # (`priv/release_floor_contains`): the display_ct read stop (3000), the
  # explicit state writes and note_attrs rebuild (3067), the folder envelope
  # reader moves (3073) and the CRDT-state body read (3098).
  #
  # Not covered: stopping the bookkeeping writes on `notes`. 0.119.x still
  # READS them from `notes` (`Engram.Notes.IndexState`), so that stop needs a
  # floor at the later release that switches those reads.
  test "the floor covers the T2 release" do
    assert Floor.at_least?("release-v0.119.1")

    pinned = File.read!("priv/release_floor_contains") |> String.split("\n")

    for {pr, sha} <- [
          {"Engram#3000", "cd5e15f2a7b158ad6144ffb616d1b6ae0cd477e6"},
          {"Engram#3067", "331d50269fc8192d6fbd3371dd2cd3315558027c"},
          {"Engram#3073", "07b92a54edc414abd0425c28f36712f992446b8f"},
          {"Engram#3098", "cba1e8c2a67f8cdb4468af6f7655a337cccbbce2"}
        ] do
      assert [line] = Enum.filter(pinned, &String.contains?(&1, pr)), pr
      assert String.starts_with?(line, sha <> " "), pr
    end
  end

  # The search rework's steps with no way back: the drop of the stored keyword
  # vectors needs the write stop (3156) on every rollback target, the 2x
  # rebuild needs a release that can cut at those sizes (3135) and that reads
  # the rebuild switch as a flag (3247).
  test "the floor covers the keyword vector drop and the 2x rebuild" do
    assert Floor.at_least?("release-v0.125.0")

    pinned = File.read!("priv/release_floor_contains") |> String.split("\n")

    for {pr, sha} <- [
          {"Engram#3156", "cdae2e82da306b9315466e3c7577ed2d61dcbc58"},
          {"Engram#3135", "af66aa39c496475b29ceb5804b013da5bed22023"},
          {"Engram#3247", "97ef692f7740cc0c0adb8dab965737a713838215"}
        ] do
      assert [line] = Enum.filter(pinned, &String.contains?(&1, pr)), pr
      assert String.starts_with?(line, sha <> " "), pr
    end
  end

  # The delete of the 16-bit search vectors (`Engram.Workers.DropDenseVectors`)
  # has no way back: every rollback target must write and search `dense4_512`
  # (3346, first in 0.130.0). 0.131.2 and not 0.130.0, because the daily
  # re-index of a release before it can charge users (3403).
  test "the floor covers the 16-bit vector's delete" do
    assert Floor.at_least?("release-v0.131.2")

    pinned = File.read!("priv/release_floor_contains") |> String.split("\n")

    for {pr, sha} <- [
          {"Engram#3346", "6b49799aa79e08b3d17885f050b3dfe14d72dc91"},
          {"Engram#3403", "5359afe0874bfe4250a4d65be181bada50b36d48"}
        ] do
      assert [line] = Enum.filter(pinned, &String.contains?(&1, pr)), pr
      assert String.starts_with?(line, sha <> " "), pr
    end
  end

  # SQL phase 2, T4d (Engram#3054): `Engram.Release.DisplayContract` drops
  # `chunk_points.display_ct`. 0.125.0 and older name it in their schema, so
  # there every search and key rotation would fail on the missing column.
  test "the floor covers the display_ct drop" do
    assert Floor.at_least?("release-v0.126.0")

    assert [line] =
             File.read!("priv/release_floor_contains")
             |> String.split("\n")
             |> Enum.filter(&String.contains?(&1, "Engram#3134"))

    assert String.starts_with?(line, "48f847d5def859fb0a29fba5db7d05c2ed260d75 ")
  end
end
