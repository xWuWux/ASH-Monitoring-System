#!/usr/bin/env python3
"""Parse `mutmut results --all true` and compute a mutation score.

This is deliberately a parser, not a test runner. It reads mutmut's own
outcome lines, counts every raw outcome, and reports a score with an explicit
denominator. The default is report-only; `--fail-under` is opt-in until a
threshold is agreed in issue #69.

Score denominator: killed + survived + timeout. A per-mutant timeout is a
failed mutation (the test did not prove it killed), so it stays in the
denominator. Skipped/untested mutants are reported separately and excluded
from the score because mutmut did not execute them.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from collections import Counter
from pathlib import Path
from typing import Optional

VALID_STATUSES = {"killed", "survived", "timeout", "skipped"}
ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
LINE_RE = re.compile(r"^\s*(\S+):\s*([A-Za-z][A-Za-z -]*)\s*$")


def parse_results(text: str) -> Counter[str]:
    """Return raw mutmut outcome counts, or raise ValueError on bad input."""
    counts: Counter[str] = Counter()
    for raw_line in text.splitlines():
        line = ANSI_RE.sub("", raw_line).strip()
        if not line:
            continue
        match = LINE_RE.match(line)
        if not match:
            raise ValueError(f"unrecognized mutmut result line: {raw_line!r}")
        _mutant, status = match.groups()
        status = status.strip().lower()
        if status not in VALID_STATUSES:
            raise ValueError(f"unknown mutmut status {status!r} in: {raw_line!r}")
        counts[status] += 1
    if not counts:
        raise ValueError("no mutmut result lines found")
    return counts


def compute(counts: Counter[str], threshold: Optional[float]) -> dict[str, object]:
    killed = counts["killed"]
    survived = counts["survived"]
    timeout = counts["timeout"]
    skipped = counts["skipped"]
    scored = killed + survived + timeout
    score = (killed / scored * 100.0) if scored else 0.0
    if threshold is None:
        status = "report-only"
    elif score >= threshold:
        status = "pass"
    else:
        status = "fail"
    return {
        "counts": {
            "killed": killed,
            "survived": survived,
            "timeout": timeout,
            "skipped": skipped,
        },
        "total": scored + skipped,
        "scored": scored,
        "score": round(score, 2),
        "score_denominator": "killed + survived + timeout",
        "threshold": threshold,
        "status": status,
    }


def markdown(payload: dict[str, object]) -> str:
    counts = payload["counts"]
    assert isinstance(counts, dict)
    lines = [
        "## Mutation score",
        "",
        f"Score: **{payload['score']}%** "
        f"(killed / killed + survived + timeout; denominator "
        f"{payload['scored']} of {payload['total']} mutants).",
        "",
        "| Outcome | Count |",
        "|---|---:|",
        f"| killed | {counts['killed']} |",
        f"| survived | {counts['survived']} |",
        f"| timeout | {counts['timeout']} |",
        f"| skipped/untested | {counts['skipped']} |",
        "",
        f"Status: **{payload['status']}**",
    ]
    if payload["threshold"] is not None:
        lines.append(f"Threshold: {payload['threshold']}%")
    return "\n".join(lines) + "\n"


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Parse mutmut results and compute a mutation score."
    )
    parser.add_argument("results", type=Path, help="mutmut results text file")
    parser.add_argument("--json", type=Path, help="write JSON report")
    parser.add_argument(
        "--summary",
        type=Path,
        help="append a Markdown table (e.g. GITHUB_STEP_SUMMARY)",
    )
    parser.add_argument(
        "--fail-under",
        type=float,
        default=None,
        help="fail below this percentage; omitted means report-only",
    )
    parser.add_argument(
        "--report-only",
        action="store_true",
        help="always exit 0, even when --fail-under would fail",
    )
    args = parser.parse_args(argv)

    if args.report_only and args.fail_under is not None:
        print("--report-only and --fail-under are mutually exclusive", file=sys.stderr)
        return 2

    try:
        counts = parse_results(args.results.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        print(f"mutation-score: {exc}", file=sys.stderr)
        return 2

    payload = compute(counts, args.fail_under)
    if args.json:
        args.json.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    if args.summary:
        with args.summary.open("a", encoding="utf-8") as handle:
            handle.write(markdown(payload))
    print(
        f"mutation-score: {payload['score']}% "
        f"(killed={payload['counts']['killed']} "
        f"survived={payload['counts']['survived']} "
        f"timeout={payload['counts']['timeout']} "
        f"skipped={payload['counts']['skipped']}) "
        f"status={payload['status']}"
    )

    if args.report_only or args.fail_under is None:
        return 0
    return 0 if payload["status"] == "pass" else 1


if __name__ == "__main__":
    raise SystemExit(main())
