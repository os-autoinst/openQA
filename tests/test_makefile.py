# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

"""Tests for the test selection in the Makefile."""

import os
import shutil
import subprocess
from pathlib import Path

import pytest

_root = Path(__file__).resolve().parent.parent
_make = shutil.which("make") or ""

pytestmark = pytest.mark.skipif(not _make, reason="make is not available")


def _dry_run_test_target(*arguments: str) -> str:
    return subprocess.run(
        [_make, "-n", "test", *arguments], cwd=_root, capture_output=True, text=True, check=True
    ).stdout


def test_test_docs_recipe_does_not_recurse_into_make() -> None:
    recipe = (_root / "Makefile").read_text(encoding="utf-8").split("test-docs:", 1)[1].split("\n\n", 1)[0]
    assert "$(MAKE)" not in recipe


@pytest.mark.parametrize(
    ("description", "arguments", "expected"),
    [
        ("default", (), True),
        ("single perl test file", ("TESTS=t/16-utils.t",), False),
        ("python tests disabled", ("PYTHON_TESTS=0",), False),
    ],
)
def test_python_unit_tests_follow_the_test_selection(
    description: str, arguments: tuple[str, ...], *, expected: bool
) -> None:
    assert ("-m pytest" in _dry_run_test_target(*arguments)) is expected, description


@pytest.mark.parametrize(
    ("description", "keep_db", "expected_stop"),
    [
        ("failed test run stops database", "0", True),
        ("KEEP_DB keeps database running", "1", False),
    ],
)
def test_test_with_database_stops_database_on_exit(
    tmp_path: Path, description: str, keep_db: str, *, expected_stop: bool
) -> None:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    stop_log = tmp_path / "pg_ctl.log"
    pg_ctl = bin_dir / "pg_ctl"
    pg_ctl.write_text(f'#!/bin/sh\necho "$@" >> "{stop_log}"\n', encoding="utf-8")
    pg_ctl.chmod(0o755)
    db_dir = tmp_path / "db"
    result = subprocess.run(
        [
            _make,
            "-o",
            "node_modules",
            "-o",
            "setup-database",
            "test-with-database",
            f"TEST_PG_PATH={db_dir}",
            f"KEEP_DB={keep_db}",
            "MAKE=false",
        ],
        cwd=_root,
        env={**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}"},
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode != 0, description
    assert stop_log.exists() is expected_stop, description
    if expected_stop:
        assert f"-D {db_dir}" in stop_log.read_text(encoding="utf-8"), description
