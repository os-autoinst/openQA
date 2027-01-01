# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

"""Tests for tools/scheduler-tick-stats."""

import lzma
import runpy
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path
from types import ModuleType

import typer
from pytest_mock import MockerFixture
from typer.testing import CliRunner


def _load_scheduler_tick_stats() -> ModuleType:
    loader = SourceFileLoader("scheduler_tick_stats", "tools/scheduler-tick-stats")
    spec = spec_from_loader(loader.name, loader)
    assert spec is not None
    module = module_from_spec(spec)
    loader.exec_module(module)
    return module


stats = _load_scheduler_tick_stats()
runner = CliRunner()


def _tick_line(timestamp: str, duration: str, allocated: int, tail: str = "") -> str:
    return (
        f"[{timestamp}] [debug] [pid:2152] Scheduler took {duration}s"
        f" to perform operations and allocated {allocated} jobs{tail}\n"
    )


def _tick(duration: float, allocated: int = 0, phases: dict[str, float] | None = None) -> object:
    return stats.Tick(
        timestamp="2026-12-14T19:35:08.445718Z", duration=duration, allocated=allocated, queue=None, phases=phases or {}
    )


def test_parse_ticks_reads_timestamp_duration_and_allocation_count() -> None:
    lines = [_tick_line("2026-12-14T19:35:08.445718Z", "36.17720", 79)]

    assert stats.parse_ticks(lines) == [
        stats.Tick(timestamp="2026-12-14T19:35:08.445718Z", duration=36.1772, allocated=79, queue=None, phases={})
    ]


def test_parse_ticks_pairs_a_tick_with_the_queue_size_logged_before_it() -> None:
    lines = [
        "[2026-12-14T19:35:00Z] [debug] [pid:2152] Scheduling: Free workers: 432/1204; Scheduled jobs: 1943\n",
        _tick_line("2026-12-14T19:35:08.445718Z", "36.17720", 79),
    ]

    assert [tick.queue for tick in stats.parse_ticks(lines)] == [1943]


def test_parse_ticks_reads_the_phase_timings_of_the_extended_line() -> None:
    tail = (
        " (online workers: 1204, scheduled jobs: 1943, load: 0.10100s, scan: 1.20200s,"
        " allocate: 0.30300s, reasons: 0.40400s, assign: 34.16720s)"
    )

    tick = stats.parse_ticks([_tick_line("2026-12-14T19:35:08.445718Z", "36.17720", 79, tail)])[0]

    assert tick.phases == {
        "load": 0.101,
        "scan": 1.202,
        "allocate": 0.303,
        "reasons": 0.404,
        "assign": 34.1672,
    }
    assert tick.queue == 1943
    assert tick.workers == 1204


def test_parse_ticks_ignores_a_longer_phase_name_ending_in_a_known_phase() -> None:
    tail = " (load: 0.1s, download: 9.0s, pre-load: 8.0s)"

    tick = stats.parse_ticks([_tick_line("2026-12-14T19:35:08Z", "1.0", 1, tail)])[0]

    assert tick.phases == {"load": 0.1}


def test_summarise_reports_duration_statistics_median_phase_times_and_totals() -> None:
    ticks = [
        _tick(1.0, allocated=1, phases={"load": 0.1, "assign": 0.5}),
        _tick(2.0, allocated=2, phases={"load": 0.3, "assign": 1.0}),
        _tick(3.0, allocated=3, phases={"load": 0.5, "assign": 1.5}),
        _tick(4.0, allocated=4, phases={"load": 0.7, "assign": 2.0}),
    ]

    assert stats.summarise(ticks) == stats.Summary(
        count=4, minimum=1.0, median=2.5, p95=4.0, maximum=4.0, allocated=10, phases={"load": 0.4, "assign": 1.25}
    )


def test_summarise_orders_unknown_phases_after_the_known_ones() -> None:
    ticks = [_tick(1.0, phases={"gc": 0.5, "scan": 1.0})]

    assert list(stats.summarise(ticks).phases) == ["scan", "gc"]


def test_format_report_prints_duration_statistics_phase_split_and_slowest_ticks() -> None:
    ticks = [
        _tick(1.0, allocated=1, phases={"load": 0.1, "assign": 0.5}),
        _tick(4.0, allocated=4, phases={"load": 0.7, "assign": 2.0}),
    ]

    report = stats.format_report(stats.summarise(ticks), ticks, top=1)

    assert report == (
        "Ticks: 2\n"
        "Duration (s): min 1.00000, median 2.50000, p95 4.00000, max 4.00000\n"
        "Allocated jobs: 5\n"
        "Phases (median s, share of the median timed tick): load 0.40000 (16.0%), assign 1.25000 (50.0%)\n"
        "Slowest ticks (1):\n"
        "  2026-12-14T19:35:08.445718Z 4.00000s, 4 jobs, queue unknown (load 0.70000s, assign 2.00000s)"
    )


def test_format_report_states_when_the_input_carries_no_phase_timings() -> None:
    ticks = [_tick(0.0, allocated=0)]

    report = stats.format_report(stats.summarise(ticks), ticks, top=5)

    assert "Phases: no phase timings in the input, tick_phase_timing_enabled is off or the lines predate it" in report
    assert "queue unknown" in report


def test_format_report_prints_a_zero_share_when_the_median_tick_took_no_time() -> None:
    ticks = [_tick(0.0, allocated=0, phases={"load": 0.0})]

    report = stats.format_report(stats.summarise(ticks), ticks, top=5)

    assert "load 0.00000 (0.0%)" in report


def _write_log(path: Path, count: int) -> Path:
    path.write_text(
        "".join(_tick_line(f"2026-12-14T19:35:0{index}Z", f"{index}.5", 3) for index in range(1, count + 1)),
        encoding="utf-8",
    )
    return path


