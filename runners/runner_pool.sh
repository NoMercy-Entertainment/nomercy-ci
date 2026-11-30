#!/usr/bin/env bash
# Ephemeral runner pool manager for Proxmox
# Maintains N runners. Each runner picks up one job, then gets destroyed
# and replaced with a fresh clone. Clean state every job.
#
# Usage:
#   ./runners/runner_pool.sh linux 5      # maintain 5 Linux runners
#   ./runners/runner_pool.sh linux 5 &    # run in background
#
# Stop with: kill $(cat /tmp/nomercy-runner-pool.pid)

set -Euo pipefail

CI_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${CI_ROOT}/config.sh"
source "${CI_ROOT}/lib/util.sh"

RUN_DIR="/var/log/nomercy-runners"
mkdir -p "$RUN_DIR"
export RUN_DIR

OS_TYPE="${1:-all}"
POOL_SIZE="${2:-}"

# Default pool sizes per OS
POOL_LINUX="${POOL_LINUX:-5}"
POOL_MACOS="${POOL_MACOS:-1}"
POOL_WINDOWS="${POOL_WINDOWS:-1}"
[[ -n "$RUNNER_GH_TOKEN" ]] || { echo "RUNNER_GH_TOKEN not set in .env"; exit 1; }
[[ -n "$RUNNER_ORG" ]] || { echo "RUNNER_ORG not set in .env"; exit 1; }

echo $$ > /tmp/nomercy-runner-pool.pid

log "=========================================="
log " NoMercy Ephemeral Runner Pool"
log " OS: ${OS_TYPE}  Pool: Linux=${POOL_LINUX} macOS=${POOL_MACOS} Windows=${POOL_WINDOWS}"
log "=========================================="

########################################
# GitHub API helpers
########################################

get_reg_token() {
    local response
    response=$(curl -sS -X POST \
        -H "Authorization: Bearer ${RUNNER_GH_TOKEN}" \
        "https://api.github.com/orgs/${RUNNER_ORG}/actions/runners/registration-token")

    if ! echo "$response" | jq . >/dev/null 2>&1; then
        log "ERROR: GitHub API returned invalid response"
        return 1
    fi

    local token
    token=$(echo "$response" | jq -r '.token // empty')
    if [[ -z "$token" ]]; then
        log "ERROR: No registration token: $(echo "$response" | jq -r '.message // "unknown"')"
        return 1
    fi
    echo "$token"
}

########################################
# Runner lifecycle
########################################

get_runner_config() {
    case "$OS_TYPE" in
        linux)
            RUNNER_CORES=$RUNNER_LINUX_CORES
            RUNNER_MEM=$RUNNER_LINUX_MEM
            RUNNER_LABELS=$RUNNER_LINUX_LABELS
            ;;
        macos)
            RUNNER_CORES=$RUNNER_MACOS_CORES
            RUNNER_MEM=$RUNNER_MACOS_MEM
            RUNNER_LABELS=$RUNNER_MACOS_LABELS
            ;;
        windows)
            RUNNER_CORES=$RUNNER_WINDOWS_CORES
            RUNNER_MEM=$RUNNER_WINDOWS_MEM
            RUNNER_LABELS=$RUNNER_WINDOWS_LABELS
            ;;
    esac
}

