# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

"""Check that Python CLI applications provide help text."""

import os
import re
import subprocess
from pathlib import Path

import pytest

_root = Path(__file__).resolve().parent.parent
_ansi = re.compile(r"\x1b\[[0-9;]*m")


def _python_apps() -> list[Path]:
    apps = []
    for folder in ("tools", "script"):
        for path in sorted((_root / folder).iterdir()):
            if path.is_symlink() or not path.is_file():
                continue
            first_line = path.read_text(encoding="utf-8", errors="ignore").split("\n", 1)[0]
            if first_line.startswith("#!") and "python" in first_line:
                apps.append(path)
    return apps


@pytest.mark.parametrize("path", _python_apps(), ids=lambda path: str(path.relative_to(_root)))
def test_python_cli_application_provides_help(path: Path) -> None:
    env = {**os.environ, "NO_COLOR": "1", "TERM": "dumb"}
    result = subprocess.run(
        [str(path), "--help"], cwd=_root, env=env, capture_output=True, text=True, timeout=30, check=False
    )
    output = _ansi.sub("", result.stdout + result.stderr)
    assert result.returncode == 0, output
    assert "usage" in output.lower(), output
    assert "--help" in output.lower(), output
