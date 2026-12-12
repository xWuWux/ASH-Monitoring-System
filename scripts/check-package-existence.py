#!/usr/bin/env python3
"""Deterministic package-existence checker for LLM-generated dependencies.

The checker reads committed manifests and explicit install commands, extracts
package names, and asks the official registry whether each name exists. It
never installs a package, never executes a build backend, and never calls an
LLM.

Exit codes:
    0  every discovered package exists
    1  at least one package is missing, or a registry check failed
    2  invalid invocation / unreadable manifest

Registry policy is fail-closed: HTTP 404/410 means missing; HTTP 429, 5xx,
timeouts, DNS/TLS errors, and malformed responses are retried and then fail.
"""

from __future__ import annotations

import argparse
import configparser
import json
import os
import random
import re
import shlex
import sys
import time
import tomllib
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable, Optional

try:
    from packaging.requirements import InvalidRequirement, Requirement
    from packaging.utils import canonicalize_name
except ImportError as exc:  # pragma: no cover - CI installs this explicitly
    raise SystemExit(
        "packaging is required: pip install packaging PyYAML pytest"
    ) from exc

try:
    import yaml
except ImportError:  # pragma: no cover - Ansible fixtures need PyYAML
    yaml = None


USER_AGENT = (
    "ash-package-existence/1.0 (+https://github.com/xWuWux/ASH-Monitoring-System)"
)
INSTALLERS = {
    "pip",
    "pip3",
    "npm",
    "go",
    "cargo",
    "ansible-galaxy",
}
TEXT_SUFFIXES = {".sh", ".bash", ".yml", ".yaml"}


@dataclass(frozen=True)
class PackageRef:
    ecosystem: str
    name: str
    source: str
    line: Optional[int] = None
    detail: str = ""

    @property
    def key(self) -> tuple[str, str]:
        return (self.ecosystem, self.name)


@dataclass
class RegistryResult:
    status: str  # exists | missing | error
    http_status: Optional[int] = None
    error: Optional[str] = None
    attempts: int = 0


@dataclass
class CheckResult:
    ref: PackageRef
    result: RegistryResult


class Registry:
    """Registry interface used by tests and the HTTP implementation."""

    def check(self, ecosystem: str, name: str) -> RegistryResult:
        raise NotImplementedError


