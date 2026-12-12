"""Tests for scripts/mutation_score.py (no mutmut run required)."""

from __future__ import annotations

import importlib.util
import json
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT = REPO_ROOT / "scripts" / "mutation_score.py"


def _load():
    spec = importlib.util.spec_from_file_location("mutation_score", SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


@pytest.fixture(scope="module")
def scorer():
    return _load()


RESULTS = """\
    consumer.ash_log_export.x__build_handler__mutmut_1: killed
    consumer.ash_log_export.x__build_handler__mutmut_2: survived
    consumer.ash_tracing.x__new_trace_id__mutmut_4: timeout
    consumer.ash_observability.x__redact_text__mutmut_1: skipped
"""


def test_counts_and_score(scorer):
    counts = scorer.parse_results(RESULTS)
    payload = scorer.compute(counts, threshold=None)

    assert payload["counts"] == {
        "killed": 1,
        "survived": 1,
        "timeout": 1,
        "skipped": 1,
    }
    assert payload["scored"] == 3
    assert payload["total"] == 4
    assert payload["score"] == 33.33
    assert payload["status"] == "report-only"
    assert payload["score_denominator"] == "killed + survived + timeout"


def test_threshold_pass_and_fail(scorer):
    counts = scorer.parse_results(RESULTS)

    assert scorer.compute(counts, threshold=30.0)["status"] == "pass"
    assert scorer.compute(counts, threshold=60.0)["status"] == "fail"


def test_cli_report_only_exits_zero(scorer, tmp_path):
    results = tmp_path / "results.txt"
    results.write_text(RESULTS)
    report = tmp_path / "score.json"

    assert scorer.main([str(results), "--json", str(report)]) == 0
    assert json.loads(report.read_text())["status"] == "report-only"


def test_cli_fail_under_exits_one(scorer, tmp_path):
    results = tmp_path / "results.txt"
    results.write_text(RESULTS)

    assert scorer.main([str(results), "--fail-under", "60"]) == 1


def test_cli_report_only_exits_zero_below_threshold(scorer, tmp_path):
    results = tmp_path / "results.txt"
    results.write_text(RESULTS)

    assert scorer.main([str(results), "--report-only"]) == 0


def test_cli_rejects_both_flags(scorer, tmp_path):
    results = tmp_path / "results.txt"
    results.write_text(RESULTS)

    assert scorer.main([str(results), "--fail-under", "60", "--report-only"]) == 2


def test_summary_is_appended(scorer, tmp_path):
    results = tmp_path / "results.txt"
    results.write_text(RESULTS)
    summary = tmp_path / "summary.md"
    summary.write_text("earlier\n")

    assert scorer.main([str(results), "--summary", str(summary)]) == 0
    text = summary.read_text()
    assert text.startswith("earlier\n")
    assert "## Mutation score" in text
    assert "| killed | 1 |" in text
    assert "Status: **report-only**" in text


def test_unknown_status_is_an_error(scorer):
    with pytest.raises(ValueError, match="unknown mutmut status"):
        scorer.parse_results("consumer.mod.x_func__mutmut_1: mystery\n")


def test_empty_results_is_an_error(scorer):
    with pytest.raises(ValueError, match="no mutmut result lines"):
        scorer.parse_results("\n\n")


def test_missing_file_exits_two(scorer, tmp_path):
    assert scorer.main([str(tmp_path / "missing.txt")]) == 2


def test_ansi_codes_are_stripped(scorer):
    counts = scorer.parse_results(
        "\x1b[32mconsumer.mod.x_func__mutmut_1: killed\x1b[0m\n"
    )
    assert counts["killed"] == 1
