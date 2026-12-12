"""Offline tests for the deterministic package-existence checker.

No test makes a network request. The HTTP registry is tested through a fake
_fetch() so retry/error behavior is deterministic.
"""

from __future__ import annotations

import importlib.util
import json
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
CHECKER_PATH = REPO_ROOT / "scripts" / "check-package-existence.py"
FIXTURE_ROOT = REPO_ROOT / "tests" / "ci" / "fixtures" / "manifests"


def _load_checker():
    spec = importlib.util.spec_from_file_location(
        "check_package_existence", CHECKER_PATH
    )
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


@pytest.fixture(scope="session")
def checker():
    return _load_checker()


@pytest.fixture
def fake_registry(checker):
    return checker.FakeRegistry({})


def _results_map(results):
    return {(item.ref.ecosystem, item.ref.name): item.result for item in results}


def test_discover_fixture_manifests(checker):
    refs = checker.discover(FIXTURE_ROOT)
    keys = {ref.key for ref in refs}

    expected = {
        ("pypi", "requests"),
        ("pypi", "pytest"),
        ("pypi", "flask"),
        ("pypi", "toml"),
        ("npm", "left-pad"),
        ("npm", "@scope/pkg"),
        ("npm", "jest"),
        ("go", "github.com/!example/!mod"),
        ("go", "golang.org/x/text"),
        ("rust", "serde"),
        ("rust", "actual-crate"),
        ("rust", "tempfile"),
        ("ansible", "community.general"),
        ("ansible", "ansible.posix"),
        ("ansible", "geerlingguy.docker"),
    }
    assert expected <= keys

    # Direct URLs, editable installs, local paths, git sources and false
    # environment markers must not be treated as registry packages.
    assert ("pypi", "ignored") not in keys
    assert ("pypi", "direct-url") not in keys
    assert ("npm", "file-dep") not in keys
    assert ("npm", "git-dep") not in keys
    assert ("rust", "local") not in keys
    assert ("rust", "gitdep") not in keys
    assert ("go", "github.com/!example/!local") not in keys


def test_fake_registry_all_exists(checker):
    refs = checker.discover(FIXTURE_ROOT)
    registry = checker.FakeRegistry(
        {ref.key: checker.RegistryResult("exists", 200, None, 1) for ref in refs}
    )

    results = checker.check(FIXTURE_ROOT, registry)

    assert results
    assert all(item.result.status == "exists" for item in results)
    assert len(registry.calls) == len(refs)


def test_missing_package_fails_closed(checker, monkeypatch, tmp_path, capsys):
    refs = checker.discover(FIXTURE_ROOT)
    registry = checker.FakeRegistry(
        {
            ref.key: checker.RegistryResult("exists", 200, None, 1)
            for ref in refs
            if ref.key != ("pypi", "requests")
        }
    )
    monkeypatch.setattr(checker, "HttpRegistry", lambda **kwargs: registry)
    summary = tmp_path / "step-summary.md"
    monkeypatch.setenv("GITHUB_STEP_SUMMARY", str(summary))
    report = tmp_path / "report.json"

    rc = checker.main(["--root", str(FIXTURE_ROOT), "--json", str(report)])

    assert rc == 1
    payload = json.loads(report.read_text())
    assert payload["summary"]["missing"] == 1
    missing = [row for row in payload["results"] if row["status"] == "missing"]
    assert missing[0]["ecosystem"] == "pypi"
    assert missing[0]["name"] == "requests"

    # The log line and the job summary both carry file:line, not just the file.
    location = f"{missing[0]['source']}:{missing[0]['line']}"
    assert missing[0]["line"]
    assert f"missing: pypi:requests ({location})" in capsys.readouterr().out
    table = summary.read_text()
    assert "| Status | Ecosystem | Package | Source |" in table
    assert f"| missing | pypi | `requests` | `{location}` |" in table


def test_step_summary_reports_all_clear(checker, monkeypatch, tmp_path):
    refs = checker.discover(FIXTURE_ROOT)
    registry = checker.FakeRegistry(
        {ref.key: checker.RegistryResult("exists", 200, None, 1) for ref in refs}
    )
    monkeypatch.setattr(checker, "HttpRegistry", lambda **kwargs: registry)
    summary = tmp_path / "step-summary.md"
    summary.write_text("earlier step\n")
    monkeypatch.setenv("GITHUB_STEP_SUMMARY", str(summary))

    rc = checker.main(["--root", str(FIXTURE_ROOT), "--json", str(tmp_path / "r.json")])

    assert rc == 0
    text = summary.read_text()
    assert text.startswith("earlier step\n")  # appended, not overwritten
    assert f"Checked **{len(refs)}** package references" in text
    assert "All referenced packages exist" in text
    assert "| Status |" not in text


def test_registry_error_fails_closed(checker, monkeypatch, tmp_path):
    refs = checker.discover(FIXTURE_ROOT)
    registry = checker.FakeRegistry(
        {
            ref.key: checker.RegistryResult("error", 503, "unavailable", 3)
            for ref in refs
        }
    )
    monkeypatch.setattr(checker, "HttpRegistry", lambda **kwargs: registry)
    report = tmp_path / "report.json"

    rc = checker.main(["--root", str(FIXTURE_ROOT), "--json", str(report)])

    assert rc == 1
    assert json.loads(report.read_text())["summary"]["error"] == len(refs)