class HttpRegistry(Registry):
    """Official-registry metadata client.

    Only metadata endpoints are used. No installer is executed.
    """

    def __init__(self, timeout: float = 10.0, retries: int = 3, sleep=time.sleep):
        self.timeout = timeout
        self.retries = max(1, retries)
        self._sleep = sleep

    def _url(self, ecosystem: str, name: str) -> str:
        if ecosystem == "pypi":
            return f"https://pypi.org/pypi/{urllib.parse.quote(name)}/json"
        if ecosystem == "npm":
            # npm accepts the scoped form with an encoded slash.
            return f"https://registry.npmjs.org/{urllib.parse.quote(name, safe='@')}"
        if ecosystem == "go":
            return f"https://proxy.golang.org/{name}/@v/list"
        if ecosystem == "rust":
            return f"https://crates.io/api/v1/crates/{urllib.parse.quote(name)}"
        if ecosystem == "ansible":
            if "." in name:
                namespace, collection = name.split(".", 1)
                return (
                    "https://galaxy.ansible.com/api/v3/collections/"
                    f"{urllib.parse.quote(namespace)}/{urllib.parse.quote(collection)}/"
                )
            return (
                "https://galaxy.ansible.com/api/v1/roles/?name="
                f"{urllib.parse.quote(name)}"
            )
        raise ValueError(f"unknown ecosystem: {ecosystem}")

    def _fetch(self, url: str) -> tuple[Optional[int], Optional[bytes], Optional[str]]:
        request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(request, timeout=self.timeout) as response:
                return response.status, response.read(), None
        except urllib.error.HTTPError as exc:
            return exc.code, None, None
        except urllib.error.URLError as exc:
            return None, None, f"network: {exc.reason}"
        except TimeoutError:
            return None, None, "timeout"
        except Exception as exc:  # noqa: BLE001 - registry errors are data
            return None, None, f"{type(exc).__name__}: {exc}"

    def _check_url(self, url: str, *, parse_role: bool) -> RegistryResult:
        last_error: Optional[str] = None
        last_status: Optional[int] = None
        for attempt in range(1, self.retries + 1):
            status, body, error = self._fetch(url)
            last_status = status
            last_error = error
            if status == 200:
                if parse_role:
                    try:
                        payload = json.loads(body or b"{}")
                    except json.JSONDecodeError:
                        last_error = "malformed JSON"
                        if attempt < self.retries:
                            delay = min(2 ** (attempt - 1), 8) + random.uniform(0, 0.25)
                            self._sleep(delay)
                            continue
                        return RegistryResult(
                            "error", status, "malformed JSON", attempt
                        )
                    if payload.get("count") == 0:
                        return RegistryResult(
                            "missing", status, "role not found", attempt
                        )
                return RegistryResult("exists", status, None, attempt)
            if status in (404, 410):
                return RegistryResult("missing", status, "not found", attempt)
            if status is not None and 400 <= status < 500 and status != 429:
                return RegistryResult(
                    "error", status, f"unexpected HTTP {status}", attempt
                )
            if attempt < self.retries:
                delay = min(2 ** (attempt - 1), 8) + random.uniform(0, 0.25)
                self._sleep(delay)
        return RegistryResult(
            "error", last_status, last_error or "registry check failed", self.retries
        )

    def _check_ansible(self, name: str) -> RegistryResult:
        # Ansible role names can contain dots (geerlingguy.docker), so a dotted
        # name is ambiguous: try the collection endpoint first, then the role
        # search endpoint. Only a confirmed 404/410 falls through.
        if "." in name:
            namespace, collection = name.split(".", 1)
            collection_url = (
                "https://galaxy.ansible.com/api/v3/collections/"
                f"{urllib.parse.quote(namespace)}/{urllib.parse.quote(collection)}/"
            )
            collection_result = self._check_url(collection_url, parse_role=False)
            if collection_result.status != "missing":
                return collection_result
        role_url = (
            "https://galaxy.ansible.com/api/v1/roles/?name="
            f"{urllib.parse.quote(name)}"
        )
        return self._check_url(role_url, parse_role=True)

    def check(self, ecosystem: str, name: str) -> RegistryResult:
        if ecosystem == "ansible":
            return self._check_ansible(name)
        return self._check_url(self._url(ecosystem, name), parse_role=False)


class FakeRegistry(Registry):
    """Test double: no network, deterministic results."""

    def __init__(self, results: dict[tuple[str, str], RegistryResult]):
        self.results = results
        self.calls: list[tuple[str, str]] = []

    def check(self, ecosystem: str, name: str) -> RegistryResult:
        self.calls.append((ecosystem, name))
        return self.results.get(
            (ecosystem, name), RegistryResult("missing", 404, "not found", 1)
        )


def _source(path: Path, root: Path, line: Optional[int] = None) -> str:
    try:
        rel = path.relative_to(root)
    except ValueError:
        rel = path
    return f"{rel}:{line}" if line is not None else str(rel)


def _skip_fixture(path: Path, root: Path) -> bool:
    if "tests/ci/fixtures" not in path.as_posix():
        return False
    return "tests/ci/fixtures" not in root.as_posix()


def _python_requirement(
    line: str, path: Path, root: Path, lineno: int
) -> Optional[PackageRef]:
    text = line.strip()
    if not text or text.startswith("#"):
        return None
    if text.startswith(("-r ", "--requirement ")):
        return None  # recursively handled by the caller
    if text.startswith(("-e ", "--editable ")):
        return None
    if text.startswith("-"):
        return None
    try:
        req = Requirement(text)
    except InvalidRequirement:
        return None
    if req.url:
        return None
    if req.marker is not None:
        try:
            if not req.marker.evaluate(
                {
                    "sys_platform": "linux",
                    "platform_system": "Linux",
                    "python_version": "3.12",
                }
            ):
                return None
        except Exception:
            # An unevaluable marker is not proof that the package is absent.
            return None
    return PackageRef(
        "pypi",
        canonicalize_name(req.name),
        _source(path, root, lineno),
        lineno,
        "requirements",
    )


