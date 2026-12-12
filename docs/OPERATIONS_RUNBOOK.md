---
title: ASH Monitoring System Operations Runbook
severity: P0-P3
owner_role: owner
alert_names:
  - AshConsumerNotReady
  - AshConsumerDatabaseUnavailable
  - AshConsumerFlushStalled
  - AshConsumerFlushFailures
  - AshApiDatabaseUnavailable
  - AshApiErrorRate
  - AshApiHighLatency
  - AshTargetDown
  - AshCollectorTelemetryExportFailures
  - AshCollectorRefusedTelemetry
  - AshCollectorQueueNearFull
  - AshAlertmanagerDeliveryFailures
last_reviewed: 2026-12-12
next_review: 2027-06-10
related_issues: [8, 34, 37, 38, 39, 40, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 59]
---

# ASH Monitoring System Operations Runbook

Incident response procedures, alert playbooks, severity/escalation policy, and recovery guidance for the ASH Monitoring System (`ash-agent`, Kafka, `ash-consumer`, PostgreSQL, `ash-api`, and the optional Docker Compose monitoring stack).

> **Safety rules for every responder**
> - **Never print secrets or raw command audit payloads** into tickets, terminals shared over screenshare, or incident channels: never echo `ASH_DATABASE_URL`, `ASH_JWT_SECRET`, `ASH_ADMIN_PASS`, `ASH_METRICS_TOKEN`, `ASH_ALERTMANAGER_WEBHOOK_URL`, `/etc/ash/api.env`, `/etc/alertmanager/alertmanager.yml`, or raw `events.jsonl` command arguments.
> - **Prefer read-only inspection first.** Commands that modify files, rotate credentials, truncate queues, alter PostgreSQL rows, or restart services are explicitly labeled **`[DESTRUCTIVE]`** or **`[STATE-CHANGING]`** below.
> - **Never use `copytruncate` or in-place edits on `events.jsonl` or `ASH_HASH_FILE`**; truncating or rewriting breaks the SHA-256 hash chain.

---

## 1. Severity, On-Call & Escalation Model

### 1.1 Severity Classification (`P0`–`P3`)

| Severity | Definition | Acknowledge Target | Status Update Cadence | Examples |
| --- | --- | --- | --- | --- |
| `P0` | Confirmed audit-data loss, active compromise / credential leak, or complete loss of monitoring & alerting visibility | <= 5 minutes | Every 15 minutes | Compromised `ASH_JWT_SECRET` or `ASH_ADMIN_PASS`, verified hash-chain tamper failure, corrupted/lost unbacked PostgreSQL audit data, total pipeline outage with overflowing/dropped spools |
| `P1` | Audit ingestion or query API unavailable or stalling (`ash_consumer_ready == 0`, DB unavailable, Alertmanager failing critical pages) | <= 15 minutes | Every 30 minutes | `AshConsumerNotReady`, `AshConsumerDatabaseUnavailable`, `AshConsumerFlushStalled`, `AshApiDatabaseUnavailable`, `AshTargetDown`, `AshAlertmanagerDeliveryFailures` |
| `P2` | Service degraded, non-fatal error budget burn, reduced redundancy, or telemetry-only exporter disruption | <= 4 hours | Every 4 hours / business shift | `AshConsumerFlushFailures` (recovering), `AshApiErrorRate`, `AshApiHighLatency`, `AshCollectorTelemetryExportFailures`, `AshCollectorRefusedTelemetry`, `AshCollectorQueueNearFull`, single-host watcher loss |
| `P3` | Cosmetic issue, planned maintenance, backlog cleanup with zero data-loss risk, or documentation follow-up | Next business day | Daily | Scheduled retention dry-runs, routine secret rotation in maintenance window, non-critical config drift |

### 1.2 Role-Based Escalation Tiers

Runbooks intentionally reference **roles**, not named individuals:

| Tier (`owner_role`) | Responsibility | When Engaged |
| --- | --- | --- |
| `primary` | First responder receiving Alertmanager webhook / page; executes containment, diagnosis, and documented recovery steps | Immediate on all `P0`–`P2` alerts |
| `secondary` | Backup responder; takes over or assists if `primary` misses SLA or needs parallel host/DB triage | Automatically after 15 min unacknowledged (`P0`/`P1`) or on `primary` request |
| `owner` | System/repository maintainer owning ASH agent, consumer, API, PostgreSQL schema, and Alertmanager configuration | Immediately for `P0`; after 30 min unresolved `P1`; required approval for schema rollback, DLQ discards, or security key rotation |
| `management` | Incident commander / compliance & leadership stakeholder notification | Immediately for `P0` data loss or security breach; after 2 hours unresolved `P1` |

### 1.3 Communication, Silences & Maintenance Windows

- **Channels (provider-neutral):**
  - **Paging / webhook sink:** configured via `ASH_ALERTMANAGER_WEBHOOK_URL` rendered by `scripts/monitoring-init.sh` (`deployments/monitoring/alertmanager/alertmanager.yml.tmpl`). Note: `severity="critical"` inhibits matching `severity="warning"` alerts for the same `[alertname, cluster, component]`.
  - **Incident channel & ticket:** open an incident record on `P0`/`P1` with severity, start UTC timestamp, affected component, and responder role. Never paste credentials, full webhook URLs, JWTs, or user command histories into the thread.
- **Maintenance windows & silences:**
  - Create a time-bounded Alertmanager silence (never disable Alertmanager or delete rules) naming the change ticket and expiry (`<= 4h`). Verify the silence expires or is removed when maintenance finishes.
  - Before restarting `postgresql` or `kafka`, expect `AshConsumerNotReady` / `AshApiDatabaseUnavailable` to evaluate after `for: 2m`.

### 1.4 Operational SLO Targets (Target Definitions)