# spawn_runner <slot_number>
# Clones template, boots, registers as ephemeral runner, waits for job to finish,
# then destroys and returns.
spawn_runner() {
    local slot=$1
    local prefix="${RUNNER_NAME_PREFIX:-runner}"
    local name="${prefix}-${OS_TYPE}-${slot}"
    local template=${RUNNER_TEMPLATES[$OS_TYPE]}

    # Deterministic ID per OS+slot to avoid race conditions
    # Linux: 5100-5149, macOS: 5150-5159, Windows: 5160-5169
    local ctid
    case "$OS_TYPE" in
        linux)   ctid=$(( RUNNER_ID_MIN + slot - 1 )) ;;
        macos)   ctid=$(( RUNNER_ID_MIN + 50 + slot - 1 )) ;;
        windows) ctid=$(( RUNNER_ID_MIN + 60 + slot - 1 )) ;;
    esac

    # Clean up if leftover from previous run
    if pct config "$ctid" >/dev/null 2>&1; then
        pct stop "$ctid" --timeout 10 2>/dev/null || true
        pct destroy "$ctid" --purge 2>/dev/null || true
    fi
    if qm config "$ctid" >/dev/null 2>&1; then
        qm stop "$ctid" --timeout 10 2>/dev/null || true
        qm destroy "$ctid" --purge 1 2>/dev/null || true
    fi

    log "[${name}] Spawning (CTID ${ctid})..."

    # Clone (retry with backoff — LVM locks template during clone)
    if [[ "$OS_TYPE" == "linux" ]]; then
        local clone_ok=0
        for try in 1 2 3 4 5; do
            if flock -w 600 /tmp/nomercy-clone.lock pct clone "$template" "$ctid" --hostname "$name" --full 2>/dev/null; then
                clone_ok=1
                break
            fi
            log "[${name}] Clone busy, retry ${try}/5..."
            sleep $((try * 10))
        done
        if (( clone_ok == 0 )); then
            log "[${name}] Clone failed after 5 retries"
            return 1
        fi
        pct set "$ctid" --cores "$RUNNER_CORES" --memory "$RUNNER_MEM"
        pct start "$ctid"

        sleep 5
        local ip=""
        for attempt in $(seq 1 20); do
            ip=$(pct exec "$ctid" -- hostname -I 2>/dev/null | awk '{print $1}') || true
            if [[ -n "$ip" && "$ip" != *":"* ]]; then break; fi
            ip=""
            sleep 3
        done

        if [[ -z "$ip" ]]; then
            log "[${name}] Could not get IP — destroying"
            pct stop "$ctid" 2>/dev/null || true
            pct destroy "$ctid" --purge 2>/dev/null || true
            return 1
        fi
    else
        # macOS/Windows use VMs (--full required for LVM)
        flock -w 120 /tmp/nomercy-clone.lock qm clone "$template" "$ctid" --name "$name" --full || {
            log "[${name}] Clone failed"
            return 1
        }
        qm set "$ctid" --cores "$RUNNER_CORES" --memory "$RUNNER_MEM"
        qm start "$ctid"

        local ip=""
        local wait_time=30
        [[ "$OS_TYPE" == "windows" ]] && wait_time=45
        sleep "$wait_time"

        ip=$(qm guest cmd "$ctid" network-get-interfaces 2>/dev/null \
            | jq -r '[.[].["ip-addresses"][]|select(.["ip-address-type"]=="ipv4")|.["ip-address"]|select(startswith("127.")|not)]|first//empty' 2>/dev/null) || true

        if [[ -z "$ip" ]]; then
            log "[${name}] Could not get IP — destroying"
            qm stop "$ctid" 2>/dev/null || true
            qm destroy "$ctid" --purge 1 2>/dev/null || true
            return 1
        fi
    fi

    log "[${name}] IP: ${ip}"

    # Wait for SSH
    local ssh_timeout=60
    [[ "$OS_TYPE" == "windows" ]] && ssh_timeout=300
    [[ "$OS_TYPE" == "macos" ]] && ssh_timeout=180

    local start_time
    start_time=$(date +%s)
    while true; do
        # shellcheck disable=SC2086
        if ssh $SSH_OPTS "${SSH_USER}@${ip}" "echo ready" >/dev/null 2>&1; then
            break
        fi
        if (( $(date +%s) - start_time > ssh_timeout )); then
            log "[${name}] SSH timeout — destroying"
            destroy_resource "$ctid"
            return 1
        fi
        sleep 3
    done

    # Get registration token
    local reg_token
    reg_token=$(get_reg_token) || {
        log "[${name}] Failed to get token — destroying"
        destroy_resource "$ctid"
        return 1
    }

    # Register as ephemeral runner (--ephemeral = exits after one job)
    log "[${name}] Registering as ephemeral runner..."
    local registered=0
    if [[ "$OS_TYPE" == "linux" || "$OS_TYPE" == "macos" ]]; then
        # shellcheck disable=SC2086
        ssh $SSH_OPTS "${SSH_USER}@${ip}" bash -s <<RUNNER_EOF && registered=1