def _parse_requirements(path: Path, root: Path, seen: set[Path]) -> list[PackageRef]:
    resolved = path.resolve()
    if resolved in seen or not path.is_file():
        return []
    seen.add(resolved)
    refs: list[PackageRef] = []
    for lineno, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
        stripped = line.strip()
        include = None
        if stripped.startswith(("-r ", "--requirement ")):
            include = stripped.split(None, 1)[1].strip()
        if include:
            include_path = (path.parent / include).resolve()
            refs.extend(_parse_requirements(include_path, root, seen))
            continue
        ref = _python_requirement(line, path, root, lineno)
        if ref:
            refs.append(ref)
    return refs


def _python_refs(root: Path) -> list[PackageRef]:
    refs: list[PackageRef] = []
    seen: set[Path] = set()
    for path in sorted(root.rglob("requirements*.txt")):
        if _skip_fixture(path, root):
            continue
        refs.extend(_parse_requirements(path, root, seen))

    for path in sorted(root.rglob("pyproject.toml")):
        if _skip_fixture(path, root):
            continue
        try:
            data = tomllib.loads(path.read_text())
        except tomllib.TOMLDecodeError:
            continue
        project = data.get("project", {})
        for dep in project.get("dependencies", []) or []:
            ref = _python_requirement(dep, path, root, 0)
            if ref:
                refs.append(ref)
        for group in (project.get("optional-dependencies", {}) or {}).values():
            for dep in group or []:
                ref = _python_requirement(dep, path, root, 0)
                if ref:
                    refs.append(ref)
        poetry = data.get("tool", {}).get("poetry", {})
        for section in ("dependencies", "dev-dependencies"):
            for name, spec in (poetry.get(section, {}) or {}).items():
                if name.lower() == "python":
                    continue
                if isinstance(spec, dict) and any(
                    key in spec for key in ("path", "git", "url")
                ):
                    continue
                refs.append(
                    PackageRef(
                        "pypi",
                        canonicalize_name(name),
                        _source(path, root),
                        detail="poetry",
                    )
                )
        for group in (poetry.get("group", {}) or {}).values():
            for name, spec in (group.get("dependencies", {}) or {}).items():
                if isinstance(spec, dict) and any(
                    key in spec for key in ("path", "git", "url")
                ):
                    continue
                refs.append(
                    PackageRef(
                        "pypi",
                        canonicalize_name(name),
                        _source(path, root),
                        detail="poetry-group",
                    )
                )

    for path in sorted(root.rglob("setup.cfg")):
        if _skip_fixture(path, root):
            continue
        parser = configparser.ConfigParser()
        try:
            parser.read(path)
        except configparser.Error:
            continue
        value = parser.get("options", "install_requires", fallback="")
        for lineno, line in enumerate(value.splitlines(), 1):
            ref = _python_requirement(line, path, root, lineno)
            if ref:
                refs.append(ref)
    return refs


def _npm_refs(root: Path) -> list[PackageRef]:
    refs: list[PackageRef] = []
    for path in sorted(root.rglob("package.json")):
        if _skip_fixture(path, root):
            continue
        try:
            data = json.loads(path.read_text())
        except json.JSONDecodeError:
            continue
        for section in (
            "dependencies",
            "devDependencies",
            "optionalDependencies",
            "peerDependencies",
        ):
            for name, spec in (data.get(section, {}) or {}).items():
                if not isinstance(spec, str):
                    continue
                if spec.startswith(
                    ("file:", "link:", "workspace:", "git+", "http:", "https:", ".")
                ):
                    continue
                refs.append(
                    PackageRef(
                        "npm",
                        name,
                        _source(path, root),
                        detail=section,
                    )
                )
    return refs


def _go_escape(module: str) -> str:
    # Go proxy path escaping: uppercase letters become !lowercase.
    return "".join("!" + ch.lower() if ch.isupper() else ch for ch in module)