| Signal | Target | Measuring Query / Metric | Notes |
| --- | --- | --- | --- |
| Ingestion freshness | Consumer flushes durably within 5 minutes | `time() - ash_consumer_last_flush_success_timestamp_seconds < 300` | Covered by `AshConsumerFlushStalled` |
| API availability (DB-backed) | PostgreSQL reachable and API error rate < 5% | `ash_api_database_available == 1` and 5xx ratio <= `0.05` | Covered by `AshApiDatabaseUnavailable` and `AshApiErrorRate` |
| API p95 latency | p95 request duration <= 1.0 s (and <= 500 ms under 50-conn load smoke target) | `histogram_quantile(0.95, sum by (le) (rate(ash_api_request_duration_seconds_bucket[5m])))` | Covered by `AshApiHighLatency` and `tests/performance/load_api.py` |
| Alert delivery | Zero sustained Alertmanager delivery failures | `increase(alertmanager_notifications_failed_total[5m]) == 0` | Covered by `AshAlertmanagerDeliveryFailures` |
| Archive / backup readiness | Daily retention completes without unarchived deletion or checksum errors | Consumer retention logs + archive manifest check (once #50/#51 land) | Automated retention/backup metrics remain follow-ups (#50, #51) |

### 1.5 Review Cadence & Planned Drill Schedule

- **Runbook review policy:** Review at least every **180 days** (tracked by `last_reviewed` / `next_review` in front matter) and after every `P0` or `P1` incident.
- **Planned drill cadence (NOT yet executed — follow-up under #51, #52, #57):**
  - Quarterly PostgreSQL & archive restore drill into an isolated scratch DB
  - Per-release upgrade & rollback drill
  - Semi-annual certificate, JWT, and webhook secret rotation tabletop
  - Annual (or per-major-release) chaos/game-day exercise

When drills are executed, record structured evidence without secrets or raw command output using these fields:
`drill_id`, `scenario`, `started_at`, `ended_at`, `observed_rto_minutes`, `observed_rpo_minutes`, `result` (`pass|fail|partial`), `follow_up_issues`, `participants`.

---

## 2. Postmortem Template

Complete after every `P0`, `P1`, or data-loss `P2` incident within 48 hours of resolution (never include secrets, webhook URLs, JWTs, DB passwords, or unredacted shell commands):

```markdown
# Incident Postmortem: <Short Title>

- **Incident ID / Issue:** #<number>
- **Severity:** P0 | P1 | P2
- **Date (UTC):** YYYY-MM-DD
- **Duration:** <start UTC> – <end UTC> (<total minutes>)
- **Observed RPO / RTO:** <e.g. 0 events lost / 18 min recovery>
- **Roles Involved:** primary=<role>, secondary=<role>, owner=<role>
- **Runbook Used:** `docs/OPERATIONS_RUNBOOK.md#<anchor>`

## Executive Summary
<2-3 sentences describing user/audit impact and resolution.>

## Timeline (UTC)
- HH:MM — Alert fired / symptom detected (`<alert_name>`)
- HH:MM — Responder acknowledged (`primary`)
- HH:MM — Containment applied
- HH:MM — Root cause isolated and remediation started
- HH:MM — Verification checks passed; incident closed

## Root Cause & Contributing Factors
<Technical chain of events. Separate proximate trigger from systemic gaps.>

## Detection & Response Evaluation
- **What worked:** <signals, dashboards, runbook steps that helped>
- **What did not work:** <missing metrics, false alerts, unclear procedures>

## Action Items
| Action | Type | Issue | Owner Role | Target Date | Status |
| --- | --- | --- | --- | --- | --- |
| <Preventive / detective / runbook update> | Prevent / Detect / Mitigate | #<id> | `owner` | YYYY-MM-DD | Open |

## Runbook Verification
- [ ] Runbook section reviewed and updated (`last_reviewed` bumped if changed)
```

---

## 3. Alert Runbooks (Prometheus `deployments/monitoring/prometheus/rules.yml`)

Every rule in `deployments/monitoring/prometheus/rules.yml` maps `1:1` to a heading anchor below.

---

### AshConsumerNotReady

- **Symptom & Alert Name:** `AshConsumerNotReady` (`severity: critical`, `component: consumer`). Fires when `ash_consumer_ready == 0` for `2m`. Consumer `/health/ready` is returning `503`.
- **Impact & Severity:** **`P1`** (escalates to **`P0`** if Kafka retention or agent spool caps risk overwriting buffered events). New audit events are either stuck uncommitted in Kafka or queued in `batch_buffer` inside the consumer.
- **Confirmation (Queries, Dashboards, Logs):**
  - **Grafana:** `ASH Overview` dashboard (Consumer Readiness & Flush Health panels).
  - **PromQL:**
    ```promql
    ash_consumer_ready
    ash_consumer_database_available
    ash_consumer_batch_buffer_size
    time() - ash_consumer_last_flush_success_timestamp_seconds
    ```
  - **Health / Logs (read-only):**
    ```bash
    # Compose deployment:
    docker compose -f deployments/docker/docker-compose.yml exec -T ash-consumer \
      python3 -c "import urllib.request; print(urllib.request.urlopen('http://localhost:9090/health/ready').read().decode())"
    docker compose -f deployments/docker/docker-compose.yml logs --tail=50 ash-consumer \
      | jq -c '{timestamp,severity,message,error_type,batch_size}'

    # Native systemd deployment:
    curl -sS -w '\nHTTP %{http_code}\n' http://127.0.0.1:9090/health/ready
    journalctl -u ash-consumer -n 50 --no-pager | jq -c '{timestamp,severity,message,error_type}'
    ```
- **Immediate Containment:**
  - Do **NOT** delete Kafka topics, reset consumer offsets, or `kill -9` the consumer process while it holds `batch_buffer` (Compose waits `stop_grace_period: 60s` for shutdown flush).
  - Verify consumer is still alive via `/health/live` before restarting anything.
- **Diagnosis Tree:**
  1. Check `/health/ready` JSON (`checks.database` and `checks.flush`):
     - If `checks.database != "connected"` or `ash_consumer_database_available == 0` -> jump to [`#ashconsumerdatabaseunavailable`](#ashconsumerdatabaseunavailable).
     - If DB is connected but `checks.flush != "ok"` -> check `journalctl`/`docker logs` for `error_type` (`OSError`/`PermissionError` on `archive`/`events` JSONL or `DeadLetterWriteError` on `dead_letter.jsonl`, see [DLQ Growth or Unwritable DLQ](#dlq-growth-or-unwritable-dlq) and [Disk Full](#disk-full-varlogash-vararchiveash-varspoolash-docker-volumes)).
  2. Check `ash_consumer_kafka_assigned_partitions`: if `0`, see [Kafka / ZooKeeper Loss & Consumer Rebalance](#kafka--zookeeper-loss--consumer-rebalance).
- **Recovery & Rollback:**
  - Restore the failing downstream dependency (PostgreSQL reachability, writable `/var/log/ash`, or Kafka broker) rather than cycling the consumer repeatedly.
  - Once healthy, `/health/ready` returns HTTP `200` on the next successful flush or recovery cycle. Only if the consumer process is deadlocked after DB & disk recovery:
    ```bash
    # [STATE-CHANGING] Graceful stop first (allows up to 60s shutdown flush):
    sudo systemctl restart ash-consumer
    # or in Compose:
    docker compose -f deployments/docker/docker-compose.yml restart ash-consumer
    ```
- **Verification & Closure Criteria:**
  - `curl -fsS http://127.0.0.1:9090/health/ready` (or container equivalent) returns HTTP `200` with `"status":"ready"`.
  - `ash_consumer_ready == 1` and `ash_consumer_batch_buffer_size` drains to baseline (`<= batch_size`).
  - `ash_consumer_last_flush_success_timestamp_seconds` advances within one `batch_timeout` (`5s` default).
- **Escalation & Owner:** `primary` -> `secondary` after 15m -> `owner` after 30m.
- **Related Code, Tests, and Issues:** `src/consumer/ash-consumer.py` (`_is_ready`, `_refresh_readiness`, `health_readiness`), `tests/unit/python/test_consumer_unit.py`, `tests/degradation/python/test_consumer_degradation.py`, #34, #57.

---

### AshConsumerDatabaseUnavailable

- **Symptom & Alert Name:** `AshConsumerDatabaseUnavailable` (`severity: critical`, `component: consumer`). Fires when `ash_consumer_database_available == 0` for `2m`.
- **Impact & Severity:** **`P1`** (escalates to **`P0`** if consumer memory grows until OOM due to retained `batch_buffer`). Consumer retains batches in memory (`DatabaseWriteError`), halts writes to local archive JSONL, and does not commit Kafka offsets.
- **Confirmation (Queries, Dashboards, Logs):**
  - **Grafana:** `ASH Overview` -> Database Availability & Consumer Flush panels.
  - **PromQL:**
    ```promql
    ash_consumer_database_available
    ash_consumer_batch_buffer_size
    ash_api_database_available
    ```
  - **Logs / Health:** Check whether `AshApiDatabaseUnavailable` is also firing (indicates PostgreSQL server/network outage vs consumer-only credential/DSN mismatch). Inspect consumer logs filtering `error_type` (never print `ASH_DATABASE_URL`).
- **Immediate Containment:**
  - Do **NOT** set `ASH_DATABASE_ENABLED=false` as a shortcut to silence the alert—doing so switches the consumer to JSONL-only mode and leaves PostgreSQL / the API missing events.
  - Do **NOT** restart PostgreSQL blindly while investigating disk full (`ENOSPC`) or lock contention.
- **Diagnosis Tree:**
  1. Check PostgreSQL container/service status and disk space on PGDATA (`/var/lib/postgresql/data` or Docker volume `postgres_data`).
  2. Check active DB connections vs `max_connections` (the API holds at most `workers × ASH_DB_POOL_MAX` per instance; see `docs/OBSERVABILITY.md`).
  3. Verify consumer can resolve and reach Postgres host/port (`postgres:5432` in Compose or `localhost:5432` in systemd) and that schema/credentials match without echoing secrets.
  4. If DB connection succeeds for API (`ash_api_database_available == 1`) but consumer fails, inspect `ash-consumer` logs for permission errors, schema mismatch (#48), or rejected batch rows.
- **Recovery & Rollback:**
  - Fix PostgreSQL outage/disk/connection saturation first:
    ```bash
    # Read-only container/unit checks:
    docker compose -f deployments/docker/docker-compose.yml ps postgres
    systemctl status postgresql --no-pager
    ```
  - If connection exhaustion from API workers is blocking consumer writes, temporarily restart/reload `ash-api` workers (`[STATE-CHANGING]`) or tune PostgreSQL `max_connections` in a tracked config change.
  - Once PostgreSQL accepts writes, the consumer retries on its next flush timer / loop cycle (3 reconnect retries with exponential backoff `1s, 2s, 4s`) and flushes `batch_buffer`.
- **Verification & Closure Criteria:**
  - `ash_consumer_database_available == 1` and `ash_consumer_ready == 1`.
  - Consumer logs show flush completion (`ash_consumer_events_processed_total` increasing) and `ash_consumer_batch_buffer_size` returns to normal.
- **Escalation & Owner:** `primary` -> `secondary` after 15m -> `owner` after 30m.
- **Related Code, Tests, and Issues:** `src/consumer/ash-consumer.py` (`_setup_database`, `_write_database_batch`, `DatabaseWriteError`), `tests/degradation/python/test_consumer_degradation.py`, #40, #57.

---

### AshConsumerFlushStalled

- **Symptom & Alert Name:** `AshConsumerFlushStalled` (`severity: critical`, `component: consumer`). Fires when `(time() - ash_consumer_last_flush_success_timestamp_seconds > 300) and (ash_consumer_last_flush_success_timestamp_seconds > 0)` for `5m`.
- **Impact & Severity:** **`P1`**. No durable batch has completed for >10 minutes despite earlier traffic; ingested events are either blocked behind a failing flush, stalled in Kafka rebalance/poll, or buffering in memory.
- **Confirmation (Queries, Dashboards, Logs):**
  - **Grafana:** `ASH Overview` -> Last Flush Success Age & Consumer Buffer panels.
  - **PromQL:**
    ```promql
    time() - ash_consumer_last_flush_success_timestamp_seconds
    time() - ash_consumer_last_message_timestamp_seconds
    ash_consumer_batch_buffer_size
    increase(ash_consumer_flush_failures_total[15m])
    ```
- **Immediate Containment:**
  - Do **NOT** kill the consumer immediately if `ash_consumer_batch_buffer_size > 0`; inspect why flush is stalled first.
- **Diagnosis Tree:**
  1. **Zero incoming messages (`last_message_timestamp_seconds` is also stale and `batch_buffer_size == 0`):** Notice `AshConsumerFlushStalled` fires even on an **idle cluster** once the consumer has processed at least one message (`> 0`) and then receives zero traffic for >5–10 minutes! Confirm whether agents/Kafka stopped sending or the cluster is legitimately idle (`ssh`/test command on a monitored host or check `tests/integration` expectations).
  2. **`batch_buffer_size > 0` and `flush_failures_total` increasing:** Check [`#ashconsumerflushfailures`](#ashconsumerflushfailures) and [`#ashconsumerdatabaseunavailable`](#ashconsumerdatabaseunavailable).
  3. **`last_message_timestamp_seconds` stale while Kafka has unconsumed messages:** Check `ash_consumer_kafka_assigned_partitions` and Kafka broker health ([Kafka / ZooKeeper Loss & Consumer Rebalance](#kafka--zookeeper-loss--consumer-rebalance)).
- **Recovery & Rollback:**
  - If caused by DB outage or disk full, resolve DB/disk first.
  - If caused by an agent-side outage preventing any events from arriving (real silent fleet rather than intentional idle period), check [`Agent Watcher Death & Missing Host Coverage`](#agent-watcher-death--missing-host-coverage) and Kafka broker connectivity.
  - If the flush thread or Kafka consumer loop is wedged with live DB/Kafka: **`[STATE-CHANGING]`** perform a graceful `systemctl restart ash-consumer` / `docker compose ... restart ash-consumer`.
- **Verification & Closure Criteria:**
  - `ash_consumer_last_flush_success_timestamp_seconds` updates and `time() - ash_consumer_last_flush_success_timestamp_seconds < 300`.
  - Verify recent test/synthetic or live command event appears in `command_logs` (PostgreSQL count/timestamp query without dumping command text).
- **Escalation & Owner:** `primary` -> `owner` if consumer deadlock or silent fleet loss is confirmed.
- **Related Code, Tests, and Issues:** `src/consumer/ash-consumer.py` (`_flush_batch`, `_start_flush_timer`), `docs/OBSERVABILITY.md`, #57.

---

### AshConsumerFlushFailures

- **Symptom & Alert Name:** `AshConsumerFlushFailures` (`severity: warning`, `component: consumer`). Fires when `increase(ash_consumer_flush_failures_total[5m]) > 0` for `1m`.
- **Impact & Severity:** **`P2`** (escalates to **`P1`** if `AshConsumerFlushStalled` or `AshConsumerNotReady` also fires). At least one flush left events pending in memory and held Kafka offsets uncommitted.
- **Confirmation (Queries, Dashboards, Logs):**
  - **Grafana:** `ASH Overview` -> Flush Failures & Dead-Letter Rates.
  - **PromQL:**
    ```promql
    increase(ash_consumer_flush_failures_total[15m])
    increase(ash_consumer_events_failed_total[15m]) by (reason)
    ash_consumer_batch_buffer_size
    ```
  - **Logs:** Filter consumer JSON logs for `error_type` and `batch_size`.
- **Immediate Containment:**
  - Do **NOT** clear or truncate local `/var/log/ash/ash-history-*.jsonl` or `dead_letter.jsonl`.
- **Diagnosis Tree:**
  1. Look at `error_type` in consumer logs:
     - `DatabaseWriteError` / `OperationalError`: transient DB blip, connection limit, or bad row (`db_row_error`) exhausting individual DLQ fallback (`Could not DLQ database-rejected event`).
     - `OSError` / `PermissionError` on local JSONL write (`_write_file_batch`) or DLQ write (`_append_dead_letter_record`): check permissions (`ash:ash` ownership #49) and filesystem space/read-only remount.
- **Recovery & Rollback:**
  - For transient DB hiccups that self-healed (`ash_consumer_ready == 1`), confirm `batch_buffer_size` drained and no repeating `flush_failures_total` increases occur.
  - For persistent permission/disk failures on `/var/log/ash`, remediate ownership (`chown ash:ash` if safe) or free disk space (see [Disk Full](#disk-full-varlogash-vararchiveash-varspoolash-docker-volumes) / [DLQ Growth or Unwritable DLQ](#dlq-growth-or-unwritable-dlq)).
- **Verification & Closure Criteria:**
  - `rate(ash_consumer_flush_failures_total[5m]) == 0` for 10+ minutes and `ash_consumer_ready == 1`.
- **Escalation & Owner:** `primary` -> `secondary` if sustained >30m -> `owner`.
- **Related Code, Tests, and Issues:** `src/consumer/ash-consumer.py` (`_flush_batch`, `_write_database_batch`, `_write_file_batch`), #49, #57.

---

### AshApiDatabaseUnavailable

- **Symptom & Alert Name:** `AshApiDatabaseUnavailable` (`severity: critical`, `component: api`). Fires when `ash_api_database_available == 0` for `2m`. API `/health/ready` returns `503` (`{"status":"degraded"}`) and authenticated queries fail with JSON `503`/`500`.
- **Impact & Severity:** **`P1`**. Query API, session replay lookups, integrity verification endpoint, and alert queries are offline (consumer ingestion may also be down if DB itself failed).
- **Confirmation (Queries, Dashboards, Logs):**
  - **PromQL:**
    ```promql
    ash_api_database_available
    ash_consumer_database_available
    sum by (status) (rate(ash_api_requests_total[5m]))
    ```
  - **Health / Logs:**
    ```bash
    curl -sS -w '\nHTTP %{http_code}\n' http://127.0.0.1:8080/health/live
    curl -sS -w '\nHTTP %{http_code}\n' http://127.0.0.1:8080/health/ready
    ```
    Note: `_database_available()` runs only when `/health`, `/health/ready`, or a DB error updates `API_DATABASE_AVAILABLE` (and aggregates `max` across gunicorn workers). Check API stdout/journald logs for `"Database health check failed"` (`error_type` only).
- **Immediate Containment:**
  - Confirm `/health/live` returns `200` (if `200`, restarting API workers will not fix an underlying PostgreSQL outage).
  - Never log or print `ASH_DATABASE_URL` while debugging connection parameters.
- **Diagnosis Tree:**
  1. Check PostgreSQL service/container health and whether `AshConsumerDatabaseUnavailable` is also firing.
  2. Check active PostgreSQL connections (`max_connections` exhaustion if `workers × ASH_DB_POOL_MAX` × replicas plus the consumer is too high, or stale idle-in-transaction backends; the API rolls back every pooled connection on return).
  3. On native systemd (`deployments/systemd/ash-api.service`), confirm `/etc/ash/api.env` overrides the placeholder `ASH_DATABASE_URL`; never print its value. The placeholder is only for local development.
- **Recovery & Rollback:**
  - Recover PostgreSQL or clear connection-pool pressure (see [API 5xx, Connection Exhaustion & Pool Saturation](#api-5xx-connection-exhaustion--pool-saturation)).
  - Probe `GET /health/ready` once DB recovers so `_database_available()` refreshes `ash_api_database_available` back to `1`.
- **Verification & Closure Criteria:**
  - `GET /health/ready` returns HTTP `200` `{"status":"ready","checks":{"database":"connected"}}`.
  - `ash_api_database_available == 1` and `5xx` rate returns to `0`.
- **Escalation & Owner:** `primary` -> `secondary` after 15m -> `owner` after 30m.
- **Related Code, Tests, and Issues:** `src/consumer/api_server.py` (`_database_available`, `health_ready`, `database_unavailable`), `tests/degradation/python/test_api_degradation.py`, #40, #57.

---

### AshApiErrorRate

- **Symptom & Alert Name:** `AshApiErrorRate` (`severity: warning`, `component: api`). Fires when 5xx ratio across `ash_api_requests_total` exceeds `5%` for `5m` with non-zero traffic.
- **Impact & Severity:** **`P2`** (escalates to **`P1`** if 5xx ratio exceeds 50% or DB is unreachable). Clients/analysts receive failed queries; note Alertmanager inhibits this warning if a critical alert for `[alertname, cluster, component]` shares scope, though `AshApiDatabaseUnavailable` has a distinct `alertname`.
- **Confirmation (Queries, Dashboards, Logs):**
  - **Grafana:** `ASH Overview` -> API Request Rate & Status Breakdown.
  - **PromQL:**
    ```promql
    sum by (route, status) (rate(ash_api_requests_total{status=~"5.."}[5m]))
    ash_api_inflight_requests
    ```
  - **Logs:** Inspect JSON access logs for `"status_code":5xx` and correlate `request_id` / `trace_id` to exception logs (API access logs omit query strings and headers by design).
- **Immediate Containment:**
  - Identify whether 5xx errors cluster on a single `route` (e.g., `/api/v1/integrity/verify` timing out or hitting large host scans) vs all DB routes.
- **Diagnosis Tree:**
  1. `status="503"` -> DB connectivity / `OperationalError` -> check [`#ashapidatabaseunavailable`](#ashapidatabaseunavailable).
  2. `status="500"` -> check non-connectivity `psycopg2.Error` (missing column/migration after upgrade #48, query syntax/schema drift, or unhandled Python exception).
  3. Check gunicorn worker exits / OOM kills in `dmesg`/Docker events or systemd `journalctl -u ash-api`.
- **Recovery & Rollback:**
  - If triggered immediately after an upgrade/deploy, prepare rollback per [Upgrade Failure & Schema/Service Rollback](#upgrade-failure--schemaservice-rollback).
  - If caused by heavy/slow queries saturating workers, mitigate abusive client load at the reverse proxy and review slow queries in PostgreSQL.
- **Verification & Closure Criteria:**
  - `5xx` rate falls below `0.01` for 10 minutes and `/health/ready` returns `200`.
- **Escalation & Owner:** `primary` -> `owner` if caused by a code regression or missing schema migration.
- **Related Code, Tests, and Issues:** `src/consumer/api_server.py`, `tests/contract/test_api_contract.py`, `tests/degradation/python/test_api_degradation.py`, #48, #57, #71.

---

### AshApiHighLatency

- **Symptom & Alert Name:** `AshApiHighLatency` (`severity: warning`, `component: api`). Fires when `histogram_quantile(0.95, sum by (le) (rate(ash_api_request_duration_seconds_bucket[5m]))) > 1` for `10m`.
- **Impact & Severity:** **`P2`**. API responses exceed 1s p95, risking gunicorn worker saturation (4 sync workers, `--timeout 120` in `deployments/systemd/ash-api.service`) and cascading 5xx timeouts.
- **Confirmation (Queries, Dashboards, Logs):**
  - **Grafana:** `ASH Overview` -> API p95 Latency & In-Flight Requests; `ASH Traces & Logs` (when tracing is enabled) to inspect slow `ash.api.request` spans.
  - **PromQL:**
    ```promql
    histogram_quantile(0.95, sum by (le, route) (rate(ash_api_request_duration_seconds_bucket[5m])))
    ash_api_inflight_requests
    histogram_quantile(0.95, sum by (le) (rate(ash_consumer_db_write_seconds_bucket[5m])))
    ```
- **Immediate Containment:**
  - Do **NOT** bump gunicorn worker count blindly before checking PostgreSQL `max_connections` — each worker keeps up to `ASH_DB_POOL_MAX` pooled connections, so the ceiling grows with `workers × ASH_DB_POOL_MAX`.
- **Diagnosis Tree:**
  1. Check `route` breakdown: `/api/v1/events`, `/api/v1/integrity/verify` (loads full per-host `SELECT ... ORDER BY id`), or `/api/v1/stats/timeline` on large multi-million-row tables without time filters.
  2. Check PostgreSQL locks/bloat/missing indexes or concurrent `VACUUM ANALYZE` / retention deletes blocking queries.
  3. Check host CPU/disk I/O saturation.
- **Recovery & Rollback:**
  - Throttle or add tighter time bounds to runaway analytics/integrity queries at the client/proxy layer.
  - Ensure PostgreSQL indexes (`idx_cmd_logs_log_timestamp`, `idx_cmd_logs_hostname_time`, etc. in `_create_tables`) exist and statistics are current (`ANALYZE` — read/metadata update, low lock).
- **Verification & Closure Criteria:**
  - p95 latency stays below `1.0s` (and < `0.5s` under normal load) for 15 minutes; `ash_api_inflight_requests` returns below worker count (`4`).
- **Escalation & Owner:** `primary` -> `owner` (tracked architectural bottleneck: per-request DB connection overhead #40 and capacity limits #56).
- **Related Code, Tests, and Issues:** `src/consumer/api_server.py`, `src/consumer/gunicorn.conf.py`, `tests/performance/load_api.py`, #40, #56, #57.

---

### AshTargetDown

- **Symptom & Alert Name:** `AshTargetDown` (`severity: critical`, `component: monitoring`). Fires when `up{job=~"prometheus|otel-collector|tempo|loki|alertmanager|grafana|ash-consumer|ash-api"} == 0` for `2m`.
- **Impact & Severity:** **`P1`** (if `ash-consumer` or `ash-api` is down -> core service outage; **`P2`** if only an optional telemetry container like `grafana` or `tempo` stopped, though observability coverage is blind for that component).
- **Confirmation (Queries, Dashboards, Logs):**
  - **PromQL:**
    ```promql
    up == 0
    ```
  - **Container / Service Status (read-only):**
    ```bash
    docker compose -f deployments/docker/docker-compose.yml --profile monitoring ps
    sudo systemctl status ash-consumer ash-api ash-monitoring --no-pager
    ```
  - **Important deployment note (#59):** If `ash-consumer` / `ash-api` are native systemd units (`127.0.0.1:9090`, `127.0.0.1:8080`), the Compose `prometheus` container **cannot scrape** `127.0.0.1` across container bridge networking (`ash-monitoring.service` explicitly documents this in its unit header and #59).
- **Immediate Containment:**
  - Verify whether the target process crashed vs. scrape config/token/network failure (`ash-api` `/metrics` returns `401` if `api_metrics_token` mismatches `ASH_METRICS_TOKEN` or `404` if `ASH_METRICS_ENABLED != true`, though HTTP 401/404 usually shows up as scrape error in Prometheus `/targets`).
- **Diagnosis Tree:**
  1. Check `job` label (`ash-consumer`, `ash-api`, `otel-collector`, `tempo`, `loki`, `alertmanager`, `grafana`, `prometheus`):
     - If container exited (`OOMKilled` / non-zero exit): inspect `docker compose logs --tail=50 <service>`.
     - If container is running and healthy: test internal scrape port and verify `/var/lib/ash-monitoring/runtime/api_metrics_token` matches `ASH_METRICS_TOKEN` (`diff` checksums only; **never print token contents**).
     - If running native systemd + Compose monitoring: confirm unsupported hybrid setup (#59).
- **Recovery & Rollback:**
  - Restart stopped service:
    ```bash
    # [STATE-CHANGING] Restart only the down service (do NOT run `docker compose down` blindly):
    docker compose -f deployments/docker/docker-compose.yml --profile monitoring up -d --no-deps <service>
    ```
  - If `api_metrics_token` drifted after rotating `ASH_METRICS_TOKEN`, re-run **`[STATE-CHANGING]`** `scripts/monitoring-init.sh --env-file deployments/docker/.env` and restart `prometheus` / `ash-api`.
- **Verification & Closure Criteria:**
  - `up{job="<job>"} == 1` in Prometheus and target health check returns `200`.
- **Escalation & Owner:** `primary` -> `secondary` after 15m -> `owner`.
- **Related Code, Tests, and Issues:** `deployments/monitoring/prometheus/prometheus.yml`, `deployments/docker/docker-compose.yml`, `deployments/systemd/ash-monitoring.service`, `scripts/monitoring-init.sh`, #59.

---

### AshCollectorTelemetryExportFailures

- **Symptom & Alert Name:** `AshCollectorTelemetryExportFailures` (`severity: warning`, `component: collector`). Fires when `otelcol_exporter_send_failed_log_records_total` or `otelcol_exporter_send_failed_spans_total` increases over `5m`.
- **Impact & Severity:** **`P2`**. Optional traces (`Tempo`) or centralized logs (`Loki`) are failing export; **audit event ingestion (`events.jsonl`, Kafka, PostgreSQL) is unaffected** because OTel export is best-effort and stdout remains authoritative.
- **Confirmation (Queries, Dashboards, Logs):**
  - **Grafana:** `ASH Overview` -> Collector Health panel; `ASH Traces & Logs`.
  - **PromQL:**
    ```promql
    increase(otelcol_exporter_send_failed_spans_total[15m])
    increase(otelcol_exporter_send_failed_log_records_total[15m])
    up{job=~"tempo|loki|otel-collector"}
    ```
  - **Logs:** `docker compose ... logs --tail=50 otel-collector tempo loki`.
- **Immediate Containment:**
  - Do **NOT** restart `ash-consumer` or `ash-api`—neither blocks on collector failures.
- **Diagnosis Tree:**
  1. Determine which exporter failed: `otlp/tempo` (`tempo:4317`) vs `otlphttp/loki` (`http://loki:3100/otlp`).
  2. Check `tempo` and `loki` container health, logs, and disk space under `/var/lib/ash-monitoring/{tempo,loki}` (`monitoring-init.sh` defaults).
  3. Check `deployments/monitoring/otel-collector/config.yml` vs `tempo.yml` / `loki.yml` after edits (`scripts/validate-monitoring.sh --skip-pull`).
- **Recovery & Rollback:**
  - Free monitoring volume disk space or restart unhealthy `tempo`/`loki`/`otel-collector` containers (`up -d --no-deps`).
- **Verification & Closure Criteria:**
  - Export failure counters stop increasing for 10m and traces/logs appear in Grafana Explore (`Tempo`/`Loki`).
- **Escalation & Owner:** `primary` -> `owner` if config/schema mismatch persists.
- **Related Code, Tests, and Issues:** `deployments/monitoring/otel-collector/config.yml`, `deployments/monitoring/tempo/tempo.yml`, `deployments/monitoring/loki/loki.yml`, `docs/OBSERVABILITY.md`.

---

### AshCollectorRefusedTelemetry

- **Symptom & Alert Name:** `AshCollectorRefusedTelemetry` (`severity: warning`, `component: collector`). Fires when `otelcol_receiver_refused_log_records_total` or `otelcol_receiver_refused_spans_total` increases over `5m`.
- **Impact & Severity:** **`P2`**. Collector `memory_limiter` (`limit_mib: 256`, `spike_limit_mib: 64`) or pipeline backpressure is dropping telemetry at the collector boundary. Audit data to Kafka/PostgreSQL/local files is unaffected.
- **Confirmation (Queries, Dashboards, Logs):**
  - **PromQL:**
    ```promql
    increase(otelcol_receiver_refused_spans_total[15m])
    increase(otelcol_receiver_refused_log_records_total[15m])
    otelcol_exporter_queue_size / otelcol_exporter_queue_capacity
    ```
- **Immediate Containment:**
  - Confirm consumer/API are healthy and not spamming infinite error/trace loops.
- **Diagnosis Tree:**
  1. Check downstream export stall ([`#ashcollectortelemetryexportfailures`](#ashcollectortelemetryexportfailures) / [`#ashcollectorqueuenearfull`](#ashcollectorqueuenearfull)).
  2. Check `ASH_TRACING_SAMPLE_RATIO` (`1.0` exports 100% of traces) or `ASH_LOG_LEVEL=DEBUG` flooding the 256 MiB collector `memory_limiter`.
- **Recovery & Rollback:**
  - Fix slow/down `tempo`/`loki` first.
  - **`[STATE-CHANGING]`** Reduce `ASH_TRACING_SAMPLE_RATIO` (e.g., `0.1` or `0.25`) or revert `ASH_LOG_LEVEL` from `DEBUG` to `INFO` on consumer/API during heavy bursts, or raise collector `memory_limiter` + container memory together in `deployments/monitoring/otel-collector/config.yml` (#56).
- **Verification & Closure Criteria:**
  - Refused log/span counters remain flat for 10+ minutes and collector memory stabilizes below `limit_mib`.
- **Escalation & Owner:** `primary` -> `owner` (capacity envelope tracked in #56).
- **Related Code, Tests, and Issues:** `deployments/monitoring/otel-collector/config.yml`, `docs/OBSERVABILITY.md`, #56, #57.

---

### AshCollectorQueueNearFull

- **Symptom & Alert Name:** `AshCollectorQueueNearFull` (`severity: warning`, `component: collector`). Fires when `otelcol_exporter_queue_size / otelcol_exporter_queue_capacity > 0.8` for `5m`.
- **Impact & Severity:** **`P2`**. Imminent risk of `AshCollectorRefusedTelemetry` / dropped spans or logs if downstream Tempo/Loki ingestion does not catch up.
- **Confirmation (Queries, Dashboards, Logs):**
  - **PromQL:**
    ```promql
    otelcol_exporter_queue_size / otelcol_exporter_queue_capacity
    rate(otelcol_exporter_send_failed_spans_total[5m])
    rate(otelcol_exporter_send_failed_log_records_total[5m])
    ```
- **Immediate Containment:**
  - Check Tempo/Loki disk space (`/var/lib/ash-monitoring/`) and CPU/IOPS immediately before the queue hits 100%.
- **Diagnosis Tree:**
  1. Slow/down `tempo` or `loki` causing exporter retries to back up the collector queue.
  2. Sudden telemetry spike (e.g. `ASH_LOG_LEVEL=DEBUG` or flood of API requests with `ASH_TRACING_SAMPLE_RATIO=1.0`).
- **Recovery & Rollback:**
  - Recover `tempo`/`loki` bottleneck or lower `ASH_TRACING_SAMPLE_RATIO` (`[STATE-CHANGING]`).
- **Verification & Closure Criteria:**
  - `otelcol_exporter_queue_size / otelcol_exporter_queue_capacity < 0.5` continuously for 10m.
- **Escalation & Owner:** `primary` -> `owner`.
- **Related Code, Tests, and Issues:** `deployments/monitoring/otel-collector/config.yml`, `docs/OBSERVABILITY.md`, #56, #57.

---

### AshAlertmanagerDeliveryFailures

- **Symptom & Alert Name:** `AshAlertmanagerDeliveryFailures` (`severity: critical`, `component: alertmanager`). Fires when `increase(alertmanager_notifications_failed_total[5m]) > 0` for `5m`.
- **Impact & Severity:** **`P1`** (escalates to **`P0`** if simultaneous critical outages are occurring unpaged). Operators will not receive webhook notifications for active alerts.
- **Confirmation (Queries, Dashboards, Logs):**
  - **PromQL:**
    ```promql
    rate(alertmanager_notifications_failed_total[5m])
    alertmanager_alerts{state="active"}
    ```
  - **Logs / Health (secret-safe):**
    ```bash
    # Never print /var/lib/ash-monitoring/runtime/alertmanager.yml or ASH_ALERTMANAGER_WEBHOOK_URL!
    docker compose -f deployments/docker/docker-compose.yml --profile monitoring logs --tail=50 alertmanager \
      | grep -iE 'error|notify|status|code'
    curl -fsS http://127.0.0.1:9093/-/ready
    ```
- **Immediate Containment:**
  - Inspect Prometheus UI (`http://127.0.0.1:9091/alerts`) directly while webhook delivery is broken so no firing critical alert is missed.
  - **NEVER** print `/var/lib/ash-monitoring/runtime/alertmanager.yml` or `ASH_ALERTMANAGER_WEBHOOK_URL` to stdout/logs (contains webhook credential).
- **Diagnosis Tree:**
  1. Check Alertmanager logs for HTTP `4xx`/`5xx`, TLS error, DNS failure, or timeout reaching the webhook receiver host.
  2. Confirm whether the webhook token/URL was rotated at the receiver without re-rendering Alertmanager config.
  3. Confirm egress firewall / network policy on the Docker host allows outbound HTTPS from the `alertmanager` container.
- **Recovery & Rollback:**
  - Restore receiver endpoint availability or network egress.
  - If webhook URL/secret changed, update `ASH_ALERTMANAGER_WEBHOOK_URL` in `.env` (or `/etc/ash/monitoring.env`) and re-render **`[STATE-CHANGING]`**:
    ```bash
    sudo ./scripts/monitoring-init.sh --env-file deployments/docker/.env
    docker compose -f deployments/docker/docker-compose.yml --env-file deployments/docker/.env \
      --profile monitoring restart alertmanager
    ```
- **Verification & Closure Criteria:**
  - `increase(alertmanager_notifications_failed_total[5m]) == 0` for 10m and a non-sensitive test/resolved notification arrives at the webhook receiver.
- **Escalation & Owner:** `primary` -> `secondary` after 15m -> `owner` / `management` if paging remains dark during active `P0`/`P1`.
- **Related Code, Tests, and Issues:** `deployments/monitoring/alertmanager/alertmanager.yml.tmpl`, `scripts/monitoring-init.sh`, `docs/OBSERVABILITY.md`, #34, #55, #57.

---

## 4. Top Failure Mode Runbooks (#57 Coverage)

Detailed responder runbooks for all data-loss and infrastructure failure scenarios, including modes without dedicated Prometheus alerts today.

---

### Consumer Not Ready & Kafka Lag Growing

- **Symptom & Alert Name:** Alerts `AshConsumerNotReady` / `AshConsumerFlushStalled`; `ash_consumer_kafka_lag` climbs or stays high; records pile up in Kafka topic `ash-logs`.
  > **Metric caveat (`docs/OBSERVABILITY.md`):** `ash_consumer_kafka_lag` is `kafka-python`'s `records-lag-max` estimate from the **last fetched position**, not true committed-offset lag. During a PostgreSQL stall, `ash_consumer_kafka_lag` can look low while uncommitted events sit in `batch_buffer`. Always check `ash_consumer_last_flush_success_timestamp_seconds` and `ash_consumer_batch_buffer_size` alongside lag.
- **Impact & Severity:** **`P1`** (or **`P0`** if Kafka broker `log.retention.*` approaches eviction of uncommitted offsets). Events are delayed from reaching PostgreSQL and `/var/log/ash/ash-history-*.jsonl`.
- **Confirmation:**
  - Check `ash_consumer_kafka_lag`, `ash_consumer_kafka_assigned_partitions`, `ash_consumer_batch_buffer_size`, `ash_consumer_database_available`, and `kafka-consumer-groups.sh --describe --group ash-consumer-group`.
- **Immediate Containment:**
  - Do **NOT** delete the consumer group or run `--reset-offsets --to-latest` (permanent audit event loss).
  - Verify Kafka topic retention window (`retention.ms` / `retention.bytes`) provides headroom while debugging.
- **Diagnosis Tree:**
  1. `ash_consumer_database_available == 0` -> consumer is intentionally holding offsets uncommitted (`#ashconsumerdatabaseunavailable`).
  2. `ash_consumer_kafka_assigned_partitions == 0` -> broker unreachable, wrong `KAFKA_TOPIC`/`ASH_KAFKA_GROUP_ID`, or consumer stuck in rebalance loop.
  3. High throughput exceeding single-consumer DB batch flush throughput (`batch_size=100`, `batch_timeout=5.0` -> check `rate(ash_consumer_db_write_seconds_sum[5m])` and partition count).
- **Recovery & Rollback:**
  - Fix DB slowness/outage or Kafka broker health first.
  - Scale partitions/consumer replicas only if throughput saturates CPU/flush latency (keeping partition count >= replica count; note cross-host ordering caveats in #37 and single-host `ash_history` file sharing caveat).
- **Verification & Closure Criteria:**
  - `kafka-consumer-groups.sh --describe` shows `LAG` trending to `0`, `ash_consumer_ready == 1`, and `ash_consumer_last_flush_success_timestamp_seconds` advancing.
- **Escalation & Owner:** `primary` -> `secondary` (15m) -> `owner` (30m).
- **Related Code, Tests, and Issues:** `src/consumer/ash-consumer.py` (`_update_lag`, `_setup_kafka_consumer`, `run`), `tests/degradation/python/test_consumer_degradation.py`, #37, #56, #57.

---

### PostgreSQL Down, Slow & Consumer Batch Memory Growth

- **Symptom & Alert Name:** Alerts `AshConsumerDatabaseUnavailable` / `AshApiDatabaseUnavailable` / `AshConsumerFlushStalled`. Consumer logs `DatabaseWriteError`; `ash_consumer_batch_buffer_size` grows continuously in memory because `_flush_batch()` prepends failed batches back to `batch_buffer` and holds Kafka offsets uncommitted (`docs/ERROR_HANDLING_AUDIT.md` row 20).
- **Impact & Severity:** **`P1`**, escalating to **`P0`** if unbounded `batch_buffer` growth causes consumer OOM kill (`oom-kill` forces restart/rebalance and spikes recovery time, and a local outage risks agent/Kafka retention expiry).
- **Confirmation:**
  - Check `ash_consumer_batch_buffer_size`, container/process RSS (`docker stats --no-stream` or `systemctl status ash-consumer`), and PostgreSQL status/locks (`pg_stat_activity`).
- **Immediate Containment:**
  - Do **NOT** `SIGKILL` (`kill -9`) `ash-consumer` while `batch_buffer` is large unless memory exhaustion threatens host stability; note uncommitted Kafka offsets preserve durability in Kafka as long as broker retention holds.
  - Pause non-essential bulk API scans if DB CPU/locks are saturated.
- **Diagnosis Tree:**
  1. Postgres service down / unreachable / PGDATA disk full.
  2. Lock contention (`VACUUM`, long analytics `SELECT`, `CREATE INDEX` during upgrade) or connection exhaustion (#40).
  3. Slow disk IOPS causing `_write_database_batch` to exceed `batch_timeout`.
- **Recovery & Rollback:**
  - Restore PostgreSQL connectivity, free disk space on PGDATA, or terminate blocking non-consumer queries (`pg_terminate_backend` only on confirmed runaway read/admin query — **`[DESTRUCTIVE]`**).
  - Once PostgreSQL recovers, monitor `ash_consumer_batch_buffer_size` draining without OOM.
- **Verification & Closure Criteria:**
  - `ash_consumer_database_available == 1`, `ash_api_database_available == 1`, `batch_buffer_size` drains to `<= 100`, consumer RSS stabilizes.
- **Escalation & Owner:** `primary` -> `owner` (`P0` escalation if OOM kill occurs or Kafka retention window < 2h remaining).
- **Related Code, Tests, and Issues:** `src/consumer/ash-consumer.py` (`_write_database_batch`, `_flush_batch`), `docs/ERROR_HANDLING_AUDIT.md`, #40, #56, #57.

---

### DLQ Growth or Unwritable DLQ

- **Symptom & Alert Name:** Rising `ash_consumer_events_dead_lettered_total{reason}` (visible on `ASH Overview`), or consumer logs `PermissionError`/`OSError` writing `/var/log/ash/dead_letter.jsonl` (`self.dlq_path`), or `AshConsumerFlushFailures` when `db_row_error` fails DLQ write (`_write_database_rows_individually` raises `DatabaseWriteError` only on DB-rejected row DLQ failure; decode/validation DLQ failures log and return `False` — `docs/ERROR_HANDLING_AUDIT.md` row 18, #49).
  > **Known data-loss hazard (#49 & `ERROR_HANDLING_AUDIT.md` row 18):** Under default `install.sh` permissions (`/var/log/ash` created `0750 root:ash`, while `ash-consumer.service` runs as `ash:ash`), `/var/log/ash` is **not writable by `ash`**, so DLQ and `alerts.jsonl` appends fail and `_decode_message`/`_validate_event` can advance past unrecorded invalid events.
- **Impact & Severity:** **`P1`** (silent audit/forensic loss when DLQ is unwritable; **`P2`** when DLQ is writable and capturing isolated invalid events).
- **Confirmation:**
  ```bash
  # Check directory permissions and DLQ growth (read-only metadata; do NOT print raw_text payloads containing potential unredacted fields):
  ls -ld /var/log/ash /var/log/ash/dead_letter.jsonl
  wc -l /var/log/ash/dead_letter.jsonl 2>/dev/null || true
  ```
  PromQL: `sum by (reason) (increase(ash_consumer_events_dead_lettered_total[15m]))`.
- **Immediate Containment:**
  - Do **NOT** delete `dead_letter.jsonl` before determining why events failed validation (`missing_field`, `invalid_uuid`, `invalid_timestamp`, `invalid_event_type`, `invalid_source`, `raw_too_long`, `db_row_error`).
- **Diagnosis Tree:**
  1. Check `reason` label on `ash_consumer_events_dead_lettered_total`:
     - `invalid_source` -> check if fish shell integration (#46) or unvalidated `inotify` events (#74) are emitting unsupported `source`/`event_type`.
     - `invalid_json` / `invalid_utf8` -> agent pipe truncation, unescaped binary output, or corrupted Kafka message.
     - `db_row_error` -> PostgreSQL schema mismatch or constraint failure after batch fallback.
  2. Check `/var/log/ash` permissions and free disk space (`ash:ash` must have write permission for consumer `consumer.log`, `dead_letter.jsonl`, `ash-history-*.jsonl`, `alerts.jsonl`, while respecting agent `ash-agent.sh` permission model #49).
- **Recovery & Rollback:**
  - **`[STATE-CHANGING]`** Fix writable consumer log directory permissions / volume mount (e.g., dedicated `ash`-owned directory or `install.sh` directory layout alignment per #49) and restart `ash-consumer`.
  - Fix the upstream schema/integration bug producing invalid `source`/`event_type`; if safe and needed after fix, replay sanitized DLQ JSON payloads carefully into test/staging before re-ingesting.
- **Verification & Closure Criteria:**
  - Consumer writes logs/DLQ without `PermissionError`; `rate(ash_consumer_events_dead_lettered_total[15m])` returns to 0.
- **Escalation & Owner:** `primary` -> `owner` (schema/agent mismatch or `#49` permission architecture).
- **Related Code, Tests, and Issues:** `src/consumer/ash-consumer.py` (`_append_dead_letter_record`, `_write_dead_letter`, `_write_dead_letter_raw`, `_validate_event`), `docs/ERROR_HANDLING_AUDIT.md`, #46, #49, #57, #74.

---

### Disk Full (`/var/log/ash`, `/var/archive/ash`, `/var/spool/ash`, Docker Volumes)

- **Symptom & Alert Name:** No dedicated disk-full alert exists in `rules.yml` yet (#53, #56); manifests as `AshConsumerFlushFailures`, `AshConsumerNotReady`, `AshCollectorTelemetryExportFailures`, host `df -h` >= 95%, or `ENOSPC` in agent/consumer/Postgres logs.
  > **Critical hazards (`docs/OBSERVABILITY.md`, `src/agent/ash-agent.sh`, #53):**
  > 1. `events.jsonl`, `agent.log`, and `alerts.jsonl` are currently **unbounded** (#53).
  > 2. **NEVER run `logrotate copytruncate`, `truncate -s 0`, or `>` on `events.jsonl` or `ASH_HASH_FILE`!** Truncating in place destroys the active hash chain or leaves a race window dropping entries.
  > 3. In `src/agent/ash-agent.sh:757`, when `ASH_SPOOL_DIR/pending` exceeds `ASH_SPOOL_MAX_SIZE`, `ls -t | tail -n +100 | xargs rm -f` keeps only the **99 newest** files and silently deletes older spooled events (#53).
- **Impact & Severity:** **`P1`** (escalates to **`P0`** if PGDATA or `/var/log/ash/events.jsonl` fails writes and drops audit records or breaks hash chain appends).
- **Confirmation:**
  ```bash
  df -h /var/log/ash /var/spool/ash /var/archive/ash /var/lib/postgresql /var/lib/ash-monitoring 2>/dev/null
  docker system df
  du -sh /var/log/ash/* /var/archive/ash/* 2>/dev/null | head -n 20
  ```
- **Immediate Containment:**
  - **What NOT to do:**
    - Do **NOT** `rm -f` or `> events.jsonl`, `ash_hash`, `dead_letter.jsonl`, or `/var/lib/postgresql/data/*`.
    - Do **NOT** use `copytruncate` on append-only hash-chained logs.
    - Do **NOT** delete `/var/spool/ash/pending/*` (untransmitted events).
  - Immediately clear safe reconstructible/stale bloat first: old `/var/spool/ash/sent/*` (>60m files), rotated `consumer.log.*` backups, temporary `.tmp` leftovers, or oversized `loki`/`tempo` telemetry chunks if `/var/lib/ash-monitoring` shares the same filesystem (`monitoring` telemetry is reconstructible, not the audit ledger).
- **Diagnosis Tree:**
  1. Identify which directory filled the mount: `/var/log/ash` (agent `events.jsonl` / `agent.log`, consumer `ash-history-*.jsonl` / `dead_letter.jsonl`), `/var/archive/ash` (re-archived duplicate `.jsonl.gz` files due to #50 `LIMIT 10000` bug!), `/var/spool/ash/pending` (Kafka outage backlog), PGDATA, or `/var/lib/ash-monitoring`.
  2. Check if `#50` daily retention is appending duplicate rows to `/var/archive/ash/commands_*.jsonl.gz` (see [Archive / Restore Failure & Hash-Chain Mismatch](#archive--restore-failure--hash-chain-mismatch)).
- **Recovery & Rollback:**
  - **Free space safely (ordered from safest to state-changing):**
    1. Clean expired `sent/` spool files safely:
       ```bash
       # Dry-run listing first:
       find /var/spool/ash/sent -type f -mmin +60 -print
       # [DESTRUCTIVE - remove only already-sent files older than 60m after dry-run review]:
       find /var/spool/ash/sent -type f -mmin +60 -delete
       ```
    2. Expand disk/LVM/Docker volume or relocate `/var/archive/ash` / `/var/lib/ash-monitoring` to dedicated storage.
    3. For `events.jsonl` requiring offline archive rotation: stop writing sessions or lock `${ASH_HASH_FILE}.lock`, atomically `mv events.jsonl events.<date>.jsonl && chmod 400 events.<date>.jsonl`, record final tail hash from `${ASH_HASH_FILE}`, preserve `${ASH_HASH_FILE}` (or re-seed with verified genesis marker if starting a new segment per `#39`), and ship `events.<date>.jsonl` to immutable archive storage (`owner` approval recommended).
- **Verification & Closure Criteria:**
  - Filesystem free space > 20% and inodes free > 20%.
  - `ash_consumer_ready == 1`; `verify_hash_chain` passes on archived & active host logs.
- **Escalation & Owner:** `primary` -> `owner` (`P0` if any audit log/hash file hit write failure).
- **Related Code, Tests, and Issues:** `src/agent/ash-agent.sh` (`spool_write`, `safe_log_write`, `hash_chain_append`), `src/consumer/ash-consumer.py` (`_run_retention`), `docs/OBSERVABILITY.md`, #50, #53, #57.

---

### Kafka / ZooKeeper Loss & Consumer Rebalance

- **Symptom & Alert Name:** `AshConsumerLastMessage` stale + `ash_consumer_kafka_assigned_partitions == 0`, followed by `AshConsumerFlushStalled`; agent spool `/var/spool/ash/pending/` grows on monitored hosts because `send_to_kafka_raw()` fails after 3 retries and keeps files in `pending/` (`spool_flush_timer` retries every 30s).
- **Impact & Severity:** **`P1`** (centralized visibility delayed across all hosts; **`P0`** if `ASH_SPOOL_DIR/pending` hits `ASH_SPOOL_MAX_SIZE` and triggers lossy eviction `#53`). Local `events.jsonl` continues recording on hosts.
- **Confirmation:**
  ```bash
  docker compose -f deployments/docker/docker-compose.yml ps kafka zookeeper
  docker compose -f deployments/docker/docker-compose.yml exec -T kafka \
    kafka-broker-api-versions --bootstrap-server localhost:9092 >/dev/null
  ls -1 /var/spool/ash/pending 2>/dev/null | wc -l
  ```
  PromQL: `ash_consumer_kafka_assigned_partitions`, `ash_consumer_kafka_lag`.
- **Immediate Containment:**
  - Do **NOT** purge `/var/spool/ash/pending/` on hosts.
  - Monitor `pending/` file count on high-volume hosts against `ASH_SPOOL_MAX_SIZE` (#53).
- **Diagnosis Tree:**
  1. ZooKeeper down or out of sync -> Kafka broker fails startup/election.
  2. Broker disk full, port `9092`/`29092` unreachable, or DNS mismatch between `KAFKA_BROKER` and broker advertised listeners.
  3. Consumer rebalance storm (session timeout / slow batch processing exceeding Kafka `max.poll.interval.ms`).
- **Recovery & Rollback:**
  - Recover ZooKeeper first, then Kafka **`[STATE-CHANGING]`**:
    ```bash
    docker compose -f deployments/docker/docker-compose.yml up -d zookeeper kafka
    ```
  - Wait for broker healthcheck (`kafka-broker-api-versions`) and verify `ash-consumer` re-acquires partitions (`ash_consumer_kafka_assigned_partitions > 0`).
  - Verify agents automatically drain `pending/` within 30–60s (`spool_flush_timer`).
- **Verification & Closure Criteria:**
  - `ash_consumer_kafka_assigned_partitions >= 1`, `pending/` drains to 0 across hosts, `ash_consumer_ready == 1`, and fresh events queryable in PostgreSQL.
- **Escalation & Owner:** `primary` -> `secondary` (15m) -> `owner`.
- **Related Code, Tests, and Issues:** `src/agent/ash-agent.sh` (`spool_write`, `spool_flush`, `send_to_kafka_raw`), `src/consumer/ash-consumer.py` (`_setup_kafka_consumer`), `tests/degradation/test_kafka_outage.bats`, `tests/integration/kafka-e2e.sh`, #37, #53, #57.

---

### Archive / Restore Failure & Hash-Chain Mismatch

- **Symptom & Alert Name:** `POST /api/v1/integrity/verify` returns `{"status":"FAIL"}`, agent `verify_hash_chain()` returns exit `1` (`Hash mismatch` or `Chain broken`), retention logs fail archive writes, or `/var/archive/ash/commands_*.jsonl.gz` shows corrupt gzip / duplicate rows (#50).
  > **Known codebase behaviors to rule out BEFORE declaring compromise (#7, #37, #39, #50):**
  > 1. **`#39` false FAILs in `POST /api/v1/integrity/verify`:** The API currently checks link order only (`ORDER BY id`) starting at `"0"*64`, without recomputing `sha256(prev_hash || unsigned_json)` from `raw_event_text`. It will report false FAILs after **retention deletes old rows**, after a **host reimage/deleted `ASH_HASH_FILE`**, if **DLQ drops a row**, or if **multi-partition Kafka delivery reordered host events (#37)**.
  > 2. **`#50` retention duplicate writes:** `_run_retention()` queries `LIMIT 10000` where `log_timestamp < archive_cutoff` without tracking an archive watermark, so consecutive daily runs re-append the same rows into `commands_*.jsonl.gz` and never archive `file_changes`.
  > 3. **No automated restore script exists yet (#50/#51):** Restoring archives must be verified against a **scratch database**, never directly into production `ash_logs`.
- **Impact & Severity:** **`P0`** if content-hash recomputation (`sha256` over `raw_event_text` or host `events.jsonl`) confirms genuine modification; **`P1`/`P2`** if verified to be one of the known false-FAIL / retention issues above.
- **Confirmation (Non-destructive verification):**
  ```bash
  # 1. Verify archive readability without modifying files:
  gzip -t /var/archive/ash/commands_*.jsonl.gz

  # 2. Check host local log using agent verifier (note #7: ensure jq is installed):
  # (Run on forensic copy rather than live file if investigating an incident)
  cp /var/log/ash/events.jsonl /tmp/events.verify.jsonl
  ash-agent --verify /tmp/events.verify.jsonl   # inspect count/status only; do not dump raw commands
  rm -f /tmp/events.verify.jsonl
  ```
  - For PostgreSQL rows, check `command_logs.raw_event_text` integrity against `event_hash`/`prev_hash` in a read-only query/script (as done in `tests/integration/kafka-e2e.sh`) and compare gaps against `dead_letter.jsonl` and retention `retention_cutoff` dates.
- **Immediate Containment:**
  - If genuine tampering is suspected (hash mismatch on untouched host file or recomputed `raw_event_text` mismatch): **`[STATE-CHANGING]`** immediately snapshot `/var/log/ash/`, `ASH_HASH_FILE`, `/var/archive/ash/`, and PostgreSQL read-only backup, escalate to **`P0` (`owner` + `management`)**, and pause retention (`#50` runs inside `ash-consumer.py` every 24h — rotate/quarantine before the next 24h cycle deletes evidence).
  - Do **NOT** delete `dead_letter.jsonl`, overwrite `ASH_HASH_FILE`, or manually `DELETE`/`UPDATE` rows in `command_logs` (#8).
- **Diagnosis Tree:**
  1. Gzip corruption (`gzip -t` fails) -> partial write during crash/disk-full -> check if rows still exist in PostgreSQL (`log_timestamp < retention_cutoff`?) or host `events.jsonl`.
  2. API `/api/v1/integrity/verify` `FAIL` -> check if oldest remaining row's `prev_hash != "0"*64` (head deleted by `_run_retention()` `#39`), or multiple `"0"*64` rows (reimage), or matching gaps in `dead_letter.jsonl`, or out-of-order Kafka partition arrival (#37).
  3. Actual `sha256(prev_hash || unsigned_json) != event_hash` -> genuine tampering or `#7` fallback-serialization bug (`sed` vs `jq` when `jq` absent or trailing whitespace/malformed JSON).
- **Recovery & Rollback:**
  - Never overwrite production PostgreSQL tables during an unverified restore; restore archives only to an isolated scratch database first (`#51` follow-up) and verify row counts + hash integrity there.
  - Re-verify `verify_hash_chain` after isolating corrupted segments cleanly under `owner` sign-off.
- **Verification & Closure Criteria:**
  - Archive `.jsonl.gz` files pass `gzip -t`; root cause classified (known `#39`/`#50`/`#7` artifact vs confirmed tampering); forensic evidence preserved on `P0`.
- **Escalation & Owner:** `primary` -> **`owner` & `management` immediately (`P0`)** on confirmed content tampering.
- **Related Code, Tests, and Issues:** `src/agent/ash-agent.sh` (`verify_hash_chain`, `_hash_chain_append_unlocked`), `src/consumer/ash-consumer.py` (`_run_retention`), `src/consumer/api_server.py` (`verify_integrity`), `tests/integration/kafka-e2e.sh`, #7, #8, #37, #39, #50, #51, #57.

---

### Certificate Expiry, JWT / Admin Credential Compromise & Webhook Outage

- **Symptom & Alert Name:** Unauthorized API logins, expired reverse-proxy TLS certificate, leaked `ASH_JWT_SECRET` / `ASH_ADMIN_PASS` / `ASH_METRICS_TOKEN` / `ASH_DB_PASSWORD`, or `AshAlertmanagerDeliveryFailures` (`#34`, `#55`). Note `ASH` serves plain HTTP behind your TLS proxy (`docs/OBSERVABILITY.md`) and `ash-api` generates random JWT/admin secrets on initial `install.sh` into `/etc/ash/api.env` (`mode 600 root:root`).
- **Impact & Severity:** **`P0`** on suspected credential/JWT compromise (attacker can forge `admin` JWTs or read/tamper audit data `#8`); **`P1`** on expired TLS cert or webhook outage (`AshAlertmanagerDeliveryFailures`).
- **Confirmation:**
  - Verify file permissions (`0600`) on `/etc/ash/api.env`, `deployments/docker/.env`, `/var/lib/ash-monitoring/runtime/*`, and `deployments/monitoring` mounts — **never print secret file contents**.
  - Check API auth/access logs for spikes in `/api/v1/auth/token` failures or anomalous `POST /api/v1/integrity/verify` / query volume (`status_code`, `remote_addr`, `path`).
  - Check TLS cert expiry on the ingress proxy (`openssl s_client -connect ... | openssl x509 -noout -dates`).
- **Immediate Containment:**
  - On suspected compromise, escalate immediately to **`P0` (`owner` + `management`)**; restrict API ingress at firewall/reverse proxy if active abuse is ongoing.
  - Never send old or new credentials, webhook URLs, or tokens over chat/issues.
- **Diagnosis Tree:**
  1. TLS expired -> renew certificate on reverse proxy and reload proxy.
  2. `ASH_JWT_SECRET` / `ASH_ADMIN_PASS` leaked -> rotate `/etc/ash/api.env` (systemd) or `deployments/docker/.env` (Compose) and restart `ash-api` (invalidates **all** existing JWTs immediately per `scripts/install.sh:217-218`).
  3. `ASH_METRICS_TOKEN` leaked -> rotate in `.env`/`api.env`, re-run `scripts/monitoring-init.sh`, restart `ash-api` and `prometheus`.
  4. `ASH_ALERTMANAGER_WEBHOOK_URL` invalid/revoked -> update env, re-run `monitoring-init.sh`, restart `alertmanager` (and update `config/webhooks.json` for `ash_alerting.py` if used).
- **Recovery & Rollback:**
  - **`[STATE-CHANGING]` Systemd API secret rotation (confirm backup window; drops existing API sessions immediately):**
    ```bash
    # Verify before acting; rotating invalidates all active JWTs immediately:
    sudo mv /etc/ash/api.env /etc/ash/api.env.revoked.$(date -u +%Y%m%dT%H%M%SZ)
    # Re-generate fresh secrets (or write new 0600 ASH_JWT_SECRET / ASH_ADMIN_PASS / ASH_DATABASE_URL / ASH_METRICS_TOKEN), then:
    sudo systemctl restart ash-api
    ```
  - **`[STATE-CHANGING]` Monitoring stack secret re-render:**
    ```bash
    sudo ./scripts/monitoring-init.sh --env-file deployments/docker/.env
    docker compose -f deployments/docker/docker-compose.yml --env-file deployments/docker/.env \
      --profile monitoring restart alertmanager prometheus grafana
    ```
- **Verification & Closure Criteria:**
  - `GET /health/ready` returns `200`; old JWTs return `401`; newly minted token succeeds; Prometheus scrapes `ash-api` cleanly (`up{job="ash-api"} == 1`); Alertmanager delivers resolved/test notification.
- **Escalation & Owner:** `primary` -> **`owner` & `management` (`P0` on compromise)**; `owner` (#55 tracks full TLS & secret-rotation lifecycle).
- **Related Code, Tests, and Issues:** `scripts/install.sh` (`generate_api_secrets`), `scripts/monitoring-init.sh`, `src/consumer/api_server.py`, `src/consumer/ash_alerting.py`, `docs/OBSERVABILITY.md`, #8, #55, #57, #72.

---

### Agent Watcher Death & Missing Host Coverage

- **Symptom & Alert Name:** No Prometheus alert covers per-host agent liveness today (`docs/ERROR_HANDLING_AUDIT.md` row 12). Manifests as: a host stops producing events in PostgreSQL / `events.jsonl` while active SSH sessions occur, `ash-agent.service` fails systemd watchdog (`WatchdogSec=30`), or `inotifywait`/`auditctl`/`docker events` background subshells exit silently.
- **Impact & Severity:** **`P1`** if critical hosts go completely unmonitored (`ash-agent.service` down or `/etc/profile.d/ash.sh` removed); **`P2`** if only file/container watcher background loop died while shell `DEBUG` trap logging still runs.
- **Confirmation (on target host, read-only):**
  ```bash
  sudo systemctl status ash-agent auditd --no-pager
  ps -ef | grep -E 'ash-agent|inotifywait|docker events' | grep -v grep
  ls -la /etc/profile.d/ash.sh /etc/audit/rules.d/ash.rules
  stat -c '%y %s' /var/log/ash/events.jsonl /var/log/ash/agent.log
  ```
  Verify `ASH_DISABLED` is not persistently exported in `/etc/environment` or shell rc files.
- **Immediate Containment:**
  - Do **NOT** delete `/tmp/ash/*.pid` blindly without checking PID ownership (`docs/ERROR_HANDLING_AUDIT.md` row 11 warns stale PID files can risk killing an unrelated recycled PID).
- **Diagnosis Tree:**
  1. `ash-agent.service` stopped/restarting -> check `journalctl -u ash-agent -n 50 --no-pager` (e.g., missing `flock`/`sha256sum`, `validate_config` error, or watchdog miss).
  2. Interactive shells not logging -> `/etc/profile.d/ash.sh` deleted, `/etc/bash.bashrc` edited, `trap ... DEBUG` overwritten by another tool (`docs/REMAINING_GAPS.md` §3.2), or non-Bash shell (`zsh`/`fish` #45/#46, `dash`/cron `#41`).
  3. Daemon running, but zero `file_*` or `container_*` events -> `inotifywait` not installed, `docker.sock` stopped, or background watcher subshell died (currently unsupervised until fixed).
- **Recovery & Rollback:**
  - Validate `/etc/ash/ash.conf` and permissions (`ash-agent` config check), inspect stale `.pid` files safely by checking `/proc/<pid>/cmdline` before removing dead pidfiles, and restart **`[STATE-CHANGING]`** `sudo systemctl restart ash-agent` (note: active interactive shells only re-source `/etc/profile.d/ash.sh` on new login/shell start unless manually re-sourced).
- **Verification & Closure Criteria:**
  - `systemctl is-active ash-agent` is `active`; `events.jsonl` timestamp advances on a benign `echo ash-healthcheck` command in a fresh bash session; consumer ingests the event to PostgreSQL.
- **Escalation & Owner:** `primary` -> `owner`.
- **Related Code, Tests, and Issues:** `src/agent/ash-agent.sh` (`start_file_watcher`, `start_container_monitor`, `start_auditd_monitor`, `start_watchdog`, `recover_state`), `deployments/systemd/ash-agent.service`, `docs/ERROR_HANDLING_AUDIT.md`, `docs/REMAINING_GAPS.md`, #41, #45, #46, #57.

---

### API 5xx, Connection Exhaustion & Pool Saturation

- **Symptom & Alert Name:** `AshApiErrorRate`, `AshApiHighLatency`, and/or `AshApiDatabaseUnavailable`. PostgreSQL hits `too many clients already` or `ash-api` gunicorn workers (4 sync workers, `--timeout 120`) block waiting on DB connections because `api_server.py` opens a new PostgreSQL connection **per request** (`docs/ERROR_HANDLING_AUDIT.md` row 33, #40).
- **Impact & Severity:** **`P1`** if `/health/ready` fails or consumer writes also get blocked by `max_connections`; **`P2`** under intermittent latency/5xx spikes.
- **Confirmation:**
  - PromQL: `ash_api_inflight_requests`, `sum by (route,status) (rate(ash_api_requests_total[5m]))`, `ash_consumer_database_available`.
  - PostgreSQL (read-only count by application/state — never print query strings if sensitive):
    ```sql
    SELECT state, count(*) FROM pg_stat_activity WHERE datname = 'ash_logs' GROUP BY state;
    ```
- **Immediate Containment:**
  - Check whether `ash-consumer` still has DB slots (`ash_consumer_database_available == 1`). Consumer ingestion takes priority over interactive API reads.
  - Temporarily rate-limit or pause automated polling/heavy API clients at the reverse proxy if inflight requests exceed worker capacity.
- **Diagnosis Tree:**
  1. Burst of concurrent API clients saturating the 4 sync gunicorn workers + opening rapid short-lived Postgres connections (#40).
  2. Long-running `POST /api/v1/integrity/verify` or unfiltered `GET /api/v1/events` holding PostgreSQL locks/backends.
  3. Gunicorn workers killed at `--timeout 120` leaving client sockets/connections dropping.
- **Recovery & Rollback:**
  - Gracefully reload API workers if stuck in long DB waits **`[STATE-CHANGING]`**:
    ```bash
    sudo systemctl reload ash-api   # sends HUP per ash-api.service
    # or restart container:
    docker compose -f deployments/docker/docker-compose.yml restart ash-api
    ```
  - Coordinate with `owner` on `ASH_DB_POOL_MAX` / worker-count tuning (#40) or PostgreSQL `max_connections` / `statement_timeout` tuning (#56).
- **Verification & Closure Criteria:**
  - `ash_api_inflight_requests` <= 4, `5xx` rate returns to `0`, p95 latency < `1.0s`, and `ash_consumer_database_available == 1`.
- **Escalation & Owner:** `primary` -> `owner`.
- **Related Code, Tests, and Issues:** `src/consumer/api_server.py` (`get_db`), `deployments/systemd/ash-api.service`, `tests/performance/load_api.py`, #40, #56, #57.

---

### Upgrade Failure & Schema/Service Rollback

- **Symptom & Alert Name:** Failed `scripts/install.sh --upgrade` (`set -euo pipefail` aborts mid-upgrade `#48`), services fail startup/readiness after upgrade (`AshConsumerNotReady`, `AshTargetDown`, `AshApiErrorRate`), or schema incompatibility (`column ... does not exist`). Note `scripts/install.sh` copies `CONFIG_DIR` backups **inside** `${CONFIG_DIR}/backup_<ts>`, stops `ash-agent`, `ash-consumer`, `ash-api`, reinstalls binaries/units, and does **not** restart `ash-api` or run database migrations (#48).
- **Impact & Severity:** **`P1`** (or **`P0`** if a destructive schema change or misconfigured upgrade risks losing events).
- **Confirmation:**
  - Check service states: `systemctl status ash-agent ash-consumer ash-api ash-monitoring --no-pager` (notice `do_upgrade` leaves `ash-api` stopped!).
  - Inspect `journalctl -u ash-consumer -u ash-api -n 50 --no-pager` for `ValueError` (invalid `ASH_*` env validation failing fast at startup) or `psycopg2` column errors.
  - Verify config backup exists under `/etc/ash/backup_*` (never print secret values from `api.env`).
- **Immediate Containment:**
  - **What NOT to do:**
    - Do **NOT** run `scripts/install.sh --uninstall` during a failed upgrade (`do_uninstall` deletes `/etc/ash`, `/var/spool/ash`, `/etc/profile.d/ash.sh`, and `/etc/audit/rules.d/ash.rules`!).
    - Do **NOT** `DROP TABLE` or recreate `ash_logs` to clear a schema mismatch.
  - Keep `ash-agent` running (or restore prior `/usr/local/bin/ash-agent` first) so host events stay spooled in `/var/log/ash/events.jsonl` and `/var/spool/ash/pending` while fixing consumer/API.
- **Diagnosis Tree:**
  1. `ash-api` stays down after `install.sh --upgrade` -> `do_upgrade` omits `systemctl start ash-api` (#48).
  2. Strict startup validation failure (`ValueError` for `ASH_TRACING_ENABLED`, `ASH_METRICS_ENABLED`, `ASH_LOG_OTLP_ENABLED`, empty `ASH_DATABASE_URL`/`ASH_KAFKA_BROKERS`, missing `/etc/ash/monitoring.env`).
  3. Schema mismatch -> older consumer vs newer DB columns (`raw_event_text`, `trace_id`, `span_id`, `parent_span_id`) or missing new table/index. Note current `ALTER TABLE ... ADD COLUMN IF NOT EXISTS` in `_create_tables()` is additive and backward-compatible if rolled back carefully, whereas dropping columns would not be.
- **Recovery & Rollback:**
  - **`[STATE-CHANGING]` Forward fix (preferred when failure is config/unstarted `ash-api`):**
    1. Fix the missing/invalid variable in `/etc/ash/consumer.conf` or `/etc/ash/api.env` (never weaken `validate_config` checks).
    2. Start services in dependency order: `ash-consumer`, verify `/health/ready == 200`, then `sudo systemctl start ash-api` (and `ash-agent` / `ash-monitoring` if configured).
  - **`[STATE-CHANGING]` Rollback to previous release artifact (if code regression requires revert):**
    1. Check out / unpack the verified previous release tag/artifact (never unpinned `HEAD`).
    2. Restore backed-up config files from `/etc/ash/backup_<timestamp>` without losing `/var/log/ash`, `/var/spool/ash`, or `/var/archive/ash` (move backup dir out of `/etc/ash` if needed so future `install_configs` / loops don't trip).
    3. Reinstall previous `/usr/local/bin/ash-*`, `/usr/local/lib/ash/*`, and systemd units, run `systemctl daemon-reload`, and restart `ash-agent`, `ash-consumer`, `ash-api` in order.
- **Verification & Closure Criteria:**
  - All intended units (`ash-agent`, `ash-consumer`, `ash-api`) active; `/health/ready` returns `200` on both consumer and API; `kafka-e2e` / synthetic command appears in `events.jsonl` and PostgreSQL `command_logs`.
- **Escalation & Owner:** `primary` -> `owner` (`#48` tracks proper migration, packaging, and transactional rollback lifecycle).
- **Related Code, Tests, and Issues:** `scripts/install.sh` (`do_upgrade`, `do_uninstall`), `docs/RELEASING.md`, `src/consumer/ash-consumer.py` (`_create_tables`), #48, #57, #58.

---

## 5. Follow-Ups & Tracked Operational Gaps

Per issue #57 and `docs/REMAINING_GAPS.md`, this document establishes the procedures, severity/on-call policy, postmortem template, and alert-to-runbook links (`deployments/monitoring/prometheus/rules.yml`). The following engineering and operational items remain **unimplemented** and are explicitly tracked as follow-ups rather than claimed as completed:

1. **Automated Chaos Tests (`#57`, `docs/REMAINING_GAPS.md` §8):**
   - `tests/degradation/` already covers Kafka outage, hanging producer (`KAFKA_SEND_TIMEOUT`), missing `jq`/`inotifywait`, spool-write failure, lost DB connection, and crash recovery.
   - Still **not implemented**: automated `disk_full`, `oom`, `network_partition`, `spool_corruption`, `archive_corruption`, and `upgrade_rollback` chaos harnesses (proposed env interface: `ASH_CHAOS_SCENARIO`, `ASH_CHAOS_DURATION_SECONDS`, and `ASH_CHAOS_WORK_DIR` refusing `/`, `/var/log/ash`, `/var/lib/postgresql`, or production volumes).
2. **Diagnostic CLI (`scripts/diagnose.sh`, `#57`):**
   - **Not implemented yet.** Read-only diagnostic checks (`--check <name>`, dry-run by default, secret-redacted) should be extracted from Section 3 & Section 4 into `scripts/diagnose.sh` and tested against the Compose stack in CI.
3. **Executed Drills & RTO/RPO Records (`#51`, `#52`, `#57`):**
   - **No restore, upgrade/rollback, or game-day drills have been recorded yet.** Execute and log initial drill results using the schema in Section 1.5 once backup/restore (#51) and migration/upgrade (#48) tooling land.
4. **CI Enforcement for Alert `runbook_url` Anchors (`#57`):**
   - `scripts/validate-monitoring.sh` currently runs `promtool check config` and `promtool test rules rules_test.yml`, but does **not** yet verify programmatically that every `alert` in `deployments/monitoring/prometheus/rules.yml` has a `runbook_url` whose `#<anchor>` resolves to a heading in `docs/OPERATIONS_RUNBOOK.md`.
5. **Hybrid Native Systemd + Compose Monitoring (`#59`) & Consumer File Permissions (`#49`):**
   - `ash-monitoring.service` cannot scrape `127.0.0.1`-bound native systemd units (#59), and default `install.sh` permissions leave `/var/log/ash` unwritable by `ash-consumer` (#49).
