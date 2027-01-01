# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

"""Tests for tools/cleanup-test-databases."""

import os
import runpy
import subprocess
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path

import pytest
import typer
from pytest_mock import MockerFixture
from typer.testing import CliRunner

_root = Path(__file__).resolve().parent.parent
_script_path = _root / "tools" / "cleanup-test-databases"
_loader = SourceFileLoader("cleanup_test_databases", str(_script_path))
_spec = spec_from_loader(_loader.name, _loader)
assert _spec is not None
cleanup_tool = module_from_spec(_spec)
_loader.exec_module(cleanup_tool)
runner = CliRunner()


def _make_cluster(root: Path, name: str, *, running: bool = False) -> Path:
    cluster = root / name
    cluster.mkdir()
    if running:
        (cluster / "postmaster.pid").write_text("1\n", encoding="utf-8")
    return cluster


def _touch_old(path: Path) -> None:
    os.utime(path, (0, 0))


def _result(command: list[str], *, returncode: int = 0, stdout: str = "") -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess(command, returncode, stdout, "")


def _patch_run(
    mocker: MockerFixture,
    *,
    status_returncode: int = 0,
    psql_returncode: int = 0,
    clients: str = "0\n",
    stop_returncodes: tuple[int, ...] = (0,),
) -> list[list[str]]:
    commands: list[list[str]] = []
    stop_results = iter(stop_returncodes)

    def fake_run(command: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
        commands.append(command)
        if command[0] == "psql":
            return _result(command, returncode=psql_returncode, stdout=clients)
        if "status" in command:
            return _result(command, returncode=status_returncode)
        return _result(command, returncode=next(stop_results, 1))

    mocker.patch.object(cleanup_tool.subprocess, "run", side_effect=fake_run)
    return commands


def test_cleanup_ignores_a_missing_root(tmp_path: Path) -> None:
    cleanup_tool.cleanup(tmp_path / "missing", 0)


def test_cleanup_removes_old_stopped_cluster_and_keeps_others(tmp_path: Path) -> None:
    old = _make_cluster(tmp_path, "tpg-stale")
    (old / "data").write_text("x", encoding="utf-8")
    default = _make_cluster(tmp_path, "tpg")
    fresh = _make_cluster(tmp_path, "tpg-fresh")
    unrelated = _make_cluster(tmp_path, "other")
    file_path = tmp_path / "tpg-file"
    file_path.write_text("x", encoding="utf-8")
    for path in (old, default, file_path):
        _touch_old(path)
    cleanup_tool.cleanup(tmp_path, 3600)
    assert not old.exists()
    assert default.exists()
    assert fresh.exists()
    assert unrelated.exists()
    assert file_path.exists()


@pytest.mark.parametrize(
    (
        "description",
        "status_returncode",
        "psql_returncode",
        "clients",
        "stop_returncodes",
        "min_age_seconds",
        "removed",
        "error",
        "modes",
    ),
    [
        ("busy cluster is kept", 0, 0, "2\n", (0,), 0, False, "client connections: 2", []),
        ("unknown client state is kept", 0, 1, "", (0,), 0, False, "client connections: unknown", []),
        ("fresh cluster is kept", 0, 0, "0\n", (0,), 3600, False, None, []),
        ("idle cluster is fast-stopped", 0, 0, "0\n", (0,), 0, True, None, ["fast"]),
        ("idle cluster falls back to immediate stop", 0, 0, "0\n", (1, 0), 0, True, None, ["fast", "immediate"]),
        ("failed stop keeps cluster", 0, 0, "0\n", (1,), 0, False, "Failed to stop", ["fast", "immediate"]),
        ("stale pid directory is removed", 1, 0, "0\n", (0,), 0, True, None, []),
    ],
)
def test_cleanup_running_cluster(
    tmp_path: Path,
    mocker: MockerFixture,
    capsys: pytest.CaptureFixture[str],
    *,
    description: str,
    status_returncode: int,
    psql_returncode: int,
    clients: str,
    stop_returncodes: tuple[int, ...],
    min_age_seconds: int,
    removed: bool,
    error: str | None,
    modes: list[str],
) -> None:
    cluster = _make_cluster(tmp_path, "tpg-running", running=True)
    if not min_age_seconds:
        _touch_old(cluster)
    commands = _patch_run(
        mocker,
        status_returncode=status_returncode,
        psql_returncode=psql_returncode,
        clients=clients,
        stop_returncodes=stop_returncodes,
    )
    cleanup_tool.cleanup(tmp_path, min_age_seconds)
    assert cluster.exists() is not removed, description
    if status_returncode:
        assert commands == [["pg_ctl", "-D", str(cluster), "-s", "status"]], description
    else:
        assert commands[0] == ["pg_ctl", "-D", str(cluster), "-s", "status"], description
        assert commands[1][:3] == ["psql", "-h", str(cluster)], description
    stop_commands = [command for command in commands if command[0] == "pg_ctl" and command[-1] == "stop"]
    assert all(command[command.index("-D") + 1] == str(cluster) for command in stop_commands), description
    actual_modes = [command[command.index("-m") + 1] for command in stop_commands]
    assert actual_modes == modes, description
    stderr = capsys.readouterr().err
    if error is None:
        assert not stderr, description
    else:
        assert error in stderr, description


def test_cli_help_and_cleanup(tmp_path: Path) -> None:
    help_result = runner.invoke(cleanup_tool.app, ["--help"])
    assert help_result.exit_code == 0
    assert "--min-age-seconds" in help_result.output
    old = _make_cluster(tmp_path, "tpg-stale")
    _touch_old(old)
    result = runner.invoke(cleanup_tool.app, ["--root", str(tmp_path), "--min-age-seconds", "0"])
    assert result.exit_code == 0
    assert not old.exists()


def test_module_runs_app_when_executed_as_script(mocker: MockerFixture) -> None:
    app_call = mocker.patch.object(typer.Typer, "__call__")
    runpy.run_path(str(_script_path), run_name="__main__")
    app_call.assert_called_once()