def _go_refs(root: Path) -> list[PackageRef]:
    refs: list[PackageRef] = []
    for path in sorted(root.rglob("go.mod")):
        if _skip_fixture(path, root):
            continue
        in_require = False
        replace_local: set[str] = set()
        lines = path.read_text(errors="replace").splitlines()
        for lineno, line in enumerate(lines, 1):
            stripped = line.strip()
            if stripped.startswith("replace ") and "=>" in stripped:
                left = stripped[len("replace ") :].split("=>", 1)[0].strip()
                right = stripped.split("=>", 1)[1].strip()
                if right.startswith((".", "/")) or not right:
                    replace_local.add(left.split()[0])
            if stripped.startswith("require ("):
                in_require = True
                continue
            if in_require and stripped == ")":
                in_require = False
                continue
            if in_require:
                parts = stripped.split()
                if not parts or parts[0].startswith("//"):
                    continue
                module = parts[0]
                if module in replace_local:
                    continue
                refs.append(
                    PackageRef(
                        "go",
                        _go_escape(module),
                        _source(path, root, lineno),
                        lineno,
                        "go.mod require",
                    )
                )
            elif stripped.startswith("require "):
                parts = stripped.split()
                if len(parts) >= 2 and parts[1] not in replace_local:
                    refs.append(
                        PackageRef(
                            "go",
                            _go_escape(parts[1]),
                            _source(path, root, lineno),
                            lineno,
                            "go.mod require",
                        )
                    )
    return refs


def _cargo_refs(root: Path) -> list[PackageRef]:
    refs: list[PackageRef] = []
    for path in sorted(root.rglob("Cargo.toml")):
        if _skip_fixture(path, root):
            continue
        try:
            data = tomllib.loads(path.read_text())
        except tomllib.TOMLDecodeError:
            continue
        tables: list[dict] = []
        for key, value in data.items():
            if key in ("dependencies", "dev-dependencies", "build-dependencies"):
                tables.append(value)
            elif key == "workspace" and isinstance(value, dict):
                tables.append(value.get("dependencies", {}))
            elif key == "target" and isinstance(value, dict):
                for target in value.values():
                    if isinstance(target, dict):
                        tables.append(target.get("dependencies", {}))
        for table in tables:
            for name, spec in (table or {}).items():
                if isinstance(spec, dict):
                    if any(key in spec for key in ("path", "git")) or spec.get(
                        "workspace"
                    ):
                        continue
                    actual = spec.get("package", name)
                else:
                    actual = name
                refs.append(
                    PackageRef(
                        "rust",
                        str(actual),
                        _source(path, root),
                        detail="Cargo dependency",
                    )
                )
    return refs


def _ansible_refs(root: Path) -> list[PackageRef]:
    if yaml is None:
        return []
    refs: list[PackageRef] = []
    for path in sorted(root.rglob("requirements.y*ml")):
        if _skip_fixture(path, root):
            continue
        try:
            data = yaml.safe_load(path.read_text()) or {}
        except yaml.YAMLError:
            continue
        for collection in data.get("collections", []) or []:
            if isinstance(collection, str):
                name = collection
            elif isinstance(collection, dict):
                name = collection.get("name")
            else:
                name = None
            if name:
                refs.append(
                    PackageRef(
                        "ansible", name, _source(path, root), detail="collection"
                    )
                )
        for role in data.get("roles", []) or []:
            if not isinstance(role, dict):
                continue
            name = role.get("name")
            src = role.get("src")
            if src and not name:
                continue  # arbitrary Git source: cannot resolve a registry name
            if name:
                refs.append(
                    PackageRef("ansible", name, _source(path, root), detail="role")
                )
    return refs


