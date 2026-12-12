# Test Expansion Strategy (Load, Resilience, Mutation)

This document records the decisions for the test-expansion work requested
after the security/contract/Kafka-E2E foundation. It is deliberately explicit
about what is implemented, what is deferred, and what still needs a decision.

## Scope decisions

| Layer | Decision | Where |
|---|---|---|
| Load/performance | Implement k6 against the Compose stack; hard per-endpoint gates | `tests/performance/k6/`, `ci.yml` ephemeral job |
| DAST | **Deferred.** JSON/JWT API, no UI, no OpenAPI spec; low ROI until compliance requires it | This document |
| Resilience | Implement PostgreSQL stop/start and API→PostgreSQL Toxiproxy latency; no Chaos Mesh | `tests/resilience/`, `.github/workflows/nightly.yml` |
| Accessibility | **N/A.** No frontend exists; Grafana is vendor UI | This document |
| Mutation | Implement mutmut 3.8.1 over `src/consumer`, pure unit tests only, nightly, 120-minute cap | `setup.cfg`, `.github/workflows/nightly.yml` |

## 1. k6 load test

- **Tool:** k6 v0.54.0, pinned binary plus SHA-256 in `ci.yml`. The existing
  `tests/performance/load_api.py` stays as the small every-PR regression
  guard; it is not replaced.
- **Endpoints (per-endpoint gates):**
  - `/api/v1/events?limit=50`
  - `/api/v1/hosts`
  - `/api/v1/stats/timeline?hours=24`
  - `/api/v1/stats/top-commands?hours=24&limit=20`
  - `/api/v1/sessions?limit=50`
- **Load:** 20 constant VUs for 60 seconds; each VU cycles through all
  endpoints with 100 ms think time.
- **Correctness gates (always enforced):** failed requests `< 1%` and
  checks `> 99%` per endpoint. A 503, timeout, or non-JSON response fails
  the run even while latency is in calibration.
- **Latency target gates (report-only during calibration):** average
  `< 200 ms` and p95 `< 500 ms` per endpoint. The first 2–3 runs use
  `K6_ENFORCE=false`; flip `K6_ENFORCE=true` in `ci.yml` only after three
  consecutive runs show **both** gates met on every endpoint with margin.
  One failing metric keeps the gate report-only. Do not call the latency
  gates enforced while `K6_ENFORCE=false`.
- **Seed:** `tests/performance/k6/seed.sql` inserts 500,000 `command_logs`
  rows over 30 days (20 hosts, ~16.7k in the last 24 hours), 20,000
  `sessions`, and 50,000 `file_changes`. Spreading the rows makes the
  24-hour window selective for `idx_cmd_logs_log_timestamp`; a dense 500k
  window defeats that index and turns the test into a worst-case seq scan.
  The seed **truncates** the tables and is test-only. CI requires
  `ASH_SEED_CONFIRM=disposable`, and the destructive work runs in one
  transaction; a failed insert cannot leave a half-truncated dataset.
- **CI trigger:** existing `ephemeral-deploy-benchmarks` job, which runs on
  push to `main` and manual dispatch. It is not in the required-to-merge
  chain, so PR time is unaffected.
- **Why not every PR:** stack build + 500k seed + 60s load adds roughly
  2–4 minutes and is noisy on a shared runner. PRs keep the Python p95
  check.

### Known risk

The 24-hour window contains about 16.7k rows, not the full 500k seed, so the
aggregate queries are selective. `/api/v1/hosts` (`COUNT(DISTINCT session_id)`),
`/api/v1/stats/timeline` and `/api/v1/stats/top-commands` remain the likely
bottleneck, but `/api/v1/events` and `/api/v1/sessions` also fail the average
gate. The dominant cost is the API opening a new PostgreSQL connection per
request plus four synchronous gunicorn workers, before query planning matters.
The k6 events request has no `command` filter, so the `ILIKE` path is not
exercised by this load test. If the target fails, do not silently relax it:
capture p50/p95, add the missing time/aggregate index or rewrite the query, and
re-baseline. The gate is intentionally strict because it is the requested SLO;
the first 2–3 runs are calibration and use `K6_ENFORCE=false`. A 30-day seed
plus `idx_cmd_logs_log_timestamp` is the minimum schema support for the 24-hour
queries; materialized rollups are a separate product change.

### Calibration baseline (run 42503052348)

First report-only run was a manual `workflow_dispatch` on the
`test/load-resilience-mutation` branch, commit `4f64d67`, not a `main` push.
It used 20 VUs, 60 s, 500k rows spread over 30 days, with
`idx_cmd_logs_log_timestamp` present. All endpoints returned HTTP 200;
`checks` = 1.0 and the old `endpoint_failed` label was 0 for every endpoint.
After the #69 k6 label fix, correctness is reported as `endpoint_ok_*` with
rate `> 0.99`; the table below keeps the historical label. Latency is above
the target:

| Endpoint | avg | p95 |
|---|---:|---:|
| `/api/v1/events?limit=50` | 282 ms | 417 ms |
| `/api/v1/hosts` | 370 ms | 554 ms |
| `/api/v1/sessions?limit=50` | 273 ms | 386 ms |
| `/api/v1/stats/timeline?hours=24` | 407 ms | 578 ms |
| `/api/v1/stats/top-commands?hours=24&limit=20` | 403 ms | 572 ms |