def test_report_only_returns_zero(checker, monkeypatch, tmp_path):
    refs = checker.discover(FIXTURE_ROOT)
    registry = checker.FakeRegistry(
        {
            ref.key: checker.RegistryResult("missing", 404, "not found", 1)
            for ref in refs
        }
    )
    monkeypatch.setattr(checker, "HttpRegistry", lambda **kwargs: registry)
    report = tmp_path / "report.json"

    rc = checker.main(
        [
            "--root",
            str(FIXTURE_ROOT),
            "--json",
            str(report),
            "--report-only",
        ]
    )

    assert rc == 0
    assert json.loads(report.read_text())["summary"]["missing"] == len(refs)


def test_http_registry_404_is_missing(checker):
    registry = checker.HttpRegistry(retries=1, sleep=lambda _: None)
    registry._fetch = lambda _url: (404, None, None)  # type: ignore[method-assign]

    result = registry.check("pypi", "does-not-exist")

    assert result.status == "missing"
    assert result.http_status == 404
    assert result.attempts == 1


def test_http_registry_retries_transient_then_succeeds(checker):
    registry = checker.HttpRegistry(retries=3, sleep=lambda _: None)
    calls = []

    def fake_fetch(_url):
        calls.append(_url)
        if len(calls) == 1:
            return 503, None, None
        return 200, b"{}", None

    registry._fetch = fake_fetch  # type: ignore[method-assign]

    result = registry.check("pypi", "requests")

    assert result.status == "exists"
    assert result.attempts == 2
    assert len(calls) == 2


def test_http_registry_exhausted_retries_is_error(checker):
    registry = checker.HttpRegistry(retries=2, sleep=lambda _: None)
    registry._fetch = lambda _url: (503, None, None)  # type: ignore[method-assign]

    result = registry.check("pypi", "requests")

    assert result.status == "error"
    assert result.http_status == 503
    assert result.attempts == 2


def test_http_registry_unexpected_4xx_is_error(checker):
    registry = checker.HttpRegistry(retries=3, sleep=lambda _: None)
    registry._fetch = lambda _url: (403, None, None)  # type: ignore[method-assign]

    result = registry.check("npm", "left-pad")

    assert result.status == "error"
    assert result.http_status == 403
    assert result.attempts == 1


def test_http_registry_ansible_role_missing(checker):
    registry = checker.HttpRegistry(retries=1, sleep=lambda _: None)
    registry._fetch = lambda _url: (200, b'{"count": 0}', None)  # type: ignore[method-assign]

    result = registry.check("ansible", "missing-role")

    assert result.status == "missing"


def test_http_registry_ansible_role_malformed_json_is_error(checker):
    registry = checker.HttpRegistry(retries=1, sleep=lambda _: None)
    registry._fetch = lambda _url: (200, b"not json", None)  # type: ignore[method-assign]

    result = registry.check("ansible", "some-role")

    assert result.status == "error"
    assert result.error == "malformed JSON"


def test_http_registry_dotted_ansible_name_falls_back_to_role(checker):
    registry = checker.HttpRegistry(retries=1, sleep=lambda _: None)
    calls = []

    def fake_fetch(url):
        calls.append(url)
        if len(calls) == 1:
            return 404, None, None  # collection endpoint: not a collection
        return 200, b'{"count": 1}', None  # role search: exists

    registry._fetch = fake_fetch  # type: ignore[method-assign]

    result = registry.check("ansible", "geerlingguy.docker")

    assert result.status == "exists"
    assert len(calls) == 2
    assert "/roles/" in calls[1]


def test_current_repository_has_no_missing_with_fake_registry(checker):
    refs = checker.discover(REPO_ROOT)
    registry = checker.FakeRegistry(
        {ref.key: checker.RegistryResult("exists", 200, None, 1) for ref in refs}
    )

    results = checker.check(REPO_ROOT, registry)

    assert results
    assert all(item.result.status == "exists" for item in results)


def test_json_report_schema(checker, monkeypatch, tmp_path):
    refs = checker.discover(FIXTURE_ROOT)
    registry = checker.FakeRegistry(
        {ref.key: checker.RegistryResult("exists", 200, None, 1) for ref in refs}
    )
    monkeypatch.setattr(checker, "HttpRegistry", lambda **kwargs: registry)
    report = tmp_path / "report.json"

    assert checker.main(["--root", str(FIXTURE_ROOT), "--json", str(report)]) == 0
    payload = json.loads(report.read_text())

    assert set(payload) >= {"root", "ecosystems", "summary", "results"}
    assert payload["summary"] == {
        "exists": len(refs),
        "missing": 0,
        "error": 0,
    }
    for row in payload["results"]:
        assert set(row) >= {
            "ecosystem",
            "name",
            "source",
            "status",
            "http_status",
            "error",
            "attempts",
        }
        assert row["status"] == "exists"