set -e
cd /opt/actions-runner
./config.sh --unattended \\
    --url "https://github.com/${RUNNER_ORG}" \\
    --token "${reg_token}" \\
    --name "${name}" \\
    --labels "${RUNNER_LABELS}" \\
    --runnergroup "${RUNNER_GROUP}" \\
    --ephemeral \\
    --replace
RUNNER_EOF
    else
        # shellcheck disable=SC2086
        ssh $SSH_OPTS "${SSH_USER}@${ip}" powershell -Command "
            Set-Location C:\\actions-runner
            .\\config.cmd --unattended \`
                --url 'https://github.com/${RUNNER_ORG}' \`
                --token '${reg_token}' \`
                --name '${name}' \`
                --labels '${RUNNER_LABELS}' \`
                --runnergroup '${RUNNER_GROUP}' \`
                --ephemeral \`
                --replace
            if (\$LASTEXITCODE -ne 0) { exit \$LASTEXITCODE }
        " && registered=1
    fi

    # A runner that did not register exits at once, which would otherwise look
    # like a finished job and be respawned without any backoff.
    if (( registered == 0 )); then
        log "[${name}] Registration failed — destroying"
        destroy_resource "$ctid"
        return 1
    fi

    # Start the runner and wait for it to finish (it exits after one job)
    log "[${name}] Waiting for a job..."
    if [[ "$OS_TYPE" == "linux" || "$OS_TYPE" == "macos" ]]; then
        # shellcheck disable=SC2086
        ssh $SSH_OPTS -o ServerAliveInterval=30 "${SSH_USER}@${ip}" \
            "cd /opt/actions-runner && ./run.sh" 2>&1 \
            | tee -a "${RUN_DIR}/${name}.log" || true
    else
        # shellcheck disable=SC2086
        ssh $SSH_OPTS -o ServerAliveInterval=30 "${SSH_USER}@${ip}" \
            "powershell -Command 'Set-Location C:\\actions-runner; .\\run.cmd'" 2>&1 \
            | tee -a "${RUN_DIR}/${name}.log" || true
    fi

    log "[${name}] Job completed — destroying"
    destroy_resource "$ctid"
}

destroy_resource() {
    local id=$1
    if [[ "$OS_TYPE" == "linux" ]]; then
        pct stop "$id" --timeout 10 2>/dev/null || true
        pct destroy "$id" --purge 2>/dev/null || true
    else
        qm stop "$id" --timeout 30 2>/dev/null || true
        qm destroy "$id" --purge 1 2>/dev/null || true
    fi
}

########################################
# Pool manager — maintain N runners
########################################

# Cleanup on exit
cleanup() {
    log "Pool shutting down..."
    jobs -p | xargs -r kill 2>/dev/null || true
    wait 2>/dev/null || true
    rm -f /tmp/nomercy-runner-pool.pid
    log "Pool stopped."
}
trap cleanup EXIT INT TERM

# Track slot availability per OS-slot key
declare -A SLOT_PIDS

# A slot whose spawn fails (revoked token, no network, broken template) waits
# before the next try: POOL_BACKOFF_BASE seconds, doubling per failure in a
# row, capped at POOL_BACKOFF_MAX. It never stops for good: under systemd's
# Restart=always an exit would only reset the count, and once the cause is
# fixed the slot recovers on its next try. From POOL_FAILURE_ALERT failures
# in a row every failure is logged as an ERROR.
POOL_BACKOFF_BASE="${POOL_BACKOFF_BASE:-30}"
POOL_BACKOFF_MAX="${POOL_BACKOFF_MAX:-1800}"
POOL_FAILURE_ALERT="${POOL_FAILURE_ALERT:-5}"
declare -A SLOT_FAILS
declare -A SLOT_NEXT

# record_slot_exit <key> <pid>: reap a finished spawn and set its next start time.
record_slot_exit() {
    local key=$1 pid=$2 status=0
    wait "$pid" 2>/dev/null || status=$?

    if (( status == 0 )); then
        SLOT_FAILS[$key]=0
        SLOT_NEXT[$key]=0
        return
    fi

    local fails=$(( ${SLOT_FAILS[$key]:-0} + 1 ))
    local delay=$POOL_BACKOFF_BASE
    local i
    for ((i=1; i<fails && delay<POOL_BACKOFF_MAX; i++)); do
        delay=$(( delay * 2 ))
    done
    (( delay > POOL_BACKOFF_MAX )) && delay=$POOL_BACKOFF_MAX

    SLOT_FAILS[$key]=$fails
    SLOT_NEXT[$key]=$(( $(date +%s) + delay ))

    if (( fails >= POOL_FAILURE_ALERT )); then
        log "[${key}] ERROR: spawn failed ${fails} times in a row (exit ${status}); next try in ${delay}s"
    else
        log "[${key}] Spawn failed (exit ${status}, ${fails} in a row); next try in ${delay}s"
    fi
}

# Build the list of (os, slot) pairs to manage
declare -a POOL_ENTRIES=()

template_exists() {
    local os=$1
    local tmpl=${RUNNER_TEMPLATES[$os]}
    if [[ "$os" == "linux" ]]; then
        pct config "$tmpl" >/dev/null 2>&1
    else
        qm config "$tmpl" >/dev/null 2>&1
    fi
}

add_os_pool() {
    local os=$1
    local count=$2
    if ! template_exists "$os"; then
        log "Skipping ${os} — template ${RUNNER_TEMPLATES[$os]} not found"
        return
    fi
    for ((i=1; i<=count; i++)); do
        POOL_ENTRIES+=("${os}:${i}")
    done
}

case "$OS_TYPE" in
    all)
        add_os_pool linux "$POOL_LINUX"
        add_os_pool macos "$POOL_MACOS"
        add_os_pool windows "$POOL_WINDOWS"
        ;;
    linux|macos|windows)
        local_size="${POOL_SIZE:-}"
        if [[ -z "$local_size" ]]; then
            case "$OS_TYPE" in
                linux) local_size=$POOL_LINUX ;;
                macos) local_size=$POOL_MACOS ;;
                windows) local_size=$POOL_WINDOWS ;;
            esac
        fi
        add_os_pool "$OS_TYPE" "$local_size"
        ;;
    *)
        die "Unknown OS: $OS_TYPE. Use linux, macos, windows, or all."
        ;;
esac

log "Starting pool: ${#POOL_ENTRIES[@]} runners"
for entry in "${POOL_ENTRIES[@]}"; do
    log "  ${entry%%:*} #${entry##*:}"
done

# Use a lock file to serialize cloning (LVM can only clone one at a time)
CLONE_LOCK="/tmp/nomercy-clone.lock"

while true; do
    for entry in "${POOL_ENTRIES[@]}"; do
        os="${entry%%:*}"
        slot="${entry##*:}"
        key="${os}-${slot}"
        pid=${SLOT_PIDS[$key]:-}

        if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
            record_slot_exit "$key" "$pid"
            SLOT_PIDS[$key]=""
            pid=""
        fi

        if [[ -z "$pid" ]] && (( $(date +%s) >= ${SLOT_NEXT[$key]:-0} )); then
            # Set OS_TYPE for spawn_runner
            OS_TYPE="$os"
            get_runner_config
            spawn_runner "$slot" &
            SLOT_PIDS[$key]=$!
            log "[${os}-${slot}] Spawned → PID ${SLOT_PIDS[$key]}"
            # Wait for clone to finish before spawning next
            # (LVM locks the template during full clone)
            sleep 15
        fi
    done

    sleep 10
done