def _install_refs(root: Path) -> list[PackageRef]:
    refs: list[PackageRef] = []
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        if _skip_fixture(path, root):
            continue
        if path.name.startswith("Dockerfile"):
            pass
        elif path.suffix not in TEXT_SUFFIXES:
            continue
        try:
            lines = path.read_text(errors="replace").splitlines()
        except OSError:
            continue
        for lineno, line in enumerate(lines, 1):
            if line.lstrip().startswith("#"):
                continue
            # Split shell command chains; keep only installer segments.
            for segment in re.split(r"\s*(?:&&|\|\||;)\s*", line):
                segment = segment.strip()
                if segment.startswith("RUN "):
                    segment = segment[4:].strip()
                try:
                    tokens = shlex.split(segment)
                except ValueError:
                    continue
                if not tokens:
                    continue
                if tokens[0] == "sudo":
                    tokens = tokens[1:]
                if not tokens:
                    continue
                installer = Path(tokens[0]).name
                if installer not in INSTALLERS:
                    continue
                refs.extend(_parse_installer(installer, tokens, path, root, lineno))
    return refs


def _parse_installer(
    installer: str, tokens: list[str], path: Path, root: Path, lineno: int
) -> list[PackageRef]:
    refs: list[PackageRef] = []
    args = tokens[1:]
    if installer in ("pip", "pip3"):
        if not args or args[0] not in ("install",):
            return []
        args = args[1:]
        skip_next = False
        for token in args:
            if skip_next:
                skip_next = False
                continue
            if token in (
                "-r",
                "--requirement",
                "-c",
                "--constraint",
                "-e",
                "--editable",
            ):
                skip_next = True
                continue
            if token.startswith("-"):
                continue
            try:
                req = Requirement(token)
            except InvalidRequirement:
                continue
            if req.url:
                continue
            refs.append(
                PackageRef(
                    "pypi",
                    canonicalize_name(req.name),
                    _source(path, root, lineno),
                    lineno,
                    "pip install",
                )
            )
    elif installer == "npm":
        if not args or args[0] not in ("install", "i", "add"):
            return []
        args = args[1:]
        for token in args:
            if token.startswith("-"):
                continue
            if token.startswith(
                (".", "/", "file:", "link:", "workspace:", "git+", "http:", "https:")
            ):
                continue
            refs.append(
                PackageRef(
                    "npm",
                    token.split("@", 1)[0] if not token.startswith("@") else token,
                    _source(path, root, lineno),
                    lineno,
                    "npm install",
                )
            )
    elif installer == "go":
        if not args or args[0] != "get":
            return []
        for token in args[1:]:
            if token.startswith("-"):
                continue
            module = token.split("@", 1)[0]
            if module.startswith((".", "/")):
                continue
            refs.append(
                PackageRef(
                    "go",
                    _go_escape(module),
                    _source(path, root, lineno),
                    lineno,
                    "go get",
                )
            )
    elif installer == "cargo":
        if not args or args[0] != "add":
            return []
        for token in args[1:]:
            if token.startswith("-"):
                continue
            refs.append(
                PackageRef(
                    "rust",
                    token.split("@", 1)[0],
                    _source(path, root, lineno),
                    lineno,
                    "cargo add",
                )
            )
    elif installer == "ansible-galaxy":
        if len(args) < 2 or args[0] not in ("collection", "role"):
            return []
        if args[1] not in ("install",):
            return []
        for token in args[2:]:
            if token.startswith("-"):
                continue
            if token.startswith((".", "/", "git+", "http:", "https:")):
                continue
            refs.append(
                PackageRef(
                    "ansible",
                    token,
                    _source(path, root, lineno),
                    lineno,
                    f"ansible-galaxy {args[0]} install",
                )
            )
    return refs


def discover(root: Path, ecosystems: Optional[set[str]] = None) -> list[PackageRef]:
    root = root.resolve()
    ecosystems = ecosystems or {"pypi", "npm", "go", "rust", "ansible"}
    refs: list[PackageRef] = []
    if "pypi" in ecosystems:
        refs.extend(_python_refs(root))
    if "npm" in ecosystems:
        refs.extend(_npm_refs(root))
    if "go" in ecosystems:
        refs.extend(_go_refs(root))
    if "rust" in ecosystems:
        refs.extend(_cargo_refs(root))
    if "ansible" in ecosystems:
        refs.extend(_ansible_refs(root))
    refs.extend(_install_refs(root))

    # Deduplicate by ecosystem/name, retaining the first source location.
    unique: dict[tuple[str, str], PackageRef] = {}
    for ref in refs:
        unique.setdefault(ref.key, ref)
    return sorted(unique.values(), key=lambda item: (item.ecosystem, item.name))


