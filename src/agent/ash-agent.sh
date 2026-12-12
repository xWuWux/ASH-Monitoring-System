#!/bin/bash
# ASH (Again SHell) Monitoring Agent v2.2
# Production-grade shell activity monitoring with structured events,
# tamper-evident logging, crash recovery, and multi-layer monitoring.

# Captured before we change any shell options below, so a failed init can
# restore the *caller's* original options (see the dispatch logic at the
# bottom of this file). This matters because `set -e`, once enabled here,
# stays enabled in whatever shell sourced this file — and empirically,
# `set -e` being active in the caller at the moment this file's own
# `source` statement finishes is enough to kill that caller's shell on a
# non-zero return, even though nothing past this point calls `exit`
# directly. Restoring the caller's pre-source options on a failure path
# is the only way to prevent that retroactively.
_ASH_CALLER_SHELL_OPTS=$(set +o)

set -euo pipefail
set -T # functrace — inherit DEBUG/ERR traps into functions and subshells
set -E # errtrace — inherit ERR trap into functions and subshells

readonly ASH_VERSION="2.2.0"

# ─── Configuration ───────────────────────────────────────────────────────────
ASH_CONFIG_DIR="${ASH_CONFIG_DIR:-/etc/ash}"
ASH_LOG_DIR="${ASH_LOG_DIR:-/var/log/ash}"
ASH_TEMP_DIR="${ASH_TEMP_DIR:-/tmp/ash}"
ASH_SPOOL_DIR="${ASH_SPOOL_DIR:-/var/spool/ash}"
ASH_HASH_FILE="${ASH_LOG_DIR}/.hash_chain"
ASH_STATE_FILE="${ASH_TEMP_DIR}/agent_state.json"
ASH_AGENT_LOG="${ASH_LOG_DIR}/agent.log"
ASH_EVENTS_FILE="${ASH_LOG_DIR}/events.jsonl"
ASH_REDACTION_CONFIG="${ASH_CONFIG_DIR}/redaction_rules.conf"

KAFKA_ENABLED="${KAFKA_ENABLED:-false}"
# No colon: default only when truly unset. An operator (or a validation
# test) explicitly setting KAFKA_BROKER/KAFKA_TOPIC to "" to represent
# "not configured" must stay empty here, or validate_config's "KAFKA_ENABLED
# but broker/topic is empty" check below can never fire -- ${VAR:-default}
# would silently replace that empty string with the default first.
KAFKA_BROKER="${KAFKA_BROKER-localhost:9092}"
KAFKA_TOPIC="${KAFKA_TOPIC-ash-logs}"

INOTIFY_ENABLED="${INOTIFY_ENABLED:-true}"
AUDITD_ENABLED="${AUDITD_ENABLED:-false}"
DOCKER_MONITOR_ENABLED="${DOCKER_MONITOR_ENABLED:-false}"

MAX_COMMANDS_PER_SECOND="${MAX_COMMANDS_PER_SECOND:-50}"
MAX_OUTPUT_SIZE="${MAX_OUTPUT_SIZE:-1048576}"
ASH_SPOOL_MAX_SIZE="${ASH_SPOOL_MAX_SIZE:-1073741824}"
# Domain: integer seconds >= 1. Must stay comfortably below the unit's
# WatchdogSec=30 so one missed kick does not trigger a restart.
ASH_WATCHDOG_INTERVAL="${ASH_WATCHDOG_INTERVAL:-10}"

WATCHED_FILES=(
    "/etc/passwd"
    "/etc/shadow"
    "/etc/ssh/sshd_config"
    "/etc/sudoers"
    "/etc/hosts"
    "/root/.ssh/authorized_keys"
    "/etc/crontab"
)

# ─── Performance State ──���────────────────────────────────────────────────────
COMMAND_COUNTER=0
LAST_SECOND=$(date +%s)
EVENTS_LOGGED=0
ASH_START_TIME=$(date +%s)

# ─── Session Tracking ───────���────────────────────────────────────────────────
if [[ -z "${ASH_SESSION_ID:-}" ]]; then
    export ASH_SESSION_ID
    ASH_SESSION_ID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null || date +%s%N)"
    export ASH_SESSION_START
    ASH_SESSION_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
fi
ASH_SSH_CONNECTION="${SSH_CONNECTION:-none}"
ASH_SSH_TTY="${SSH_TTY:-none}"

# ─── W3C Trace Context ───────────────────────────────────────────────────────
# The agent deliberately does not run an OpenTelemetry SDK. It emits the two
# IDs from a W3C traceparent (16-byte trace-id, 8-byte span-id) and the
# consumer reconstructs the spans. All IDs are lowercase hex.
ASH_CURRENT_TRACE_ID=""
ASH_LAST_COMMAND_TRACE_ID=""
ASH_LAST_COMMAND_SPAN_ID=""
ASH_LAST_EVENT_SPAN_ID=""

# ─── Load Configuration ───────���──────────────────────────────────────────────
[[ -f "${ASH_CONFIG_DIR}/ash.conf" ]] && source "${ASH_CONFIG_DIR}/ash.conf"

