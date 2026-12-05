# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

"""Tests for the inline script metadata that gates a script at its own runtime version."""

import tomllib
from pathlib import Path

_root = Path(__file__).resolve().parent.parent
_label_script = _root / "script" / "openqa-label-all"


def _inline_metadata(path: Path) -> dict:
    lines = path.read_text(encoding="utf-8").splitlines()
    start = lines.index("# /// script")
    end = lines.index("# ///", start + 1)
    return tomllib.loads("\n".join(line.removeprefix("# ") for line in lines[start + 1 : end]))


def test_openqa_label_all_is_gated_at_its_runtime_python_version() -> None:
    project = tomllib.loads((_root / "pyproject.toml").read_text(encoding="utf-8"))
    script = _inline_metadata(_label_script)

    assert project["project"]["requires-python"] == ">=3.12"
    assert script["requires-python"] == ">=3.6", "Leap 15.6 and SLE 15 run the script with Python 3.6.15"