This confirms the gate is not achievable yet. The API opens a new
PostgreSQL connection per request (`src/consumer/api_server.py:243-244`), so
connection setup and four synchronous gunicorn workers dominate before the
query plan matters. A later `main` push run (`49026853417`) reproduced the
same failure pattern: overall average 360 ms, p95 546 ms, zero failures.
Do not flip `K6_ENFORCE=true` until the API has a connection pool and/or the
24-hour aggregates are pre-computed, then rerun and record three consecutive
baselines. Track this in issue #69.

There is no reverse proxy in Compose, so 502/504 cannot be produced. The
failure gate covers 5xx/503, timeouts, and non-JSON responses.

## 2. Resilience

- **What is implemented:** `tests/resilience/postgres-outage.sh` plus
  `deployments/docker/docker-compose.resilience.yml` and
  `deployments/docker/toxiproxy.json`.
  - Toxiproxy proxies the API's PostgreSQL connection only; the consumer
    keeps its direct connection.
  - The script waits for the authenticated data path (the consumer creates
    the schema after `/health/ready` is already true), then injects
    200 ms ± 50 ms latency, asserts HTTP 200 and that latency increased,
    removes the toxic, and stops PostgreSQL. It asserts `/health/ready` and
    `/api/v1/events` return 503 within a wall-clock deadline, then starts
    PostgreSQL and asserts 200 without an API restart. The latency ceiling
    is 3 s because the API opens a new DB connection per request and runs two
    queries; 1 s was not reachable for this endpoint.
- **What is not implemented:** real DB failover (Compose has one PostgreSQL,
  no replica), Kafka outage/reconnect in this script, Chaos Mesh (requires
  Kubernetes), and Toxiproxy on the consumer→Kafka link. The script name and
  docs scope this to PostgreSQL; Kafka reconnect remains a separate gap.
- **CI:** `.github/workflows/nightly.yml` is on `main` and registered for
  03:00 UTC plus manual dispatch. A manual run has not yet been attached to
  #69. The k6 load test is **not** in this nightly workflow; it remains in
  `ci.yml` on main push/manual.

## 3. Mutation testing

- **Tool:** mutmut 3.8.1.
- **Configuration:** `setup.cfg` `[mutmut]`:
  - `source_paths = src/consumer`
  - `pytest_add_cli_args_test_selection = tests/unit/python`
  - `pytest_add_cli_args = -x -q`
  - `mutate_only_covered_lines = true`
- **Why only unit tests:** integration/contract/degradation/Kafka tests need
  PostgreSQL or Kafka; running them once per mutant is impractical. The unit
  suite mocks those services.
- **Runtime:** `timeout 7200 mutmut run` (120-minute cap), artifacts
  uploaded. The mutation **score** is report-only until a threshold is
  agreed, but tool failures and the 120-minute timeout fail the job (they
  mean the experiment did not run). `mutmut run` exits 0 even with surviving
  mutants, so a green job without a parsed score is not a quality signal.
- **Layout fix (test-only):** `src/consumer/__init__.py` makes the sibling
  modules importable as `consumer.*`; `tests/conftest.py` imports them that
  way, installs flat aliases for existing tests, and resets the in-memory
  Flask-Limiter between test runs (mutmut may execute the suite twice in one
  process). The dashed `ash-consumer.py` is excluded from mutation because it
  cannot be imported as a package member; renaming it behind a launcher is a
  separate production refactor.
- **Real baseline (local, Python 3.12, main `c79e1c4`):** mutmut generated
  1,796 mutants and completed: 930 killed, 864 survived, 2 timeout. Score
  `930 / 1796 = 51.78%` using killed / (killed + survived + timeout).
  This is calibration evidence, not a CI baseline. The 2 timeouts are
  per-mutant test timeouts and remain in the denominator.
- **Score parser:** `scripts/mutation_score.py` reads
  `mutmut results --all true`, counts every raw outcome, writes JSON plus a
  GitHub step summary, and supports opt-in `--fail-under`. The nightly job
  runs it report-only until a threshold is agreed; do not re-add
  `continue-on-error` around the mutation run.
- **Current gate:** the mutation job is `workflow_dispatch` only until a
  threshold is agreed and a stable CI baseline exists. The package-import
  refactor for the dashed main module remains a follow-up; it is not required
  for the sibling-module score above.

## 4. DAST — deferred

ZAP/Nuclei would mostly re-test authentication/RBAC, which the contract
tests already cover. There is no OpenAPI spec, no browser UI, and no
server-rendered HTML, so spidering/XSS have little surface. SQL injection is
already mitigated by parameterized queries; the only dynamic interval value
is parsed as an integer. If compliance later requires DAST, run a
report-only ZAP baseline monthly, or Nuclei with a curated template set,
against a staging deployment with an ingress.

## 5. Accessibility — N/A

No frontend exists. `docs/REMAINING_GAPS.md` explicitly says the UI is
future work. When a UI is built, add Playwright + axe-core for WCAG checks
and Lighthouse CI for performance/accessibility budgets.

## 6. Follow-ups

1. Run the k6 job once on `main` and record the baseline in
   `docs/PROJECT_REPORT.md`; if the gate fails, fix the query/index rather
   than weakening it.
2. Add Kafka outage/reconnect to the nightly resilience script if the
   consumer's reconnect behavior is in scope.
3. Agree a mutation-score threshold and denominator; wire `--fail-under`
   only after a stable CI baseline. Keep per-mutant timeouts visible.
4. Refactor `ash-consumer.py` behind a launcher/package import so the main
   consumer module can be mutated too.
4. Add a UI accessibility job only when a frontend exists.
5. Add an ingress/proxy if 502/504 coverage is required.
