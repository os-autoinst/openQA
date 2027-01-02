# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

"""Tests for tools/openqa-run."""

import runpy
import sys
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path
from unittest.mock import ANY, MagicMock

import pytest
from pytest_mock import MockerFixture
from typer.testing import CliRunner

_script_path = Path(__file__).resolve().parent.parent / "tools" / "openqa-run"
_loader = SourceFileLoader("openqa_run", str(_script_path))
_spec = spec_from_loader(_loader.name, _loader)
assert _spec is not None
openqa_run = module_from_spec(_spec)
sys.modules["openqa_run"] = openqa_run
_loader.exec_module(openqa_run)


def test_resolve_basedir_prefers_the_option(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    monkeypatch.setenv("OPENQA_BASEDIR", "/ignored")
    assert openqa_run._resolve_basedir(tmp_path) == tmp_path.resolve()


def test_resolve_basedir_takes_the_environment(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    monkeypatch.setenv("OPENQA_BASEDIR", str(tmp_path))
    assert openqa_run._resolve_basedir(None) == tmp_path.resolve()


def test_resolve_basedir_defaults_to_the_checkout_test_data(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("OPENQA_BASEDIR", raising=False)
    assert openqa_run._resolve_basedir(None) == openqa_run.REPO_ROOT / "t/data"


def test_ensure_test_database_reuses_a_running_instance(
    mocker: MockerFixture, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    monkeypatch.setattr(openqa_run, "TEST_PG_PATH", tmp_path)
    run = mocker.patch.object(openqa_run.subprocess, "run", return_value=mocker.Mock(returncode=0))

    openqa_run._ensure_test_database()

    run.assert_called_once_with(["pg_ctl", "-D", str(tmp_path), "-s", "status"], check=False, capture_output=True)


def test_ensure_test_database_starts_an_existing_cluster(
    mocker: MockerFixture, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setattr(openqa_run, "TEST_PG_PATH", tmp_path)
    run = mocker.patch.object(openqa_run.subprocess, "run", side_effect=[mocker.Mock(returncode=3), mocker.Mock()])

    openqa_run._ensure_test_database()

    assert run.call_args_list[-1].args == (["pg_ctl", "-D", str(tmp_path), "-s", "start"],)
    assert run.call_args_list[-1].kwargs == {"check": True}
    assert f"Starting test database in {tmp_path}" in capsys.readouterr().out


def test_ensure_test_database_initializes_a_missing_cluster(
    mocker: MockerFixture, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    missing = tmp_path / "missing"
    monkeypatch.setattr(openqa_run, "TEST_PG_PATH", missing)
    run = mocker.patch.object(openqa_run.subprocess, "run", side_effect=[mocker.Mock(returncode=3), mocker.Mock()])

    openqa_run._ensure_test_database()

    assert run.call_args_list[-1].args == ([str(openqa_run.REPO_ROOT / "t/test_postgresql"), str(missing)],)
    assert run.call_args_list[-1].kwargs == {"check": True}
    assert f"Starting test database in {missing}" in capsys.readouterr().out


def test_resolve_service_keeps_an_absolute_command() -> None:
    assert openqa_run._resolve_service("/usr/bin/env") == "/usr/bin/env"


def test_resolve_service_resolves_a_command_in_the_working_directory(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    (tmp_path / "my-service").touch()
    monkeypatch.chdir(tmp_path)

    assert openqa_run._resolve_service("my-service") == str(tmp_path / "my-service")


def test_resolve_service_prefers_a_file_of_the_working_directory(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    (tmp_path / "openqa-gru").touch()
    monkeypatch.chdir(tmp_path)

    assert openqa_run._resolve_service("openqa-gru") == str(tmp_path / "openqa-gru")


def test_resolve_service_finds_a_script_of_the_checkout() -> None:
    assert openqa_run._resolve_service("openqa-gru") == str(openqa_run.REPO_ROOT / "script" / "openqa-gru")


def test_resolve_service_falls_back_to_the_search_path() -> None:
    assert openqa_run._resolve_service("openqa-run-not-in-the-checkout") == "openqa-run-not-in-the-checkout"


def test_run_exports_the_basedir_and_propagates_the_exit_code(
    mocker: MockerFixture, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    monkeypatch.delenv("TEST_PG", raising=False)
    run = mocker.patch.object(openqa_run.subprocess, "run", return_value=mocker.Mock(returncode=3))

    with pytest.raises(SystemExit) as exit_info:
        openqa_run.run(MagicMock(args=["--verbose"]), "openqa-gru", basedir=tmp_path)

    assert exit_info.value.code == 3
    run.assert_called_once_with(
        [str(openqa_run.REPO_ROOT / "script" / "openqa-gru"), "--verbose"], check=False, env=ANY
    )
    environment = run.call_args.kwargs["env"]
    assert environment["OPENQA_BASEDIR"] == str(tmp_path)
    assert "TEST_PG" not in environment


def test_run_configures_the_test_database(
    mocker: MockerFixture, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    ensure_test_database = mocker.patch.object(openqa_run, "_ensure_test_database")
    run = mocker.patch.object(openqa_run.subprocess, "run", return_value=mocker.Mock(returncode=0))
    monkeypatch.setattr(openqa_run, "TEST_PG_PATH", tmp_path)

    with pytest.raises(SystemExit) as exit_info:
        openqa_run.run(MagicMock(args=[]), "openqa-gru", test_db=True)

    assert exit_info.value.code == 0
    ensure_test_database.assert_called_once_with()
    environment = run.call_args.kwargs["env"]
    assert environment["TEST_PG"] == f"DBI:Pg:dbname=openqa_test;host={tmp_path}"
    assert environment["OPENQA_DATABASE"] == "test"
    assert environment["OPENQA_WEBUI_MODE"] == "test"


def test_run_reports_a_missing_command(mocker: MockerFixture, capsys: pytest.CaptureFixture[str]) -> None:
    mocker.patch.object(
        openqa_run.subprocess, "run", side_effect=FileNotFoundError(2, "No such file or directory", "missing-command")
    )

    with pytest.raises(SystemExit) as exit_info:
        openqa_run.run(MagicMock(args=[]), "missing-command")

    assert exit_info.value.code == 127
    assert "Error: Command 'missing-command' not found." in capsys.readouterr().err


def test_run_reports_a_failing_test_database(mocker: MockerFixture, capsys: pytest.CaptureFixture[str]) -> None:
    mocker.patch.object(
        openqa_run,
        "_ensure_test_database",
        side_effect=openqa_run.subprocess.CalledProcessError(2, ["pg_ctl"]),
    )
    service = mocker.patch.object(openqa_run.subprocess, "run")

    with pytest.raises(SystemExit) as exit_info:
        openqa_run.run(MagicMock(args=[]), "openqa-gru", test_db=True)

    assert exit_info.value.code == 2
    service.assert_not_called()
    assert "Error: 'pg_ctl' failed with exit code 2." in capsys.readouterr().err


def test_run_maps_a_signal_death_to_128_plus_the_signal(mocker: MockerFixture) -> None:
    mocker.patch.object(openqa_run.subprocess, "run", return_value=mocker.Mock(returncode=-9))

    with pytest.raises(SystemExit) as exit_info:
        openqa_run.run(MagicMock(args=[]), "openqa-gru")

    assert exit_info.value.code == 137


def test_cli_forwards_extra_arguments_to_the_service(mocker: MockerFixture, tmp_path: Path) -> None:
    run = mocker.patch.object(openqa_run.subprocess, "run", return_value=mocker.Mock(returncode=0))

    result = CliRunner().invoke(openqa_run.app, ["--basedir", str(tmp_path), "openqa-gru", "--verbose"])

    assert result.exit_code == 0
    run.assert_called_once_with(
        [str(openqa_run.REPO_ROOT / "script" / "openqa-gru"), "--verbose"], check=False, env=ANY
    )


def test_cli_starts_the_test_database_when_requested(
    mocker: MockerFixture, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    ensure_test_database = mocker.patch.object(openqa_run, "_ensure_test_database")
    run = mocker.patch.object(openqa_run.subprocess, "run", return_value=mocker.Mock(returncode=0))
    monkeypatch.setattr(openqa_run, "TEST_PG_PATH", tmp_path)

    result = CliRunner().invoke(openqa_run.app, ["--test-db", "openqa-gru"])

    assert result.exit_code == 0
    ensure_test_database.assert_called_once_with()
    assert run.call_args.kwargs["env"]["TEST_PG"] == f"DBI:Pg:dbname=openqa_test;host={tmp_path}"


def test_run_maps_an_interrupt_to_130(mocker: MockerFixture) -> None:
    mocker.patch.object(openqa_run.subprocess, "run", side_effect=KeyboardInterrupt)

    with pytest.raises(SystemExit) as exit_info:
        openqa_run.run(MagicMock(args=[]), "openqa-gru")

    assert exit_info.value.code == 130


def test_module_runs_the_cli_when_executed_as_script(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sys, "argv", ["openqa-run", "--help"])

    with pytest.raises(SystemExit) as exit_info:
        runpy.run_path(str(_script_path), run_name="__main__")

    assert exit_info.value.code == 0
