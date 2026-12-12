# ASH Documentation Index

This index separates the authoritative current documentation from operational
runbooks, historical reviews, and documentation that is still tracked as
missing. Start here before following a link from an older review.

## Current / authoritative

| Document | Purpose |
|---|---|
| [`ARCHITECTURE.md`](ARCHITECTURE.md) | System components, data flow, monitoring layers, security model, and event schema. |
| [`EVENT_SCHEMA.md`](EVENT_SCHEMA.md) | Canonical v1.0 event fields, source/event-type values, trace and integrity fields. |
| [`OBSERVABILITY.md`](OBSERVABILITY.md) | Structured logs, correlation, health endpoints, metrics, tracing, and the optional monitoring stack. |
| [`PROJECT_REPORT.md`](PROJECT_REPORT.md) | Project-level report: delivered components, roadmap items, limitations, and deployment options. |
| [`RELEASING.md`](RELEASING.md) | Release/version policy, tag workflow, release candidates, rollback, and repository settings. |
| [`REMAINING_GAPS.md`](REMAINING_GAPS.md) | Known gaps, hardening items, missing docs, packaging, UI, and chaos-testing status. |
| [`OPERATIONS_RUNBOOK.md`](OPERATIONS_RUNBOOK.md) | Alert-to-procedure runbook, severity/escalation model, recovery steps, and postmortem template. |

## Operational

| Document | Purpose |
|---|---|
| [`OPERATIONS_RUNBOOK.md`](OPERATIONS_RUNBOOK.md) | Start here for an active alert or suspected data-loss incident. |
| [`OBSERVABILITY.md`](OBSERVABILITY.md) | Dashboards, health endpoints, metrics, tracing, and monitoring-stack setup. |
| [`RELEASING.md`](RELEASING.md) | Release, upgrade, rollback, and tag checks. |
| [`REMAINING_GAPS.md`](REMAINING_GAPS.md) | Current limitations and environment-gated work. |
| [`../tests/README.md`](../tests/README.md) | Test suites, local commands, and what is blocking vs report-only. |
| [`../CHANGELOG.md`](../CHANGELOG.md) | Release history. |

## Historical reviews / snapshots

These are point-in-time reviews. They are useful evidence, but their findings
may already be fixed; check the linked issue/PR before acting on them.

| Document | Date/scope |
|---|---|
| [`CODE_REVIEW.md`](CODE_REVIEW.md) | 2026-09-14 review of commit `293c253`; historical code review. |
| [`ERROR_HANDLING_AUDIT.md`](ERROR_HANDLING_AUDIT.md) | 2026-10-24 audit of agent → Kafka → consumer → PostgreSQL → API error handling. |

Branch-only snapshots (not on `main`): `ISSUE_5_STATUS.md`,
`TESTING_STRATEGY.md`, `deepseek-issue5-review.md`, and
`opencode-test-strategy-review.md`. Do not treat them as stable references
until they land on `main`.

## Missing / tracked documentation

| Missing document | Tracking |
|---|---|
| `docs/THREAT_MODEL.md` | #77 |
| `docs/SECURITY_HARDENING.md` | #55 |
| `docs/PERFORMANCE_TUNING.md` | #56 |
| `docs/UPGRADE_GUIDE.md` | #48 |
| `docs/COMPATIBILITY_MATRIX.md` | #84 |
| `docs/CONTRIBUTING.md` | #85 |
| `docs/PERMISSIONS.md` | #79 |
| `SECURITY.md` | #86 |
| `docs/API.md` / OpenAPI | #88 |
| `docs/diagrams/uml.md` | #61 |
| `docs/diagrams/data-flow.md` | #62 |
| `docs/diagrams/sequences.md` | #63 |
| README/docs discoverability | #80 |
| Legacy root artifact cleanup | #81 |
| Configuration reference drift | #82 |

## Documentation rules

- Current/authoritative docs live under `docs/` and are linked from this index.
- Historical reviews stay in place but are labelled with their date/commit.
- Missing docs get a tracking issue before a placeholder file is added.
- Do not create a second canonical copy of a document; link to the existing one.
- No secrets, tokens, credentials, real hostnames, or webhook URLs in docs.