def test_cli_reports_ticks_from_every_given_log(tmp_path: Path) -> None:
    first = _write_log(tmp_path / "first.log", 2)
    second = _write_log(tmp_path / "second.log", 1)

    result = runner.invoke(stats.app, [str(first), str(second)])

    assert result.exit_code == 0
    assert result.output.startswith("Ticks: 3\n")
    assert "Slowest ticks (3):" in result.output


def test_cli_reads_stdin_when_no_log_is_given() -> None:
    tick = _tick_line("2026-12-14T19:35:08Z", "36.1772", 79)

    result = runner.invoke(stats.app, [], input=tick)

    assert result.exit_code == 0
    assert "Ticks: 1" in result.output
    assert "Allocated jobs: 79" in result.output


def test_cli_limits_the_slowest_ticks_to_the_requested_count(tmp_path: Path) -> None:
    log = _write_log(tmp_path / "ticks.log", 3)

    result = runner.invoke(stats.app, [str(log), "--top", "1"])

    assert result.exit_code == 0
    assert "Slowest ticks (1):\n  2026-12-14T19:35:03Z 3.50000s" in result.output


def test_cli_rejects_an_input_without_tick_lines(tmp_path: Path) -> None:
    log = tmp_path / "empty.log"
    log.write_text("[2026-12-14T19:35:08Z] [debug] [pid:2152] Something else\n", encoding="utf-8")

    result = runner.invoke(stats.app, [str(log)])

    assert result.exit_code == 1
    assert "Error: no scheduler tick lines found in the input" in result.output


def test_module_runs_app_when_executed_as_script(mocker: MockerFixture) -> None:
    app_call = mocker.patch.object(typer.Typer, "__call__")

    runpy.run_path("tools/scheduler-tick-stats", run_name="__main__")

    app_call.assert_called_once()


def test_parse_ticks_does_not_carry_the_queue_size_over_to_the_next_tick() -> None:
    lines = [
        "[2026-12-14T19:35:00Z] [debug] [pid:2152] Scheduling: Free workers: 432/1204; Scheduled jobs: 1943\n",
        _tick_line("2026-12-14T19:35:08Z", "36.17720", 79),
        _tick_line("2026-12-14T19:36:08Z", "1.17720", 1),
    ]

    assert [tick.queue for tick in stats.parse_ticks(lines)] == [1943, None]


def test_format_report_keeps_phase_shares_within_the_timed_ticks_of_a_mixed_log() -> None:
    tail = (
        " (online workers: 1204, scheduled jobs: 1943, load: 0.5s, scan: 1.0s,"
        " allocate: 1.0s, reasons: 0.5s, assign: 33.0s)"
    )
    legacy = [_tick(0.5) for _ in range(9)]
    extended = stats.parse_ticks([_tick_line("2026-12-14T19:35:08Z", "36.0", 70, tail)])

    report = stats.format_report(stats.summarise(legacy + extended), legacy + extended, top=1)

    assert "assign 33.00000 (91.7%)" in report
    assert "load 0.50000 (1.4%)" in report


def test_cli_pins_the_statistics_of_three_synthetic_ticks(tmp_path: Path) -> None:
    log = _write_log(tmp_path / "ticks.log", 3)

    result = runner.invoke(stats.app, [str(log)])

    assert result.exit_code == 0
    assert "Ticks: 3" in result.output
    assert "Duration (s): min 1.50000, median 2.50000, p95 3.50000, max 3.50000" in result.output
    assert "Allocated jobs: 9" in result.output


def test_cli_rejects_a_log_file_that_does_not_exist() -> None:
    result = runner.invoke(stats.app, ["/nonexistent/openqa_scheduler"])

    assert result.exit_code == 1
    assert "Error: log file not found: /nonexistent/openqa_scheduler" in result.output


def test_format_report_shows_the_worker_count_of_a_slow_tick() -> None:
    line = _tick_line("2026-12-14T19:35:08Z", "36.0", 70, " (online workers: 1204, scheduled jobs: 1943)")

    tick = stats.parse_ticks([line])[0]

    assert "queue 1943, 1204 workers" in stats.format_report(stats.summarise([tick]), [tick], top=1)


def test_cli_reports_a_stdin_it_cannot_decode() -> None:
    result = runner.invoke(stats.app, [], input=b"\xff\xfe")

    assert result.exit_code == 1
    assert "Error: cannot decode STDIN as UTF-8" in result.output


def test_cli_reads_a_compressed_rotated_log(tmp_path: Path) -> None:
    log = tmp_path / "openqa_scheduler-20261214.xz"
    log.write_bytes(lzma.compress(_tick_line("2026-12-14T19:35:08Z", "36.1772", 79).encode()))

    result = runner.invoke(stats.app, [str(log)])

    assert result.exit_code == 0
    assert "Ticks: 1" in result.output


def test_cli_reports_a_log_it_cannot_decode(tmp_path: Path) -> None:
    log = tmp_path / "binary.log"
    log.write_bytes(b"\xfd\x00\x01")

    result = runner.invoke(stats.app, [str(log)])

    assert result.exit_code == 1
    assert f"Error: cannot read log file {log}" in result.output


def test_cli_reports_a_truncated_compressed_log(tmp_path: Path) -> None:
    log = tmp_path / "truncated.log.xz"
    payload = lzma.compress(
        "".join(_tick_line(f"2026-12-14T19:35:{index:02d}Z", "1.5", 3) for index in range(60)).encode()
    )
    log.write_bytes(payload[: len(payload) // 2])

    result = runner.invoke(stats.app, [str(log)])

    assert result.exit_code == 1
    assert f"Error: cannot read log file {log}" in result.output