def check(
    root: Path, registry: Registry, ecosystems: Optional[set[str]] = None
) -> list[CheckResult]:
    refs = discover(root, ecosystems)
    results = [
        CheckResult(ref, registry.check(ref.ecosystem, ref.name)) for ref in refs
    ]
    return results


def _summary(results: Iterable[CheckResult]) -> dict[str, int]:
    counts = {"exists": 0, "missing": 0, "error": 0}
    for item in results:
        counts[item.result.status] = counts.get(item.result.status, 0) + 1
    return counts


def _location(ref: PackageRef) -> str:
    return f"{ref.source}:{ref.line}" if ref.line else ref.source


def _markdown_cell(value: object) -> str:
    return str(value).replace("|", "\\|").replace("\n", " ")


def _step_summary(results: list[CheckResult], counts: dict[str, int]) -> str:
    """Render a GitHub Actions job-summary table (Markdown)."""
    lines = [
        "## Package existence",
        "",
        f"Checked **{len(results)}** package references: "
        f"{counts['exists']} exist, {counts['missing']} missing, "
        f"{counts['error']} unresolved errors.",
        "",
    ]
    problems = [item for item in results if item.result.status != "exists"]
    if not problems:
        lines.append("All referenced packages exist in their official registries.")
        return "\n".join(lines) + "\n"
    lines += [
        "| Status | Ecosystem | Package | Source | HTTP | Attempts | Error |",
        "|---|---|---|---|---|---|---|",
    ]
    for item in problems:
        cells = [
            item.result.status,
            item.ref.ecosystem,
            f"`{item.ref.name}`",
            f"`{_location(item.ref)}`",
            item.result.http_status if item.result.http_status is not None else "",
            item.result.attempts,
            item.result.error or "",
        ]
        lines.append("| " + " | ".join(_markdown_cell(c) for c in cells) + " |")
    return "\n".join(lines) + "\n"


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Check that every referenced package exists in its registry."
    )
    parser.add_argument("--root", default=".", help="repository root")
    parser.add_argument(
        "--json", default="package-existence.json", help="JSON report path"
    )
    parser.add_argument("--timeout", type=float, default=10.0)
    parser.add_argument("--retries", type=int, default=3)
    parser.add_argument(
        "--ecosystems",
        default="pypi,npm,go,rust,ansible",
        help="comma-separated ecosystems to check",
    )
    parser.add_argument(
        "--report-only",
        action="store_true",
        help="write the report but exit 0 even when packages are missing",
    )
    args = parser.parse_args(argv)

    root = Path(args.root).resolve()
    ecosystems = {item.strip() for item in args.ecosystems.split(",") if item.strip()}
    registry = HttpRegistry(timeout=args.timeout, retries=args.retries)
    results = check(root, registry, ecosystems)
    counts = _summary(results)

    report = {
        "root": str(root),
        "ecosystems": sorted(ecosystems),
        "summary": counts,
        "results": [
            {
                "ecosystem": item.ref.ecosystem,
                "name": item.ref.name,
                "source": item.ref.source,
                "line": item.ref.line,
                "detail": item.ref.detail,
                "status": item.result.status,
                "http_status": item.result.http_status,
                "error": item.result.error,
                "attempts": item.result.attempts,
            }
            for item in results
        ],
    }
    output = Path(args.json)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(report, indent=2) + "\n")

    print(
        f"checked={len(results)} exists={counts['exists']} "
        f"missing={counts['missing']} errors={counts['error']}"
    )
    for item in results:
        if item.result.status != "exists":
            print(
                f"{item.result.status}: {item.ref.ecosystem}:{item.ref.name} "
                f"({_location(item.ref)})"
            )
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_path:
        with open(summary_path, "a", encoding="utf-8") as handle:
            handle.write(_step_summary(results, counts))
    if counts["missing"] or counts["error"]:
        return 0 if args.report_only else 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
