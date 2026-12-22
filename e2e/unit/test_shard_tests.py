"""e2e/scripts/shard_tests.py: no test file may be dropped or run twice."""

from pathlib import Path

import pytest

from scripts.shard_tests import SECONDS, assign, main

TESTS = Path(__file__).resolve().parents[1] / "tests"


@pytest.mark.parametrize(("suite", "shards"), [("", 3), ("crdt", 2)])
def test_every_file_lands_in_exactly_one_shard(suite, shards):
    names = sorted(p.name for p in (TESTS / suite).glob("test_*.py"))
    split = assign(names, shards)
    assert sorted(n for files in split for n in files) == names
    assert all(split)


def test_unknown_file_still_runs():
    assert any("test_new.py" in files for files in assign(["test_new.py", *SECONDS], 3))


def test_shard_one_gets_less_when_it_has_other_work():
    names = [f"test_{i}.py" for i in range(20)]
    first, second = assign(names, 2, shard1_extra=40)
    assert len(first) < len(second)


def test_files_keep_the_suite_order():
    assert all(files == sorted(files) for files in assign(list(SECONDS), 3))


def test_every_weight_names_a_real_file():
    real = {p.name for p in TESTS.rglob("test_*.py")}
    assert set(SECONDS) <= real


@pytest.mark.parametrize("args", [["0", "2"], ["3", "2"]])
def test_out_of_range_shard_is_an_error(args):
    assert main([str(TESTS), *args]) == 2


def test_empty_dir_is_an_error(tmp_path):
    assert main([str(tmp_path), "1", "2"]) == 2
