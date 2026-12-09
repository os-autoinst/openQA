# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

"""Tests for the ruff configuration in pyproject.toml."""

import re
import tomllib
from pathlib import Path

_lint = tomllib.loads((Path(__file__).resolve().parent.parent / "pyproject.toml").read_text())["tool"]["ruff"]["lint"]
_selector = re.compile(r"^[A-Z]{1,8}\d*$")


def _selectors() -> list[str]:
    per_file = [selector for selectors in _lint["per-file-ignores"].values() for selector in selectors]
    return [*_lint["extend-select"], *_lint["ignore"], *per_file]


def test_selectors_are_rule_codes_not_names() -> None:
    names = [selector for selector in _selectors() if not _selector.match(selector)]

    assert names == [], f"python3-ruff 0.11.13 (Leap 16.0) rejects rule names, use codes: {names}"
