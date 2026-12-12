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
  `< 200 ms`, p95 `< 500 ms` per endpoint. The first 2–3 main runs run with
  `K6_ENFORCE=false`; flip `K6_ENFORCE=true` in `ci.yml` once three
  consecutive main runs show p95 below the gate with margin. Do not call
  the latency gates enforced while `K6_ENFORCE=false`.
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

The 24-hour aggregate endpoints are the likely bottleneck, not the events
list: `/api/v1/hosts` (`COUNT(DISTINCT session_id)`), `/api/v1/stats/timeline`
and `/api/v1/stats/top-commands` group 500k rows. The k6 events request has no
`command` filter, so the `ILIKE` path is not exercised by this load test. With
500k rows the `avg < 200 ms` latency target may fail on a 2-core GitHub runner
even after the seed correlates `session_id` with the 20k seeded sessions. If it
fails, do not silently relax the threshold: capture the measured p50/p95, add
the missing time/aggregate index or rewrite the query, and re-baseline. The
gate is intentionally strict because it is the requested SLO; the first 2–3
main runs are the calibration window and run with `K6_ENFORCE=false`. A
30-day seed plus `idx_cmd_logs_log_timestamp` is the minimum schema support
for the 24-hour queries; materialized rollups are a separate product change.

### Calibration baseline (run 42503052348)

First report-only main/manual run: commit `4f64d67`, 20 VUs, 60 s, 500k
rows spread over 30 days, `idx_cmd_logs_log_timestamp` present. All
endpoints returned HTTP 200; `checks` = 1.0 and `endpoint_failed` = 0 for
every endpoint. Latency, however, is above the target:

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
query plan matters. Do not flip `K6_ENFORCE=true` until the API has a
connection pool and/or the 24-hour aggregates are pre-computed, then rerun
and record three consecutive baselines. Track this in issue #69.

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
- **CI:** `.github/workflows/nightly.yml` at 03:00 UTC plus manual dispatch.
  The k6 load test is **not** in this nightly workflow; it remains in
  `ci.yml` on main push/manual. GitHub only registers a scheduled workflow
  after it exists on the default branch, so the first nightly run is only
  possible after `nightly.yml` lands on `main`.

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
- **Verified blocker:** mutmut 3.8.1 exits 1 before generating a single
  mutant on this repo:
  `Stopping early, because tests recorded trampoline hits but none match any
  mutant key.` `tests/conftest.py` injects the absolute `src/consumer` path
  into `sys.path`, so tests import `ash_alerting` and siblings as flat
  top-level modules; the main module is `ash-consumer.py`, a dashed filename
  loaded through an importlib shim. mutmut derives mutant keys from
  package-style dotted paths (`consumer.api_server`), so the recorded and
  expected keys can never match. This is structural, not a Python 3.12
  syntax issue; pinning a different mutmut version does not fix it.
- **Current gate:** the mutation job is `workflow_dispatch` only until the
  package-import refactor lands. Do not re-add `continue-on-error`; that
  restores the silent lie. The durable fix is its own PR: rename
  `ash-consumer.py` to `ash_consumer.py` behind a thin launcher, switch
  internal imports to package-qualified form, and stop the conftest
  `sys.path` injection.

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
3. Add a mutation-score threshold only after the package-import refactor
   makes `mutmut run` evaluate mutants; until then there are no baselines.
4. Add a UI accessibility job only when a frontend exists.
5. Add an ingress/proxy if 502/504 coverage is required.