# ─── Agent Self-Logging ──────────────────────────────────────────────────────
agent_log() {
    local level="$1"
    shift
    local message="$*"
    local timestamp
    timestamp=$(date -u +"%Y-%m-%dT%H:%M:%S.%3NZ" 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ")

    local log_entry
    if command -v jq >/dev/null 2>&1; then
        log_entry=$(jq -n -c \
            --arg ts "$timestamp" \
            --arg lvl "$level" \
            --arg msg "$message" \
            --arg pid "$$" \
            '{timestamp: $ts, level: $lvl, message: $msg, pid: $pid}')
    else
        log_entry="{\"timestamp\":\"$timestamp\",\"level\":\"$level\",\"message\":\"$message\",\"pid\":$$}"
    fi
    echo "$log_entry" >>"${ASH_AGENT_LOG}" 2>/dev/null || true
}

# ─── Configuration Validation ────────────────────────────────────────────────
validate_config() {
    local errors=0

    for dir_var in ASH_LOG_DIR ASH_TEMP_DIR ASH_SPOOL_DIR; do
        local dir_path="${!dir_var}"
        if [[ ! -d "$dir_path" ]]; then
            mkdir -p "$dir_path" 2>/dev/null || {
                echo "ERROR: Cannot create $dir_var=$dir_path" >&2
                errors=$((errors + 1))
            }
        fi
        if [[ ! -w "$dir_path" ]]; then
            echo "ERROR: $dir_var=$dir_path is not writable" >&2
            errors=$((errors + 1))
        fi
    done

    if [[ "${KAFKA_ENABLED}" == "true" ]]; then
        if [[ -z "${KAFKA_BROKER:-}" ]]; then
            echo "ERROR: KAFKA_ENABLED=true but KAFKA_BROKER is empty" >&2
            errors=$((errors + 1))
        fi
        if [[ -z "${KAFKA_TOPIC:-}" ]]; then
            echo "ERROR: KAFKA_ENABLED=true but KAFKA_TOPIC is empty" >&2
            errors=$((errors + 1))
        fi
    fi

    # Require digits before the numeric comparison: `[[ abc -lt 1 ]]` fails
    # with status 2, which the old `2>/dev/null` silently treated as "valid".
    if ! [[ "${MAX_COMMANDS_PER_SECOND}" =~ ^[0-9]+$ ]] ||
        [[ "${MAX_COMMANDS_PER_SECOND}" -lt 1 ]]; then
        echo "ERROR: MAX_COMMANDS_PER_SECOND must be an integer >= 1" >&2
        errors=$((errors + 1))
    fi

    if ! [[ "${MAX_OUTPUT_SIZE}" =~ ^[0-9]+$ ]] ||
        [[ "${MAX_OUTPUT_SIZE}" -lt 1024 ]]; then
        echo "ERROR: MAX_OUTPUT_SIZE must be an integer >= 1024" >&2
        errors=$((errors + 1))
    fi

    if ! [[ "${ASH_WATCHDOG_INTERVAL}" =~ ^[0-9]+$ ]] ||
        [[ "${ASH_WATCHDOG_INTERVAL}" -lt 1 ]]; then
        echo "ERROR: ASH_WATCHDOG_INTERVAL must be an integer >= 1" >&2
        errors=$((errors + 1))
    fi

    if [[ "${INOTIFY_ENABLED}" == "true" ]] && ! command -v inotifywait >/dev/null 2>&1; then
        agent_log "WARN" "inotifywait not found — file watching disabled"
        INOTIFY_ENABLED="false"
    fi

    if ! command -v jq >/dev/null 2>&1; then
        agent_log "WARN" "jq not found — JSON construction will use fallback method"
    fi

    if [[ $errors -gt 0 ]]; then
        echo "FATAL: $errors configuration errors. ASH cannot start." >&2
        return 1
    fi
    return 0
}

# ─── Atomic Log Writes ────���──────────────────────────────────────────────────
safe_log_write() {
    local content="$1"
    local target_file="${2:-${ASH_EVENTS_FILE}}"
    # BASHPID, not $$: background subshells and command substitutions share
    # the parent's $$, so two concurrent writers could pick the same temp
    # path and one would truncate the other's content before it was appended.
    local temp_file="${ASH_TEMP_DIR}/write.${BASHPID:-$$}.tmp"

    printf '%s\n' "$content" >"$temp_file" 2>/dev/null || return 1

    (
        flock -x 200
        # `|| exit 1` is required: without it a failed cat is masked by the
        # successful rm below, the subshell reports success, and the fallback
        # append is skipped -- silently losing the event.
        cat "$temp_file" >>"$target_file" || exit 1
        rm -f "$temp_file"
    ) 200>"${target_file}.lock" 2>/dev/null

    if [[ $? -ne 0 ]]; then
        printf '%s\n' "$content" >>"$target_file" 2>/dev/null || return 1
        rm -f "$temp_file"
    fi
    return 0
}

# ─── Sensitive Data Redaction ────────────────────────────────────────────────
REDACTION_PATTERNS=()
REDACTION_REPLACEMENTS=()

load_redaction_rules() {
    # Built-in patterns
    REDACTION_PATTERNS+=(
        '(password|passwd|pwd|passphrase)[[:space:]]*=[[:space:]]*[^[:space:];|&]+'
        '(-p|--password|--pass)[[:space:]]+[^[:space:];|&]+'
        '(Authorization:[[:space:]]*Bearer)[[:space:]]+[^[:space:];|&]+'
        '(Authorization:[[:space:]]*Basic)[[:space:]]+[^[:space:];|&]+'
        '(api_key|apikey|api-key|token|secret_key|access_key)[[:space:]]*=[[:space:]]*[^[:space:];|&]+'
        '(mysql|mysqldump)[[:space:]]+[^[:space:]]*-p[^[:space:]]*'
        'AKIA[A-Z0-9]{16}'
        '-----BEGIN[[:space:]]+(RSA|DSA|EC|OPENSSH)[[:space:]]+PRIVATE[[:space:]]+KEY-----'
        '-----BEGIN[[:space:]]+PRIVATE[[:space:]]+KEY-----'
        'eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+'
        '([a-zA-Z][a-zA-Z0-9+.-]*://[^:/[:space:]@]+):[^@[:space:]]+@'
    )
    REDACTION_REPLACEMENTS+=(
        '\1=[REDACTED]'
        '\1 [REDACTED]'
        '\1 [REDACTED]'
        '\1 [REDACTED]'
        '\1=[REDACTED]'
        '\1 -p[REDACTED]'
        'AKIA[REDACTED]'
        '-----BEGIN [REDACTED] PRIVATE KEY-----'
        '-----BEGIN [REDACTED] PRIVATE KEY-----'
        '[JWT_REDACTED]'
        '\1:[REDACTED]@'
    )

    # Load user-defined rules
    if [[ -f "${ASH_REDACTION_CONFIG}" ]]; then
        while IFS='|' read -r pattern replacement; do
            [[ "$pattern" =~ ^# ]] && continue
            [[ -z "$pattern" ]] && continue
            REDACTION_PATTERNS+=("$pattern")
            REDACTION_REPLACEMENTS+=("$replacement")
        done <"${ASH_REDACTION_CONFIG}"
    fi

    _validate_redaction_patterns
}

# redact_sensitive_data() applies every pattern in a single sed invocation
# (see below) instead of one sed process per pattern, for throughput -- but
# that means a single malformed regex (most likely from a hand-edited
# redaction_rules.conf, not the built-ins above) would now fail the *whole*
# sed command and skip every pattern's redaction, not just the broken one.
# Validate once here, at load time, and drop anything that doesn't compile,
# so the fast path in redact_sensitive_data can assume every pattern in
# REDACTION_PATTERNS is safe to run together.
_validate_redaction_patterns() {
    local -a valid_patterns=() valid_replacements=()
    local i pat

    for i in "${!REDACTION_PATTERNS[@]}"; do
        pat="${REDACTION_PATTERNS[$i]//\//\\/}"
        if printf '' | sed -E "s/${pat}/x/" >/dev/null 2>&1; then
            valid_patterns+=("${REDACTION_PATTERNS[$i]}")
            valid_replacements+=("${REDACTION_REPLACEMENTS[$i]}")
        else
            agent_log "WARN" "Dropping invalid redaction pattern: ${REDACTION_PATTERNS[$i]}"
        fi
    done

    REDACTION_PATTERNS=("${valid_patterns[@]}")
    REDACTION_REPLACEMENTS=("${valid_replacements[@]}")
}

redact_sensitive_data() {
    local input="$1"
    local -a sed_args=()
    local i pat rep

    for i in "${!REDACTION_PATTERNS[@]}"; do
        # sed's `s/pattern/replacement/` uses '/' as the delimiter. Patterns
        # matching URLs (e.g. `scheme://user:pass@host`) contain literal '/'
        # characters that would otherwise be misread as extra delimiters,
        # silently corrupting the substitution. Escape '/' in both pattern
        # and replacement before building the sed command.
        pat="${REDACTION_PATTERNS[$i]//\//\\/}"
        rep="${REDACTION_REPLACEMENTS[$i]//\//\\/}"
        sed_args+=(-e "s/${pat}/${rep}/gI")
    done

    if [[ ${#sed_args[@]} -eq 0 ]]; then
        echo "$input"
        return
    fi

    # One sed process applying every -e expression in sequence (each
    # operating on the previous one's output, same net effect as the old
    # per-pattern loop) instead of one sed process per pattern -- this was
    # the dominant cost in tests/performance/benchmark.sh's ~89ms/event
    # reading, going from ~11 forks to 1 for a typical rule set.
    echo "$input" | sed -E "${sed_args[@]}" 2>/dev/null || echo "$input"
}

# ─── Hash-Chained Append-Only Logs ─────────────────────────────��────────────
hash_chain_init() {
    if [[ ! -f "${ASH_HASH_FILE}" ]]; then
        (
            # Two sessions can start at the same time on a host that has
            # never run ASH. Without the lock both can see the missing file
            # and one can truncate the genesis value the other just wrote.
            exec {lock_fd}>"${ASH_HASH_FILE}.lock"
            flock -x "$lock_fd"
            if [[ ! -f "${ASH_HASH_FILE}" ]]; then
                echo "0000000000000000000000000000000000000000000000000000000000000000" >"${ASH_HASH_FILE}"
                # 600, not 400: hash_chain_append() must keep appending to this
                # file for the life of the process. 400 (no write bit, even for
                # the owner) blocks that on every non-root run and only ever
                # "worked" because DAC checks don't apply to root, which is how
                # this agent has always been deployed so far (see
                # deployments/systemd/*).
                chmod 600 "${ASH_HASH_FILE}" 2>/dev/null || true
            fi
        )
    fi
}

# Read the last hash, sign the event, and append the new hash to the chain
# file. Callers must hold the ${ASH_HASH_FILE}.lock that hash_chain_append()
# and emit_event() take. Keeping this separate lets emit_event() hold one lock
# across both the hash append and the event-log append, so the two files stay
# in the same order.
_hash_chain_append_unlocked() {
    local event_json="$1"
    local prev_hash
    # Re-read the file on every call rather than caching the last hash in a
    # variable: this file is shared across every concurrent session on the
    # host (ASH_HASH_FILE is per-host, not per-process), so the only correct
    # "previous hash" is whatever is actually on disk right now. Caching it
    # in memory would silently break chain integrity the moment a second
    # terminal session appends an event first.
    prev_hash=$(tail -1 "${ASH_HASH_FILE}" 2>/dev/null || echo "0000000000000000000000000000000000000000000000000000000000000000")
    local combined="${prev_hash}${event_json}"
    local current_hash
    # sha256sum's own output ("<hash>  -") already has the hash first;
    # trimming it with a parameter expansion instead of piping through an
    # extra `cut` process saves one fork per event.
    current_hash=$(printf '%s' "$combined" | sha256sum)
    current_hash="${current_hash%% *}"

    # Add hash fields to event JSON
    local signed_event
    if command -v jq >/dev/null 2>&1; then
        signed_event=$(echo "$event_json" | jq -c --arg ph "$prev_hash" --arg eh "$current_hash" '. + {prev_hash: $ph, event_hash: $eh}')
    else
        signed_event="${event_json%\}},\"prev_hash\":\"${prev_hash}\",\"event_hash\":\"${current_hash}\"}"
    fi

    echo "$current_hash" >>"${ASH_HASH_FILE}"
    echo "$signed_event"
}

hash_chain_append() {
    (
        # Re-reading the file is not enough on its own: two sessions can
        # both read the same prev_hash before either appends, producing two
        # events that fork the chain. Serialize the read/compute/append
        # sequence across every process sharing this host's chain.
        exec {lock_fd}>"${ASH_HASH_FILE}.lock"
        flock -x "$lock_fd"
        _hash_chain_append_unlocked "$1"
    )
}

verify_hash_chain() {
    local log_file="${1:-${ASH_EVENTS_FILE}}"
    local prev_hash="0000000000000000000000000000000000000000000000000000000000000000"
    local line_num=0
    local errors=0

    while IFS= read -r line; do
        line_num=$((line_num + 1))
        local stored_hash stored_prev

        if command -v jq >/dev/null 2>&1; then
            stored_hash=$(echo "$line" | jq -r '.event_hash // empty')
            stored_prev=$(echo "$line" | jq -r '.prev_hash // empty')
        else
            stored_hash=$(echo "$line" | grep -oP '"event_hash":"[^"]*"' | cut -d'"' -f4)
            stored_prev=$(echo "$line" | grep -oP '"prev_hash":"[^"]*"' | cut -d'"' -f4)
        fi

        [[ -z "$stored_hash" ]] && continue

        if [[ "$stored_prev" != "$prev_hash" ]]; then
            echo "LINE $line_num: Chain broken — expected prev_hash $prev_hash, got $stored_prev"
            errors=$((errors + 1))
        fi

        # Strip hash fields and recompute
        local stripped
        if command -v jq >/dev/null 2>&1; then
            stripped=$(echo "$line" | jq -c 'del(.prev_hash, .event_hash)')
        else
            stripped=$(echo "$line" | sed 's/,"prev_hash":"[^"]*","event_hash":"[^"]*"//')
        fi
        local computed
        computed=$(printf '%s' "${prev_hash}${stripped}" | sha256sum | cut -d' ' -f1)

        if [[ "$computed" != "$stored_hash" ]]; then
            echo "LINE $line_num: Hash mismatch — content was modified"
            errors=$((errors + 1))
        fi
        prev_hash="$stored_hash"
    done <"$log_file"

    if [[ $errors -eq 0 ]]; then
        echo "PASS: All $line_num entries verified successfully"
        return 0
    fi
    echo "FAIL: $errors integrity errors found in $line_num entries"
    # Do not `return $errors`: shell exit statuses are 0-255, so a log with
    # exactly 256 (or 512, ...) errors would wrap to 0 and look like a pass.
    return 1
}

# ─── Local Spool Queue ───────────────────────────────────────────────────────
spool_init() {
    mkdir -p "${ASH_SPOOL_DIR}/pending" "${ASH_SPOOL_DIR}/sent"
    chmod 700 "${ASH_SPOOL_DIR}"
}

spool_write() {
    local event_json="$1"
    # BASHPID, not $$: background subshells inherit $$ and two events emitted
    # in the same nanosecond would otherwise overwrite each other's spool file.
    local spool_file="${ASH_SPOOL_DIR}/pending/$(date +%s%N)_${BASHPID:-$$}"
    printf '%s\n' "$event_json" >"$spool_file" 2>/dev/null || return 1

    # Enforce max spool size
    local spool_size
    spool_size=$(du -sb "${ASH_SPOOL_DIR}/pending" 2>/dev/null | cut -f1)
    if [[ ${spool_size:-0} -gt ${ASH_SPOOL_MAX_SIZE} ]]; then
        ls -t "${ASH_SPOOL_DIR}/pending/" | tail -n +100 |
            xargs -I{} rm -f "${ASH_SPOOL_DIR}/pending/{}" 2>/dev/null || true
    fi
}

spool_flush() {
    local sent=0
    local failed=0

    for spool_file in "${ASH_SPOOL_DIR}/pending/"*; do
        [[ -f "$spool_file" ]] || continue
        local event_data
        event_data=$(cat "$spool_file")

        if send_to_kafka_raw "$event_data"; then
            mv "$spool_file" "${ASH_SPOOL_DIR}/sent/" 2>/dev/null || rm -f "$spool_file"
            ((sent++))
        else
            ((failed++))
            break
        fi
    done

    # Clean sent files older than 1 hour
    find "${ASH_SPOOL_DIR}/sent/" -type f -mmin +60 -delete 2>/dev/null || true
    return $failed
}

spool_flush_timer() {
    while true; do
        sleep 30
        spool_flush 2>/dev/null || true
    done &
    echo $! >"${ASH_TEMP_DIR}/spool_flush.pid"
}

send_to_kafka_raw() {
    local message="$1"
    local max_retries=3
    local retry=0
    local -a producer=(kafka-console-producer.sh)
    local send_timeout="${KAFKA_SEND_TIMEOUT:-10}"

    # A producer that connects but never returns (broker accepts the TCP
    # connection and then stops responding) would otherwise block spool_flush
    # forever: the retry loop never advances because the command never exits.
    # timeout(1) turns that hang into an ordinary failed attempt.
    if command -v timeout >/dev/null 2>&1; then
        producer=(timeout "${send_timeout}" kafka-console-producer.sh)
    fi

    while [[ $retry -lt $max_retries ]]; do
        if printf '%s\n' "$message" | "${producer[@]}" \
            --broker-list "${KAFKA_BROKER}" \
            --topic "${KAFKA_TOPIC}" \
            --request-required-acks 1 \
            2>/dev/null; then
            return 0
        fi
        ((retry++))
        sleep $((retry * 2))
    done
    return 1
}

# ─── W3C Trace Identifier Generation ────────────────────────────────────────
# Domains: trace_id is 32 lowercase hex characters, span_id and parent_span_id
# are 16 lowercase hex characters. A UUID supplies 128 random bits; od is the
# fallback when /proc and uuidgen are unavailable. Neither function returns an
# all-zero value in practice, and the consumer rejects one if it ever occurs.
new_trace_id() {
    local value=""
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        value=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)
    elif command -v uuidgen >/dev/null 2>&1; then
        value=$(uuidgen 2>/dev/null || true)
    fi
    if [[ -n "$value" ]]; then
        printf '%s' "${value//-/}" | tr 'A-F' 'a-f'
        return 0
    fi
    od -An -N16 -tx1 /dev/urandom | tr -d ' \n' | tr 'A-F' 'a-f'
}

new_span_id() {
    local value=""
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        value=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)
    elif command -v uuidgen >/dev/null 2>&1; then
        value=$(uuidgen 2>/dev/null || true)
    fi
    if [[ -n "$value" ]]; then
        value="${value//-/}"
        printf '%s' "${value:0:16}" | tr 'A-F' 'a-f'
        return 0
    fi
    od -An -N8 -tx1 /dev/urandom | tr -d ' \n' | tr 'A-F' 'a-f'
}

# ─── Structured Event Emission ───��───────────────────────────────────────────
emit_event() {
    local event_type="$1"
    shift
    local extra_fields="${1:-}"

    local event_id timestamp hostname user uid session_id pid ppid tty cwd
    local trace_id span_id
    event_id=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null || echo "$$-$(date +%s%N)")
    timestamp=$(date -u +"%Y-%m-%dT%H:%M:%S.%3NZ" 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ")
    hostname=$(hostname)
    user="${USER:-unknown}"
    uid="${EUID:-$(id -u)}"
    session_id="${ASH_SESSION_ID:-unknown}"
    pid="$$"
    ppid="${PPID:-1}"
    # `tty` prints "not a tty" and exits 1 when stdin is not a terminal.
    # Assign the fallback instead of appending it, which used to produce a
    # multi-line "not a tty\nunknown" value in every non-interactive event.
    tty=$(tty 2>/dev/null) || tty="unknown"
    cwd="${PWD}"
    trace_id="${ASH_CURRENT_TRACE_ID}"
    if [[ -z "$trace_id" ]]; then
        trace_id=$(new_trace_id)
    fi
    span_id=$(new_span_id)

    local event
    if command -v jq >/dev/null 2>&1; then
        event=$(jq -n -c \
            --arg eid "$event_id" \
            --arg sv "1.0" \
            --arg ts "$timestamp" \
            --arg hn "$hostname" \
            --arg src "bash-debug" \
            --arg et "$event_type" \
            --arg u "$user" \
            --argjson uid "$uid" \
            --arg sid "$session_id" \
            --argjson pid "$pid" \
            --argjson ppid "$ppid" \
            --arg tty "$tty" \
            --arg cwd "$cwd" \
            --arg ssh "$ASH_SSH_CONNECTION" \
            --arg tid "$trace_id" \
            --arg spid "$span_id" \
            '{
                event_id: $eid,
                schema_version: $sv,
                timestamp: $ts,
                hostname: $hn,
                source: $src,
                event_type: $et,
                user: $u,
                uid: $uid,
                session_id: $sid,
                pid: $pid,
                ppid: $ppid,
                tty: $tty,
                cwd: $cwd,
                ssh_connection: $ssh,
                trace_id: $tid,
                span_id: $spid
            }')

        # Merge extra fields if provided
        if [[ -n "$extra_fields" ]]; then
            event=$(echo "$event" | jq -c --argjson extra "$extra_fields" '. + $extra')
        fi
    else
        event="{\"event_id\":\"$event_id\",\"schema_version\":\"1.0\",\"timestamp\":\"$timestamp\",\"hostname\":\"$hostname\",\"source\":\"bash-debug\",\"event_type\":\"$event_type\",\"user\":\"$user\",\"uid\":$uid,\"session_id\":\"$session_id\",\"pid\":$pid,\"ppid\":$ppid,\"tty\":\"$tty\",\"cwd\":\"$cwd\",\"ssh_connection\":\"$ASH_SSH_CONNECTION\",\"trace_id\":\"$trace_id\",\"span_id\":\"$span_id\"}"

        # Merge extra fields (non-jq fallback). Without this, every
        # event-specific field built by callers (command, file_path,
        # diff_content, exit_code, ...) was silently dropped whenever jq
        # is unavailable — and jq is only an optional dependency per
        # install.sh, so this path is reachable in production. Splice the
        # extra object's members in by trimming the base object's trailing
        # '}' and the extra object's leading '{', matching the same
        # delimiter-splicing approach already used in hash_chain_append().
        if [[ -n "$extra_fields" ]]; then
            event="${event%\}},${extra_fields#\{}"
        fi
    fi

    # Callers that emit a related span (privilege escalation, command_end,
    # file changes) use this as parent_span_id.
    ASH_LAST_EVENT_SPAN_ID="$span_id"

    # Hash chain signing and the event-log append must happen under the same
    # lock. Taking the lock inside hash_chain_append() alone keeps the hash
    # file consistent, but releases it before safe_log_write() runs, so two
    # sessions can append their hashes in one order and their events in the
    # other, breaking verify_hash_chain() even though every hash is correct.
    local signed_event lock_fd
    exec {lock_fd}>"${ASH_HASH_FILE}.lock"
    flock -x "$lock_fd"
    signed_event=$(_hash_chain_append_unlocked "$event")
    safe_log_write "$signed_event"
    flock -u "$lock_fd"
    exec {lock_fd}>&-

    # Forward to Kafka spool
    if [[ "${KAFKA_ENABLED}" == "true" ]]; then
        spool_write "$signed_event"
    fi

    # Assignment, not `((EVENTS_LOGGED++))`: post-increment evaluates to the
    # old value, so the first event made this function return status 1 --
    # and under `set -e` it aborted the caller after a successful write.
    EVENTS_LOGGED=$((EVENTS_LOGGED + 1))
}

# ─── Session Events ���─────────────────────────���──────────────────────────────
emit_session_start() {
    local extra
    if command -v jq >/dev/null 2>&1; then
        extra=$(jq -n -c \
            --arg ssh_tty "$ASH_SSH_TTY" \
            --arg shell "$SHELL" \
            --arg bash_ver "$BASH_VERSION" \
            '{ssh_tty: $ssh_tty, shell: $shell, bash_version: $bash_ver}')
    else
        extra="{\"ssh_tty\":\"$ASH_SSH_TTY\",\"shell\":\"$SHELL\",\"bash_version\":\"$BASH_VERSION\"}"
    fi
    emit_event "session_start" "$extra"
}

emit_session_end() {
    local duration=$(($(date +%s) - ${ASH_START_TIME}))
    local extra
    if command -v jq >/dev/null 2>&1; then
        extra=$(jq -n -c \
            --arg started "$ASH_SESSION_START" \
            --argjson duration "$duration" \
            --argjson events "$EVENTS_LOGGED" \
            '{session_start: $started, duration_seconds: $duration, events_in_session: $events}')
    else
        extra="{\"session_start\":\"$ASH_SESSION_START\",\"duration_seconds\":$duration,\"events_in_session\":$EVENTS_LOGGED}"
    fi
    emit_event "session_end" "$extra"
    spool_flush 2>/dev/null || true
}

# ─── Rate Limiting ────────────��──────────────────────────────────────────────
rate_limit_check() {
    local current_second
    current_second=$(date +%s)

    if [[ $current_second -eq $LAST_SECOND ]]; then
        ((COMMAND_COUNTER++))
        if [[ $COMMAND_COUNTER -gt $MAX_COMMANDS_PER_SECOND ]]; then
            return 1
        fi
    else
        COMMAND_COUNTER=1
        LAST_SECOND=$current_second
    fi
    return 0
}

# ─── File Change Tracking ────────────────────────────────────────────────────
extract_target_files() {
    local cmd="$1"
    local -n files_ref=$2

    # Text editors
    if [[ "${cmd}" =~ (vim|vi|nano|emacs|gedit|ed)[[:space:]] ]]; then
        local editor_files
        mapfile -t editor_files < <(echo "${cmd}" | awk '{for(i=2;i<=NF;i++) if($i !~ /^-/) print $i}')
        files_ref+=("${editor_files[@]}")
    fi

    # Redirections
    if [[ "${cmd}" =~ (\>|\>\>|2\>|\&\>) ]]; then
        local redir_files
        mapfile -t redir_files < <(echo "${cmd}" | grep -oP '(?<=[>]{1,2}\s{0,3})[^\s;|&]+' 2>/dev/null)
        files_ref+=("${redir_files[@]}")
    fi

    # In-place editing (sed -i, perl -i)
    if [[ "${cmd}" =~ (sed|perl).*[[:space:]]-i ]]; then
        files_ref+=("$(echo "${cmd}" | awk '{print $NF}')")
    fi

    # File manipulation commands
    if [[ "${cmd}" =~ ^(touch|cp|mv|rsync|dd|tee|truncate)[[:space:]] ]]; then
        files_ref+=("$(echo "${cmd}" | awk '{print $NF}')")
    fi
}

track_file_changes() {
    local cmd="$1"
    local potential_files=()

    extract_target_files "${cmd}" potential_files

    for file_path in "${potential_files[@]}"; do
        [[ -z "$file_path" ]] && continue
        [[ ! -f "${file_path}" ]] && continue
        [[ "${file_path}" == "${ASH_TEMP_DIR}"* ]] && continue

        # Symlink safety
        if [[ -L "${file_path}" ]]; then
            agent_log "WARN" "Symlink detected: ${file_path} -> $(readlink "${file_path}")"
            continue
        fi

        local snapshot="${ASH_TEMP_DIR}/pre_$(basename "${file_path}").$$_$(date +%s%N)"
        cp --no-dereference "${file_path}" "${snapshot}" 2>/dev/null || continue

        # Compare after command (deferred via PROMPT_COMMAND)
        ASH_PENDING_SNAPSHOTS+=("${file_path}|${snapshot}")
    done
}

check_pending_file_changes() {
    local cmd="${1:-unknown}"
    # Redact before this ever leaves the process — file-change events were
    # previously emitted with the raw, unredacted command line (see
    # emit_file_event below), bypassing the same redaction applied to
    # command_start events.
    cmd=$(redact_sensitive_data "$cmd")

    # File changes detected at the next prompt belong to the command that
    # caused them, not to a new trace.
    if [[ -n "$ASH_LAST_COMMAND_TRACE_ID" ]]; then
        ASH_CURRENT_TRACE_ID="$ASH_LAST_COMMAND_TRACE_ID"
    fi

    for entry in "${ASH_PENDING_SNAPSHOTS[@]:-}"; do
        [[ -z "$entry" ]] && continue
        local file_path="${entry%%|*}"
        local snapshot="${entry##*|}"

        if [[ ! -f "${file_path}" ]]; then
            emit_file_event "file_delete" "${file_path}" "" "${cmd}" ""
        elif ! diff -q "${snapshot}" "${file_path}" >/dev/null 2>&1; then
            local diff_content
            diff_content=$(diff -u "${snapshot}" "${file_path}" 2>/dev/null | head -c 10240 || true)
            # The diff body itself can contain the exact secret bytes that
            # were written to the file (e.g. `echo "API_KEY=..." >> file`);
            # redact it the same way the command line is redacted.
            diff_content=$(redact_sensitive_data "$diff_content")
            emit_file_event "file_modify" "${file_path}" "" "${cmd}" "${diff_content}"
        fi
        rm -f "${snapshot}"
    done
    ASH_PENDING_SNAPSHOTS=()
    # File events have been emitted; later events are not part of this trace.
    ASH_CURRENT_TRACE_ID=""
}

emit_file_event() {
    local event_type="$1"
    local file_path="$2"
    local file_path_prev="$3"
    local command="$4"
    local diff_content="$5"

    local extra
    if command -v jq >/dev/null 2>&1; then
        extra=$(jq -n -c \
            --arg cmd "$command" \
            --arg fp "$file_path" \
            --arg dc "$diff_content" \
            --arg pspid "$ASH_LAST_COMMAND_SPAN_ID" \
            '{command: $cmd, file_path: $fp, diff_content: $dc, source: "bash-diff"} +
             (if $pspid == "" then {} else {parent_span_id: $pspid} end)')
    else
        local escaped_diff
        escaped_diff=$(echo "$diff_content" | head -c 1024 | tr '\n' ' ' | sed 's/"/\\"/g')
        extra="{\"command\":\"$command\",\"file_path\":\"$file_path\",\"diff_content\":\"$escaped_diff\",\"source\":\"bash-diff\""
        if [[ -n "$ASH_LAST_COMMAND_SPAN_ID" ]]; then
            extra+=",\"parent_span_id\":\"$ASH_LAST_COMMAND_SPAN_ID\""
        fi
        extra+="}"
    fi
    emit_event "$event_type" "$extra"
}

ASH_PENDING_SNAPSHOTS=()

# ─── Main Command Logging ────��───────────────────────────────────────────────
log_command() {
    # Reentrancy guard. `set -T` (functrace) makes the DEBUG trap fire for
    # *every* command anywhere, including every command this function
    # itself runs -- date, jq, sed, tail, flock, sha256sum, ... via
    # redact_sensitive_data/emit_event/hash_chain_append/track_file_changes
    # below -- and extdebug is not enabled anywhere in this file, so a
    # trap handler's return value never skips the command it fired for; it
    # just means log_command runs again, for that command, before the real
    # one proceeds. The previous guard only matched BASH_COMMAND against a
    # prefix list of ASH's own function names, which caught direct calls to
    # those functions but not one single external command any of them
    # spawns -- so each one independently re-entered log_command, which
    # runs ~15-20 more commands, each doing the same. Unbounded recursive
    # self-triggering, not a fixed one-shot chain -- confirmed live: one
    # `ls` hit 50+ nested re-entries before a hard safety cap in testing
    # cut it off.
    #
    # Fix: disable the DEBUG trap for the duration of our own processing,
    # then re-arm it once we're done, instead of trying to detect and
    # skip our own commands after the fact. Nothing that runs while the
    # trap is off -- no matter what it's named or how deeply nested --
    # can re-enter this function, because there's no trap installed to
    # invoke it. This is the standard fix for DEBUG-trap self-reentrancy
    # (the same pattern bash-preexec and similar prompt-hook tools use).
    # Confirmed live with instrumented counting: exactly one real
    # processing pass per real top-level command, zero extra entries,
    # where the flag-based approach this replaced still let a few
    # reentrant calls through (a check-then-set is two separate traced
    # statements, and a nested firing between them sees the flag still
    # unset) -- disabling the trap outright has no such window.
    #
    # Re-arming happens *inside* this function, right before returning,
    # rather than relying on a caller to do it: the trap must come back
    # for the *next* command the user types, and this is the only place
    # that reliably runs exactly once per real invocation.
    trap - DEBUG

    _log_command_body
    local rc=$?

    # Re-arm only if the agent installed the trap itself (main sets
    # _ASH_DEBUG_TRAP_ARMED next to its `trap 'log_command' DEBUG`). A
    # direct call -- --functions-only callers, shell integrations, the BATS
    # suite -- must not leave a DEBUG trap behind: with the file's global
    # `set -T`, that trap would then run this whole pipeline before every
    # later command in the caller, including the caller's own internals.
    if [[ "${_ASH_DEBUG_TRAP_ARMED:-0}" == 1 ]]; then
        trap 'log_command' DEBUG
    fi
    return $rc
}

_log_command_body() {
    [[ "${BASH_COMMAND}" == ":" ]] && return 0

    # Rate limiting
    if ! rate_limit_check; then
        if [[ $((COMMAND_COUNTER % 100)) -eq 0 ]]; then
            agent_log "WARN" "Rate limited: $COMMAND_COUNTER commands/sec"
        fi
        return 0
    fi

    local cmd
    cmd=$(redact_sensitive_data "${BASH_COMMAND}")

    local start_time
    start_time=$(date +%s%N 2>/dev/null || echo "0")

    # Track potential file changes
    track_file_changes "${BASH_COMMAND}"

    # A command gets one trace. command_start is its root span; related
    # privilege/file events and a failing command_end are children.
    ASH_CURRENT_TRACE_ID=$(new_trace_id)

    # Build extra fields
    local extra
    if command -v jq >/dev/null 2>&1; then
        extra=$(jq -n -c \
            --arg cmd "$cmd" \
            --argjson sub "${BASH_SUBSHELL:-0}" \
            --argjson lineno "${BASH_LINENO[0]:-0}" \
            '{command: $cmd, bash_subshell: $sub, lineno: $lineno}')
    else
        extra="{\"command\":\"$cmd\",\"bash_subshell\":${BASH_SUBSHELL:-0},\"lineno\":${BASH_LINENO[0]:-0}}"
    fi

    emit_event "command_start" "$extra"
    ASH_LAST_COMMAND_TRACE_ID="$ASH_CURRENT_TRACE_ID"
    ASH_LAST_COMMAND_SPAN_ID="$ASH_LAST_EVENT_SPAN_ID"

    # Privilege escalation detection
    if [[ "${BASH_COMMAND}" =~ ^(sudo|su|doas)[[:space:]] ]]; then
        local priv_extra
        if command -v jq >/dev/null 2>&1; then
            priv_extra=$(jq -n -c \
                --arg cmd "$cmd" \
                --arg pspid "$ASH_LAST_COMMAND_SPAN_ID" \
                '{command: $cmd, risk_flag: "privilege_escalation", parent_span_id: $pspid}')
        else
            priv_extra="{\"command\":\"$cmd\",\"risk_flag\":\"privilege_escalation\",\"parent_span_id\":\"$ASH_LAST_COMMAND_SPAN_ID\"}"
        fi
        emit_event "privilege_escalation" "$priv_extra"
    fi

    # Do not let this trace leak into the next unrelated event (session end,
    # audit or container events). Prompt-time file events re-select it from
    # ASH_LAST_COMMAND_TRACE_ID before emitting.
    ASH_CURRENT_TRACE_ID=""
}

# ─── PROMPT_COMMAND Integration ──────────────────────────────────────────────
ash_prompt_command() {
    local last_exit=$?

    # Check for file changes from last command
    check_pending_file_changes "${BASH_COMMAND:-unknown}"

    # Emit command_end for last command if exit code is non-zero. Reuse the
    # last command's trace and parent the event to its command_start span.
    if [[ $last_exit -ne 0 ]]; then
        if [[ -n "$ASH_LAST_COMMAND_TRACE_ID" ]]; then
            ASH_CURRENT_TRACE_ID="$ASH_LAST_COMMAND_TRACE_ID"
        fi
        local extra
        if command -v jq >/dev/null 2>&1; then
            extra=$(jq -n -c \
                --argjson ec "$last_exit" \
                --arg pspid "$ASH_LAST_COMMAND_SPAN_ID" \
                '{exit_code: $ec, status: "failed"} +
                 (if $pspid == "" then {} else {parent_span_id: $pspid} end)')
        else
            extra="{\"exit_code\":$last_exit,\"status\":\"failed\""
            if [[ -n "$ASH_LAST_COMMAND_SPAN_ID" ]]; then
                extra+=",\"parent_span_id\":\"$ASH_LAST_COMMAND_SPAN_ID\""
            fi
            extra+="}"
        fi
        emit_event "command_end" "$extra"
    fi

    # The command trace ends here; a session end or another root event must
    # start a new trace instead of attaching to the last command.
    ASH_CURRENT_TRACE_ID=""
}

# ─── inotify Background Watcher ─────────────────────────────────────────────
start_file_watcher() {
    [[ "${INOTIFY_ENABLED}" != "true" ]] && return 0
    command -v inotifywait >/dev/null 2>&1 || return 0

    local watched_files_str=""
    for f in "${WATCHED_FILES[@]}"; do
        [[ -f "$f" || -d "$f" ]] && watched_files_str+="$f "
    done
    [[ -z "$watched_files_str" ]] && return 0

    inotifywait -m -e modify,create,delete,move,attrib ${watched_files_str} \
        --format '%T|%e|%w%f' --timefmt '%Y-%m-%dT%H:%M:%SZ' 2>/dev/null |
        while IFS='|' read -r timestamp event file; do
            local extra
            if command -v jq >/dev/null 2>&1; then
                extra=$(jq -n -c \
                    --arg fp "$file" \
                    --arg ev "$event" \
                    --arg src "inotify" \
                    '{file_path: $fp, inotify_event: $ev, source: $src}')
            else
                extra="{\"file_path\":\"$file\",\"inotify_event\":\"$event\",\"source\":\"inotify\"}"
            fi
            emit_event "file_${event,,}" "$extra"
        done &

    echo $! >"${ASH_TEMP_DIR}/inotify.pid"
    agent_log "INFO" "inotify watcher started (PID: $(cat "${ASH_TEMP_DIR}/inotify.pid"))"
}

# ─── Docker Container Monitoring ─────────────────────────────────────────────
start_container_monitor() {
    [[ "${DOCKER_MONITOR_ENABLED}" != "true" ]] && return 0
    command -v docker >/dev/null 2>&1 || return 0

    docker events --format '{{.Time}}|{{.Type}}|{{.Action}}|{{.Actor.ID}}|{{.Actor.Attributes.name}}|{{.Actor.Attributes.image}}' \
        2>/dev/null | while IFS='|' read -r ts type action container_id name image; do
        local extra
        if command -v jq >/dev/null 2>&1; then
            extra=$(jq -n -c \
                --arg src "docker-events" \
                --arg cid "$container_id" \
                --arg cname "$name" \
                --arg cimage "$image" \
                --arg action "$action" \
                '{source: $src, container_id: $cid, container_name: $cname, container_image: $cimage, docker_action: $action}')
        else
            extra="{\"source\":\"docker-events\",\"container_id\":\"$container_id\",\"container_name\":\"$name\",\"container_image\":\"$image\",\"docker_action\":\"$action\"}"
        fi
        emit_event "container_${action}" "$extra"
    done &

    echo $! >"${ASH_TEMP_DIR}/docker_events.pid"
    agent_log "INFO" "Docker event monitor started"
}

# ─── auditd Integration ───────────────────────────���──────────────────────────
start_auditd_monitor() {
    [[ "${AUDITD_ENABLED}" != "true" ]] && return 0
    command -v auditctl >/dev/null 2>&1 || return 0

    local audit_log="/var/log/audit/audit.log"
    [[ -f "$audit_log" ]] || return 0

    tail -F "$audit_log" 2>/dev/null | while read -r line; do
        if echo "$line" | grep -q 'key="ash_'; then
            local auid uid pid exe key
            auid=$(echo "$line" | grep -oP 'auid=\K\d+' || echo "0")
            uid=$(echo "$line" | grep -oP ' uid=\K\d+' || echo "0")
            pid=$(echo "$line" | grep -oP 'pid=\K\d+' || echo "0")
            exe=$(echo "$line" | grep -oP 'exe="\K[^"]*' || echo "unknown")
            key=$(echo "$line" | grep -oP 'key="\K[^"]*' || echo "unknown")

            local username
            username=$(getent passwd "$auid" 2>/dev/null | cut -d: -f1 || echo "uid=$auid")

            local event_type="command_start"
            case "$key" in
                ash_passwd | ash_shadow | ash_sshd | ash_root_ssh) event_type="file_modify" ;;
                ash_sudoers*) event_type="file_modify" ;;
                ash_crontab | ash_cron_d | ash_systemd) event_type="file_modify" ;;
            esac

            local extra
            if command -v jq >/dev/null 2>&1; then
                extra=$(jq -n -c \
                    --arg src "auditd" \
                    --arg u "$username" \
                    --argjson uid "$auid" \
                    --argjson pid "$pid" \
                    --arg cmd "$exe" \
                    --arg key "$key" \
                    '{source: $src, user: $u, uid: $uid, pid: $pid, command: $cmd, audit_key: $key}')
            else
                extra="{\"source\":\"auditd\",\"user\":\"$username\",\"uid\":$auid,\"pid\":$pid,\"command\":\"$exe\",\"audit_key\":\"$key\"}"
            fi
            emit_event "$event_type" "$extra"
        fi
    done &

    echo $! >"${ASH_TEMP_DIR}/auditd_tail.pid"
    agent_log "INFO" "auditd monitor started"
}

# ─── Crash Recovery ──��───────────────────────────────────────────────────────
save_state() {
    local state_json
    if command -v jq >/dev/null 2>&1; then
        state_json=$(jq -n -c \
            --argjson pid "$$" \
            --argjson ppid "${PPID:-1}" \
            --arg sid "${ASH_SESSION_ID:-unknown}" \
            --arg started "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            --argjson events "${EVENTS_LOGGED:-0}" \
            '{pid: $pid, ppid: $ppid, session_id: $sid, started_at: $started, events_logged: $events}')
    else
        state_json="{\"pid\":$$,\"ppid\":${PPID:-1},\"session_id\":\"${ASH_SESSION_ID}\",\"events_logged\":${EVENTS_LOGGED:-0}}"
    fi
    echo "$state_json" >"${ASH_STATE_FILE}" 2>/dev/null || true
}

recover_state() {
    [[ ! -f "${ASH_STATE_FILE}" ]] && return 0

    local prev_pid
    if command -v jq >/dev/null 2>&1; then
        prev_pid=$(jq -r '.pid' "${ASH_STATE_FILE}" 2>/dev/null || echo "")
    else
        prev_pid=$(grep -oP '"pid":\K\d+' "${ASH_STATE_FILE}" 2>/dev/null || echo "")
    fi

    # Check if previous instance is still running
    if [[ -n "$prev_pid" ]] && kill -0 "$prev_pid" 2>/dev/null; then
        agent_log "ERROR" "Previous ASH agent (PID $prev_pid) still running"
        return 1
    fi

    agent_log "INFO" "Recovering from previous state (prev PID: $prev_pid)"

    # Kill orphaned background processes
    for pid_file in "${ASH_TEMP_DIR}"/*.pid; do
        [[ -f "$pid_file" ]] || continue
        local orphan_pid
        orphan_pid=$(cat "$pid_file")
        kill "$orphan_pid" 2>/dev/null || true
        rm -f "$pid_file"
    done

    # Flush pending spool
    spool_flush 2>/dev/null || true

    rm -f "${ASH_STATE_FILE}"
}

# ─── systemd Watchdog ───────────────────────────────────────────────────────
# The old implementation called systemd-notify only from log_command(), so a
# host that went idle for WatchdogSec was restarted by systemd even though
# the agent was healthy.  A dedicated heartbeat is independent of traffic.
watchdog_kick() {
    [[ -z "${NOTIFY_SOCKET:-}" ]] && return 0
    systemd-notify WATCHDOG=1 2>/dev/null || true
}

start_watchdog() {
    [[ -z "${NOTIFY_SOCKET:-}" ]] && return 0
    # Type=notify waits for this; NotifyAccess=all in the unit allows the
    # helper process to send it.
    systemd-notify --ready 2>/dev/null || true
    (
        while true; do
            watchdog_kick
            sleep "${ASH_WATCHDOG_INTERVAL}"
        done
    ) &
    echo "$!" >"${ASH_TEMP_DIR}/watchdog.pid"
}

# ─── Cleanup ─────────────────────────────────────────────────────────────────
cleanup_ash() {
    emit_session_end 2>/dev/null || true

    # Kill background processes
    for pid_file in "${ASH_TEMP_DIR}"/*.pid; do
        [[ -f "$pid_file" ]] || continue
        kill "$(cat "$pid_file")" 2>/dev/null || true
    done

    rm -rf "${ASH_TEMP_DIR}"/* 2>/dev/null || true
    agent_log "INFO" "ASH agent stopped"
}

# ─── Signal Handlers ─────────────────────────────────────────────────────────
trap cleanup_ash EXIT
trap 'agent_log "WARN" "Received SIGTERM"; cleanup_ash; exit 0' SIGTERM
trap 'agent_log "WARN" "Received SIGINT"; cleanup_ash; exit 0' SIGINT
trap 'agent_log "ERROR" "Command failed at line $LINENO: $BASH_COMMAND"' ERR

# ─── Main Initialization ─────────���──────────────────────────────────────────
main() {
    # Validate configuration.
    #
    # `return` (not `exit`) on failure: this function runs both when
    # ash-agent is executed as its own process (fine to exit — see the
    # dispatch logic below) and when it is `source`d directly into a
    # user's interactive login shell via /etc/profile.d/ash.sh. In the
    # latter case `exit` would terminate the *user's shell*, not just
    # monitoring — e.g. the stock install.sh directory permissions
    # (/tmp/ash root:root 700, /var/log/ash root:ash 750 — group has no
    # write bit) fail this check for every non-root, non-`ash` user,
    # which meant every such user's login shell used to die immediately.
    # Returning here just leaves monitoring disabled for the session
    # instead.
    validate_config || return 1

    # Initialize subsystems
    load_redaction_rules
    hash_chain_init
    spool_init
    recover_state || return 1

    # Save current state
    save_state

    # Start background monitors
    start_file_watcher
    start_container_monitor
    start_auditd_monitor
    spool_flush_timer

    # Emit session start
    emit_session_start

    # Start the systemd liveness heartbeat (no-op outside systemd).
    start_watchdog

    # Set up command trapping. log_command re-arms the trap after each run
    # only while this flag is set.
    _ASH_DEBUG_TRAP_ARMED=1
    trap 'log_command' DEBUG

    # Integrate with PROMPT_COMMAND
    if [[ -z "${PROMPT_COMMAND:-}" ]]; then
        PROMPT_COMMAND="ash_prompt_command"
    else
        PROMPT_COMMAND="ash_prompt_command; ${PROMPT_COMMAND}"
    fi

    agent_log "INFO" "ASH agent v${ASH_VERSION} started on $(hostname) (session: ${ASH_SESSION_ID})"
}

# Run if sourced or executed.
#
# --functions-only: honored by src/agent/shells/zsh-integration.sh (and any
# other non-bash shell integration), which only wants the portable helper
# functions defined above (redact_sensitive_data, emit_event, hash chain,
# spool, ...) without bash-only side effects — the DEBUG trap,
# PROMPT_COMMAND, BASH_ENV propagation into child processes, or the
# background watchers, all of which the zsh integration sets up itself via
# preexec/precmd. Previously this flag was accepted by the caller but never
# implemented here, so sourcing from zsh silently ran the full bash-only
# main() anyway.
if [[ "${1:-}" == "--functions-only" ]]; then
    :
elif [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    # Executed directly (e.g. systemd's ExecStart=/usr/local/bin/ash-agent)
    # rather than sourced: this is our own process, so it's fine (and, via
    # `set -e`, automatic) for a main() failure to exit it.
    export BASH_ENV="${BASH_SOURCE[0]}"
    main "$@"
elif [[ "${ASH_INITIALIZED:-}" != "true" ]]; then
    export ASH_INITIALIZED="true"
    export BASH_ENV="${BASH_SOURCE[0]}"
    # Sourced into someone else's shell (interactive login, or a child
    # bash process via BASH_ENV). On failure, restore the caller's
    # original shell options (captured as _ASH_CALLER_SHELL_OPTS before
    # `set -euo pipefail` above) before returning.
    #
    # This is not optional polish: `main() { ... return 1; }` alone is
    # NOT enough to save the caller, even though it looks like it should
    # be. Confirmed empirically (see issue tracker) — because `set -e`
    # was enabled by *this* file and never undone, it is still active in
    # the caller by the time `main "$@"` finishes, and bash checks
    # errexit against a command's exit status using whatever option
    # state is active at that check, not the state that was active when
    # the command started. So a bare `main "$@" || return 1` here would
    # still trip the caller's (now-enabled) errexit on main's non-zero
    # return, even though nothing calls `exit` anymore. Restoring the
    # caller's original options first removes that trap; if the caller
    # already had errexit on for their own reasons, this restores that
    # too, so we're not silently overriding an intentional caller
    # setting — just not leaving one behind that they didn't ask for.
    if ! main "$@"; then
        eval "$_ASH_CALLER_SHELL_OPTS" 2>/dev/null || true
        return 1
    fi
fi
