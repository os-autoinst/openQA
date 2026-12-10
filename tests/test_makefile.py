# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

"""Tests for the test selection in the Makefile."""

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
